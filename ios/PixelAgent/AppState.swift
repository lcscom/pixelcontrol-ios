import Foundation
import UIKit
import Combine

/// UI-facing application state: owns the local HTTP server lifecycle, mirrors settings,
/// collects RPC logs and keeps the broadcast / relay status fresh for the SwiftUI views.
final class AppState: ObservableObject {

    // Server
    @Published var serverRunning = false
    @Published var serverStatus = "중지됨"
    @Published var bindLAN = false
    @Published var portText = "8765"
    @Published var token = ""
    @Published var lastError: String? = nil

    // Device / broadcast
    @Published var deviceModel = "-"
    @Published var iosVersion = "-"
    @Published var batteryText = "-"
    @Published var broadcastActive = false
    @Published var broadcastFrameText = "프레임 없음"
    @Published var latestFrameImage: UIImage? = nil
    @Published var screenRecording = false
    @Published var keepScreenOn = false
    @Published var lanAddresses: [String] = []

    // Permissions
    @Published var permissionStates: [PermissionKind: PermissionState] = [:]

    // Relay
    @Published var relayEnabled = false
    @Published var relayURL = ""
    @Published var relayToken = ""
    @Published var relayDeviceName = "iphone"
    @Published var relayStatus: PAObject = [:]

    // Logs (newest first)
    @Published var logs: [PALogEntry] = []

    let core = AgentCore.shared
    private let settings = AppSettings.shared
    private var server: HttpServer?
    private var timer: Timer?
    private var lastFrameSeq = -1
    private var lastFrameTs: Int64 = -1

    init() {
        token = settings.token
        bindLAN = settings.bindLAN
        portText = String(settings.port)
        keepScreenOn = settings.keepScreenOn
        relayEnabled = settings.relayEnabled
        relayURL = settings.relayURL
        relayToken = settings.relayToken
        relayDeviceName = settings.relayDeviceName
        relayStatus = RelayClient.shared.status()

        core.onLog = { [weak self] entry in
            DispatchQueue.main.async {
                self?.appendLog(entry)
            }
        }
        core.onSettingsChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.syncFromSettings()
            }
        }
        core.onConfigChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.handleConfigImport()
            }
        }
        RelayClient.shared.onStateChange = { [weak self] status in
            DispatchQueue.main.async {
                self?.relayStatus = status
            }
        }
        RelayClient.shared.setup { request in
            return AgentCore.shared.processRpc(request, client: "relay", source: "relay")
        }

        refreshDeviceLabels()
        refreshLan()
        refreshPermissions()
        refreshLive()
        RelayClient.shared.applyConfig()

        if settings.autoStartServer {
            startServer()
        }
        startTimer()
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - Timer (broadcast frame / battery refresh)

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            _ = self?.refreshLive()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - Server lifecycle

    func setServerRunning(_ on: Bool) {
        if on { startServer() } else { stopServer() }
    }

    func startServer() {
        if server == nil {
            server = HttpServer()
        }
        guard let srv = server else { return }
        srv.onStatusChange = { [weak self] running, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.serverRunning = running
                if let error = error {
                    self.lastError = error
                    self.serverStatus = "오류: \(error)"
                } else if running {
                    self.lastError = nil
                    self.serverStatus = "실행 중 (\(self.bindLAN ? "0.0.0.0" : "127.0.0.1"):\(self.settings.port))"
                } else {
                    self.serverStatus = "중지됨"
                }
            }
        }
        let port = settings.port
        let lan = settings.bindLAN
        lastError = nil
        serverStatus = "시작 중…"
        if let err = srv.start(port: port, bindLAN: lan) {
            lastError = err
            serverStatus = "오류: \(err)"
            serverRunning = false
        }
    }

    func stopServer() {
        server?.stop()
        serverRunning = false
        serverStatus = "중지됨"
    }

    func restartServer() {
        server?.stop()
        serverRunning = false
        serverStatus = "재시작 중…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.startServer()
        }
    }

    func setBindLAN(_ value: Bool) {
        if serverRunning {
            lastError = "서버 실행 중에는 바인딩 주소를 바꿀 수 없습니다. 서버를 끈 뒤 변경하세요."
            return
        }
        settings.bindLAN = value
        bindLAN = value
        lastError = nil
    }

    func applyPort() {
        if serverRunning {
            lastError = "서버 실행 중에는 포트를 바꿀 수 없습니다. 서버를 끈 뒤 변경하세요."
            return
        }
        let raw = Int(portText.trimmingCharacters(in: .whitespaces)) ?? AppSettings.defaultPort
        let clamped = PAHttpUtil.clampInt(raw, 1, 65535)
        settings.port = clamped
        portText = String(clamped)
        lastError = nil
    }

    func applyServerConfigIfNeeded() {
        let wasRunning = serverRunning
        let currentPort = server?.port ?? settings.port
        let currentLAN = server?.bindLAN ?? settings.bindLAN
        syncFromSettings()
        if wasRunning && (currentPort != settings.port || currentLAN != settings.bindLAN) {
            restartServer()
        }
    }

    // MARK: - Token

    func copyToken() {
        UIPasteboard.general.string = token
    }

    func regenerateToken() {
        token = settings.regenerateToken()
    }

    // MARK: - Settings sync

    func syncFromSettings() {
        token = settings.token
        bindLAN = settings.bindLAN
        portText = String(settings.port)
        keepScreenOn = settings.keepScreenOn
        refreshDeviceLabels()
    }

    private func handleConfigImport() {
        relayEnabled = settings.relayEnabled
        relayURL = settings.relayURL
        relayToken = settings.relayToken
        relayDeviceName = settings.relayDeviceName
        applyServerConfigIfNeeded()
        RelayClient.shared.applyConfig()
        refreshDeviceLabels()
    }

    func saveRelay() {
        settings.relayEnabled = relayEnabled
        settings.relayURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.relayToken = relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.relayDeviceName = relayDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.relayDeviceName.isEmpty { settings.relayDeviceName = "iphone" }
        relayDeviceName = settings.relayDeviceName
        RelayClient.shared.applyConfig()
        relayStatus = RelayClient.shared.status()
    }

    func relayReconnect() {
        RelayClient.shared.reconnect()
        relayStatus = RelayClient.shared.status()
    }

    // MARK: - Device / live status

    func refreshDeviceLabels() {
        deviceModel = DeviceOps.marketingName(for: DeviceOps.machineIdentifier())
        iosVersion = runOnMain { UIDevice.current.systemVersion }
        let b = DeviceOps.batteryInfo()
        let percent = PAJSON.intValue(b["percent"], -1)
        let state = PAJSON.stringValue(b["state"], "unknown")
        batteryText = percent >= 0 ? "\(percent)% (\(state))" : state
    }

    func refreshLan() {
        let ips = DeviceOps.lanIPv4Addresses()
        if ips != lanAddresses { lanAddresses = ips }
    }

    func refreshLive() {
        let store = SharedFrameStore.shared
        let info = store.latestFrameInfo()
        let broadcast = store.broadcastStatus()
        if broadcastActive != broadcast.active { broadcastActive = broadcast.active }
        let rec = ScreenRecorder.shared.isRecording
        if screenRecording != rec { screenRecording = rec }

        var text = "프레임 없음"
        if info.exists {
            let ageSec = Double(max(0, info.ageMs)) / 1000.0
            text = "\(info.width)×\(info.height) · \(String(format: "%.1f", ageSec))초 전 · seq \(info.seq) · \(info.bytes) B"
            if (broadcast.active || info.ageMs < ScreenOps.staleFrameMs) && (info.seq != lastFrameSeq || info.tsMs != lastFrameTs) {
                lastFrameSeq = info.seq
                lastFrameTs = info.tsMs
                if let frame = store.latestFrame(), let img = UIImage(data: frame.data) {
                    latestFrameImage = img
                }
            } else if !(broadcast.active || info.ageMs < ScreenOps.staleFrameMs) && latestFrameImage != nil {
                latestFrameImage = nil
            }
        } else if latestFrameImage != nil {
            latestFrameImage = nil
        }
        if broadcastFrameText != text { broadcastFrameText = text }
        if keepScreenOn != settings.keepScreenOn { keepScreenOn = settings.keepScreenOn }
        if serverRunning {
            // keep the displayed server status in sync with the saved port
            let expected = "실행 중 (\(settings.bindLAN ? "0.0.0.0" : "127.0.0.1"):\(settings.port))"
            if serverStatus != expected && lastError == nil { serverStatus = expected }
        }
    }

    func refreshAll() {
        refreshDeviceLabels()
        refreshLan()
        refreshLive()
        refreshPermissions()
        relayStatus = RelayClient.shared.status()
    }

    // MARK: - Permissions

    func refreshPermissions() {
        PermissionCenter.shared.refreshAll { [weak self] states in
            self?.permissionStates = states
        }
    }

    func requestPermission(_ kind: PermissionKind) {
        PermissionCenter.shared.request(kind) { [weak self] state in
            guard let self = self else { return }
            self.permissionStates[kind] = state
            self.refreshPermissions()
        }
    }

    func openSystemSettings() {
        runOnMain {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
    }

    // MARK: - Addresses

    func addresses() -> [String] {
        let port = settings.port
        var list = ["http://127.0.0.1:\(port)"]
        if settings.bindLAN {
            if lanAddresses.isEmpty {
                list.append("http://0.0.0.0:\(port) (LAN IP 없음)")
            } else {
                for ip in lanAddresses { list.append("http://\(ip):\(port)") }
            }
        }
        return list
    }

    // MARK: - Logs

    private func appendLog(_ entry: PALogEntry) {
        logs.insert(entry, at: 0)
        if logs.count > 200 {
            logs.removeLast(logs.count - 200)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }
}
