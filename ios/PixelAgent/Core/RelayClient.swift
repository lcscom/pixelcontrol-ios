import Foundation

/// Reverse WebSocket Relay client.
/// Stock iOS cannot spawn `cloudflared`, so PixelAgent opens an outbound WebSocket to a relay
/// server (wss://...) and executes RPC requests pushed down that socket.
///
/// Message protocol (JSON text frames):
///   client -> relay  {"type":"hello","app":"PixelAgent","platform":"ios","version":"1.0.0","device":"iphone","ops":[...]}
///   relay -> client  {"id":1,"op":"ping","params":{}}   or   {"id":2,"batch":[...],"stop_on_error":false}
///   client -> relay  {"type":"rpc_result","id":1,"op":"ping","ok":true,"result":{...}}
///   relay -> client  {"type":"ping"} -> {"type":"pong","ts":...}
/// Authentication: optional `Authorization: Bearer <relay_token>` header on the WebSocket upgrade.
final class RelayClient: NSObject, URLSessionWebSocketDelegate {

    static let shared = RelayClient()

    enum State: String {
        case disabled, connecting, connected, waiting, failed
    }

    private let queue = DispatchQueue(label: "app.withpic.pixelagent.relay")
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?

    private var state: State = .disabled
    private var lastError = ""
    private var connectedSinceMs: Int64 = 0
    private var lastMessageMs: Int64 = 0
    private var messagesReceived: Int64 = 0
    private var rpcRequests: Int64 = 0
    private var reconnectAttempts = 0
    private var totalReconnects = 0

    private var enabledFlag = false
    private var configuredURL = ""
    private var deviceName = "iphone"
    private var rpcHandler: ((PAObject) -> PAObject)?

    var onStateChange: ((PAObject) -> Void)?

    private override init() {
        super.init()
    }

    // MARK: - Setup

    func setup(rpcHandler: @escaping (PAObject) -> PAObject) {
        self.rpcHandler = rpcHandler
    }

    /// Reads the relay settings from AppSettings and (re)connects or disconnects accordingly.
    func applyConfig() {
        let settings = AppSettings.shared
        lock.lock()
        enabledFlag = settings.relayEnabled
        configuredURL = settings.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceName = settings.relayDeviceName
        reconnectAttempts = 0
        lock.unlock()
        cancelPendingReconnect()
        teardownTask()
        if enabledFlag {
            connect()
        } else {
            lock.lock()
            state = .disabled
            lastError = ""
            connectedSinceMs = 0
            lock.unlock()
            publish()
        }
    }

    /// Manual reconnect from the UI ("지금 재연결").
    func reconnect() {
        lock.lock()
        enabledFlag = AppSettings.shared.relayEnabled
        configuredURL = AppSettings.shared.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceName = AppSettings.shared.relayDeviceName
        reconnectAttempts = 0
        lock.unlock()
        cancelPendingReconnect()
        teardownTask()
        if enabledFlag {
            connect()
        } else {
            setState(.disabled, error: "")
        }
    }

    // MARK: - Connect

    private func connect() {
        lock.lock()
        let enabled = enabledFlag
        let urlStr = configuredURL
        let name = deviceName
        lock.unlock()
        guard enabled else {
            setState(.disabled, error: "")
            return
        }
        guard let url = URL(string: urlStr), let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else {
            setState(.failed, error: "invalid relay url (use wss://host/path or ws://host:port/path): \(urlStr)")
            return
        }
        let token = AppSettings.shared.relayToken

        teardownTask()
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(name, forHTTPHeaderField: "X-Device-Name")
        request.setValue("PixelAgent-iOS/\(AgentInfo.version)", forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let t = s.webSocketTask(with: request)
        t.maximumMessageSize = 16 * 1024 * 1024

        lock.lock()
        session = s
        task = t
        state = .connecting
        lock.unlock()
        publish()
        t.resume()
        queue.async { [weak self] in
            self?.receiveLoop(task: t)
        }
        startPingTimer(task: t)
    }

    // MARK: - Receive

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let s):
                    self.handleMessage(s, task: task)
                case .data(let d):
                    if let s = String(data: d, encoding: .utf8) {
                        self.handleMessage(s, task: task)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop(task: task)
            case .failure(let error):
                self.handleDisconnect(task: task, session: nil, error: "receive_failed: \(error.localizedDescription)")
            }
        }
    }

    private func handleMessage(_ text: String, task: URLSessionWebSocketTask) {
        lock.lock()
        lastMessageMs = PAHttpUtil.nowMs()
        messagesReceived += 1
        lock.unlock()

        guard let obj = PAJSON.parse(text) as? PAObject else {
            send(["type": "error", "ok": false, "error": "invalid JSON message"], task: task)
            return
        }
        let type = PAJSON.stringValue(obj["type"]).lowercased()
        if type == "ping" {
            send(["type": "pong", "ts": PAHttpUtil.nowMs()], task: task)
            return
        }
        if type == "pong" || type == "hello_ack" || type == "welcome" || type == "ready" {
            return
        }
        if type == "auth" && !PAJSON.has(obj, "op") && !PAJSON.has(obj, "batch") {
            return
        }
        var request: PAObject?
        if PAJSON.has(obj, "op") || PAJSON.has(obj, "batch") {
            request = obj
        } else if type == "rpc" {
            if let inner = obj["request"] as? PAObject {
                request = inner
            } else if let inner = obj["params"] as? PAObject, let innerOp = obj["op"] as? String, !innerOp.isEmpty {
                var copy = inner
                copy["op"] = innerOp
                request = copy
            }
        }
        guard var req = request else {
            send([
                "type": "error",
                "ok": false,
                "error": "invalid message: expected {id,op,params}, {batch:[...]} or {type:\"ping\"}"
            ], task: task)
            return
        }
        let id: Any? = obj["id"] ?? req["id"]
        if req["id"] == nil, let id = id {
            req["id"] = id
        }
        let handler = rpcHandler
        var out = handler?(req) ?? ["ok": false, "error": "relay rpc handler is not configured"]
        out["type"] = "rpc_result"
        if let id = id {
            out["id"] = id
        }
        lock.lock()
        rpcRequests += 1
        lock.unlock()
        send(out, task: task)
    }

    private func send(_ obj: PAObject, task: URLSessionWebSocketTask?) {
        guard let task = task else { return }
        guard let text = PAJSON.string(obj) else { return }
        task.send(.string(text)) { [weak self] error in
            guard let self = self, let error = error else { return }
            self.lock.lock()
            self.lastError = "send_failed: \(error.localizedDescription)"
            self.lock.unlock()
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.lock()
        if self.task !== webSocketTask {
            lock.unlock()
            return
        }
        state = .connected
        connectedSinceMs = PAHttpUtil.nowMs()
        lastError = ""
        reconnectAttempts = 0
        let name = deviceName
        lock.unlock()
        publish()
        let hello: PAObject = [
            "type": "hello",
            "app": "PixelAgent",
            "platform": "ios",
            "version": AgentInfo.version,
            "build": AgentInfo.build,
            "device": name,
            "ops": AgentOps.supported,
            "capabilities": ["rpc", "batch", "ping"],
            "ts": PAHttpUtil.nowMs()
        ]
        send(hello, task: webSocketTask)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        handleDisconnect(task: webSocketTask, session: session, error: "closed code=\(closeCode.rawValue) \(reasonText)".trimmingCharacters(in: .whitespaces))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            handleDisconnect(task: nil, session: session, error: error.localizedDescription)
        }
    }

    private func handleDisconnect(task: URLSessionWebSocketTask?, session: URLSession?, error: String) {
        lock.lock()
        if let s = session, self.session !== s {
            lock.unlock()
            return
        }
        if let t = task, self.task !== t {
            lock.unlock()
            return
        }
        let enabled = enabledFlag
        let wasLive = (state == .connected || state == .connecting)
        lastError = error
        state = enabled ? .waiting : .disabled
        if wasLive && enabled { totalReconnects += 1 }
        let oldTask = self.task
        let oldSession = self.session
        self.task = nil
        self.session = nil
        lock.unlock()

        stopPingTimer()
        oldTask?.cancel(with: .goingAway, reason: nil)
        oldSession?.invalidateAndCancel()
        publish()
        if enabled {
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        cancelPendingReconnect()
        lock.lock()
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        lock.unlock()
        let delay = min(30.0, pow(2.0, Double(min(attempt - 1, 5))))
        let work = DispatchWorkItem { [weak self] in
            self?.connect()
        }
        lock.lock()
        reconnectWork = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPendingReconnect() {
        lock.lock()
        let work = reconnectWork
        reconnectWork = nil
        lock.unlock()
        work?.cancel()
    }

    private func teardownTask() {
        stopPingTimer()
        lock.lock()
        let oldTask = task
        let oldSession = session
        task = nil
        session = nil
        lock.unlock()
        oldTask?.cancel(with: .goingAway, reason: nil)
        oldSession?.invalidateAndCancel()
    }

    private func startPingTimer(task: URLSessionWebSocketTask) {
        stopPingTimer()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 25, repeating: 25)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let connected = (self.state == .connected)
            self.lock.unlock()
            if connected {
                task.sendPing { [weak self] error in
                    guard let self = self, let error = error else { return }
                    self.lock.lock()
                    self.lastError = "ping_failed: \(error.localizedDescription)"
                    self.lock.unlock()
                }
            }
        }
        lock.lock()
        pingTimer = t
        lock.unlock()
        t.resume()
    }

    private func stopPingTimer() {
        lock.lock()
        let t = pingTimer
        pingTimer = nil
        lock.unlock()
        t?.cancel()
    }

    // MARK: - State / status

    private func setState(_ s: State, error: String) {
        lock.lock()
        state = s
        if !error.isEmpty { lastError = error }
        lock.unlock()
        publish()
    }

    private func publish() {
        onStateChange?(status())
    }

    private func maskURL(_ raw: String) -> String {
        guard let comps = URLComponents(string: raw) else { return raw }
        var out = URLComponents()
        out.scheme = comps.scheme
        out.host = comps.host
        out.port = comps.port
        out.path = comps.path
        return out.string ?? raw
    }

    func status() -> PAObject {
        let tokenSet = !AppSettings.shared.relayToken.isEmpty
        lock.lock()
        defer { lock.unlock() }
        return [
            "enabled": enabledFlag,
            "state": state.rawValue,
            "connected": state == .connected,
            "url": maskURL(configuredURL),
            "device_name": deviceName,
            "token_set": tokenSet,
            "connected_since_ms": connectedSinceMs,
            "last_message_ms": lastMessageMs,
            "messages_received": messagesReceived,
            "rpc_requests": rpcRequests,
            "reconnect_attempts": reconnectAttempts,
            "total_reconnects": totalReconnects,
            "last_error": lastError
        ]
    }
}
