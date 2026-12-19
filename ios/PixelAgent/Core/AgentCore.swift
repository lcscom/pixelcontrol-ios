import Foundation
import UIKit

struct PALogEntry: Identifiable {
    let id: Int64
    let tsMs: Int64
    let op: String
    let ok: Bool
    let ms: Int64
    let client: String
    let source: String
    let error: String
}

/// Central RPC dispatcher for PixelAgent iOS.
/// Same envelope semantics as the Android HttpRpcServer:
///   single: {"op":"ping","ok":true,"result":{...}}
///   batch:  {"ok":true,"count":2,"failed":0,"results":[{...},{...}]}
///   errors: {"ok":false,"op":"...","error":"..."}
final class AgentCore {

    static let shared = AgentCore()
    static let maxRequestBytes = 16 * 1024 * 1024

    let settings = AppSettings.shared
    let frameStore = SharedFrameStore.shared
    let recorder = ScreenRecorder.shared
    let relay = RelayClient.shared
    let sessions = ConsoleSessions.shared

    private let opQueue = DispatchQueue(label: "app.withpic.pixelagent.rpc")
    private let logLock = NSLock()
    private var logCounter: Int64 = 0
    private var recentLogs: [PALogEntry] = []
    private let maxRecentLogs = 300

    var onLog: ((PALogEntry) -> Void)?
    var onSettingsChanged: (() -> Void)?
    var onConfigChanged: (() -> Void)?

    private init() {
    }

    // MARK: - Auth

    func checkAuthorization(_ header: String?) -> Bool {
        guard let supplied = PAHttpUtil.extractBearer(header) else { return false }
        return PAHttpUtil.secureEquals(supplied, settings.token)
    }

    func checkToken(_ token: String?) -> Bool {
        guard let token = token, !token.isEmpty else { return false }
        return PAHttpUtil.secureEquals(token, settings.token)
    }

    func notifySettingsChanged() {
        onSettingsChanged?()
    }

    func notifyConfigChanged() {
        onConfigChanged?()
    }

    // MARK: - RPC entry (serialized)

    func processRpc(_ req: PAObject, client: String = "", source: String = "http") -> PAObject {
        return opQueue.sync {
            self.processRpcLocked(req, client: client, source: source)
        }
    }

    private func processRpcLocked(_ req: PAObject, client: String, source: String) -> PAObject {
        if PAJSON.has(req, "batch") {
            guard let batch = req["batch"] as? PAArray else {
                return ["ok": false, "error": "batch must be an array"]
            }
            let stopOnError = PAJSON.boolValue(req["stop_on_error"], false)
            var results: PAArray = []
            var failed = 0
            for (i, raw) in batch.enumerated() {
                if stopOnError && failed > 0 { break }
                guard let item = raw as? PAObject else {
                    var r: PAObject = ["ok": false, "error": "batch item \(i) is not an object"]
                    r["op"] = ""
                    results.append(r)
                    failed += 1
                    continue
                }
                let r = runOne(item, client: client, source: source)
                results.append(r)
                if !PAJSON.boolValue(r["ok"], false) { failed += 1 }
                if stopOnError && !PAJSON.boolValue(r["ok"], false) { break }
            }
            return [
                "ok": failed == 0,
                "count": results.count,
                "failed": failed,
                "results": results
            ]
        }
        return runOne(req, client: client, source: source)
    }

    private func runOne(_ item: PAObject, client: String, source: String) -> PAObject {
        let opRaw = PAJSON.stringValue(item["op"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let params = PAJSON.object(item["params"])
        var result: PAObject = ["op": opRaw]
        let t0 = PAHttpUtil.nowMs()
        if opRaw.isEmpty {
            result["ok"] = false
            result["error"] = "missing op"
            appendLog(op: "", ok: false, ms: 0, client: client, source: source, error: "missing op")
            return result
        }
        let op = AgentOps.canonical(opRaw)
        var ok = false
        var err = ""
        do {
            let r = try execute(op: op, params: params)
            ok = PAJSON.boolValue(r["ok"], true)
            result["ok"] = ok
            result["result"] = r
            if let e = r["error"] as? String, !e.isEmpty {
                err = e
                result["error"] = e
            }
            if let pkg = r["package"] { result["package"] = pkg }
            if let count = r["count"] { result["count"] = count }
        } catch let e as PAAgentError {
            ok = false
            err = e.message
            result["ok"] = false
            result["error"] = e.message
        } catch {
            ok = false
            err = error.localizedDescription
            result["ok"] = false
            result["error"] = err
        }
        appendLog(op: opRaw, ok: ok, ms: PAHttpUtil.nowMs() - t0, client: client, source: source, error: err)
        return result
    }

    /// Serialized direct op execution (used by POST /proxy which needs the thrown error message
    /// to pick an HTTP status code).
    func executeSerialized(op: String, params: PAObject) -> (result: PAObject?, error: String?) {
        return opQueue.sync {
            do {
                return (try self.execute(op: op, params: params), nil)
            } catch let e as PAAgentError {
                return (nil, e.message)
            } catch {
                return (nil, error.localizedDescription)
            }
        }
    }

    /// Runs one op. Never call this directly from outside the RPC queue.
    func execute(op: String, params: PAObject) throws -> PAObject {
        let canonicalOp = AgentOps.canonical(op)
        if AgentOps.isAndroidOnly(canonicalOp) {
            return unsupportedAndroidOp(canonicalOp)
        }
        switch canonicalOp {
        // 상태 / 유틸
        case "ping": return DeviceOps.ping(params)
        case "device_info": return DeviceOps.deviceInfo(params)
        case "battery_status": return DeviceOps.batteryStatus(params)
        case "keep_screen_on": return DeviceOps.keepScreenOn(params)
        case "screen_brightness": return DeviceOps.screenBrightness(params)
        // 화면 / 스트리밍 / 녹화
        case "screenshot": return ScreenOps.screenshot(params)
        case "stream_status": return ScreenOps.streamStatus(params)
        case "screen_record_start": return ScreenOps.screenRecordStart(params)
        case "screen_record_stop": return ScreenOps.screenRecordStop(params)
        case "screen_record_status": return ScreenOps.screenRecordStatus(params)
        // 네트워크 진단
        case "http_probe": return try NetworkOps.httpProbe(params)
        case "net_check": return try NetworkOps.netCheck(params)
        case "dns_lookup": return try NetworkOps.dnsLookup(params)
        case "proxy_forward": return try ProxyOps.handle(params)
        // 카메라 / 오디오 / TTS
        case "camera_snap": return try MediaOps.handle("camera_snap", params)
        case "audio_record_start": return try MediaOps.handle("audio_record_start", params)
        case "audio_record_stop": return try MediaOps.handle("audio_record_stop", params)
        case "audio_play": return try MediaOps.handle("audio_play", params)
        case "tts_speak": return try MediaOps.handle("tts_speak", params)
        case "tts_stop": return try MediaOps.handle("tts_stop", params)
        // 센서 / 위치
        case "sensor_snapshot": return try SensorOps.handle("sensor_snapshot", params)
        case "location_snapshot": return try SensorOps.handle("location_snapshot", params)
        // 딥링크 / 클립보드
        case "deeplink": return SystemOps.deeplink(params)
        case "clipboard_get": return SystemOps.clipboardGet(params)
        case "clipboard_set": return SystemOps.clipboardSet(params)
        // 연락처 / 사진 / 캘린더 / 알림
        case "contacts_query": return try DataOps.handle("contacts_query", params)
        case "media_list": return try DataOps.handle("media_list", params)
        case "media_thumbnail": return try DataOps.handle("media_thumbnail", params)
        case "calendar_list": return try DataOps.handle("calendar_list", params)
        case "calendar_add": return try DataOps.handle("calendar_add", params)
        case "local_notify": return try DataOps.handle("local_notify", params)
        // 파일 / 설정
        case "file_list": return try FileOps.handle("file_list", params)
        case "file_read": return try FileOps.handle("file_read", params)
        case "file_write": return try FileOps.handle("file_write", params)
        case "file_delete": return try FileOps.handle("file_delete", params)
        case "config_export": return try FileOps.handle("config_export", params)
        case "config_import": return try FileOps.handle("config_import", params)
        default:
            return [
                "ok": false,
                "op": op,
                "error": "unknown_op: \(op)",
                "hint": "Call GET /health (ops) for the list of ops supported on stock iOS 15."
            ]
        }
    }

    private func unsupportedAndroidOp(_ op: String) -> PAObject {
        return [
            "ok": false,
            "op": op,
            "error": "unsupported_on_stock_ios",
            "platform": "ios",
            "stock_ios": true,
            "detail": "op '\(op)' requires Android AccessibilityService/MediaProjection/system APIs and is not available inside the stock iOS 15 sandbox. Only the ops listed in GET /health (ops) are supported on iOS.",
            "supported_ops": AgentOps.supported
        ]
    }

    // MARK: - Logs

    private func appendLog(op: String, ok: Bool, ms: Int64, client: String, source: String, error: String) {
        logLock.lock()
        logCounter += 1
        let entry = PALogEntry(id: logCounter, tsMs: PAHttpUtil.nowMs(), op: op, ok: ok, ms: ms, client: client, source: source, error: error)
        recentLogs.append(entry)
        if recentLogs.count > maxRecentLogs {
            recentLogs.removeFirst(recentLogs.count - maxRecentLogs)
        }
        logLock.unlock()
        onLog?(entry)
    }

    func logsSnapshot() -> [PALogEntry] {
        logLock.lock()
        defer { logLock.unlock() }
        return recentLogs
    }

    // MARK: - Health

    /// GET /health is unauthenticated by design (no secrets are included).
    func health() -> PAObject {
        var o = DeviceOps.deviceInfo([:])
        o.removeValue(forKey: "op")
        let stats = ServerStats.shared.snapshot()
        let settingsSnap = settings.snapshot()
        o["ok"] = true
        o["health_requires_auth"] = false
        o["app"] = AgentInfo.appName
        o["platform"] = "ios"
        o["version"] = AgentInfo.version
        o["build"] = AgentInfo.build
        o["device_model"] = o["model"] ?? ""
        o["ios_version"] = o["system_version"] ?? ""
        o["battery_state_raw"] = o["battery_state"] ?? "unknown"
        o["broadcast_frame_age_ms"] = o["frame_age_ms"] ?? -1
        o["ops"] = AgentOps.supported
        o["ops_count"] = AgentOps.supported.count
        o["android_only_ops_count"] = AgentOps.androidOnly.count
        o["endpoints"] = AgentInfo.endpoints
        o["protected_endpoints"] = AgentInfo.protectedEndpoints
        o["ws_path"] = "/ws"
        o["console_path"] = "/console"
        o["stream_path"] = "/stream"
        o["frame_path"] = "/frame"
        o["proxy_path"] = "/proxy"
        o["console_session_ttl_s"] = ConsoleSessions.ttlSeconds
        o["console_sessions"] = sessions.count()
        o["relay"] = relay.status()
        o["bind"] = settings.bindLAN ? "0.0.0.0" : "127.0.0.1"
        o["address"] = "\(settings.bindLAN ? "0.0.0.0" : "127.0.0.1"):\(settings.port)"
        o["port"] = settings.port
        o["ws_clients"] = stats["ws_clients"] ?? 0
        o["stream_clients"] = stats["stream_clients"] ?? 0
        o["frames_sent"] = stats["frames_sent"] ?? 0
        o["requests_served"] = stats["requests_served"] ?? 0
        o["server_started_at_ms"] = stats["server_started_at_ms"] ?? 0
        o["screen_recording"] = recorder.isRecording
        o["screen_record"] = recorder.status()
        o["settings"] = settingsSnap
        o["replaykit_available"] = true
        o["server_time_ms"] = PAHttpUtil.nowMs()
        o["uptime_s"] = Int64(ProcessInfo.processInfo.systemUptime)
        return o
    }
}
