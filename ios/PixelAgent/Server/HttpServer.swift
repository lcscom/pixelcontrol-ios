import Foundation
import Network

struct HttpRequest {
    let method: String
    let target: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    var body: Data
    let clientAddress: String
}

/// NWListener based HTTP/1.1 + WebSocket + MJPEG server for PixelAgent iOS.
/// Routes (same wire format as the Android HttpRpcServer):
///   GET  /health          - open (no auth) status: version, iOS/model, battery, uptime, broadcast, ops
///   POST /rpc             - Bearer; single {op,params} or {batch:[...]}
///   GET  /ws              - RFC 6455 WebSocket bidirectional RPC (+ jwt-free Bearer/first-frame auth)
///   GET  /console         - open built-in HTML console
///   POST /console/session - Bearer; 10 min console session token for <img src="/stream?session=...">
///   GET  /stream          - MJPEG of the latest ReplayKit broadcast frame (Bearer/session/?token=)
///   GET  /frame           - single JPEG frame (Bearer/session/?token=)
///   POST /proxy           - Bearer; device-network HTTP/TCP proxy (proxy_forward params)
///   GET  /                - Bearer; app info
final class HttpServer {

    private let core = AgentCore.shared
    private let queue = DispatchQueue(label: "app.withpic.pixelagent.http", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HttpConnection] = [:]
    private let lock = NSLock()
    private(set) var port: Int = 8765
    private(set) var bindLAN: Bool = false
    private(set) var running: Bool = false

    var onStatusChange: ((Bool, String?) -> Void)?

    // MARK: - Lifecycle

    /// Starts listening. Returns nil on success or an error message.
    func start(port: Int, bindLAN: Bool) -> String? {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return "invalid port: \(port)"
        }
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
        }
        if !bindLAN {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
        }
        do {
            let newListener: NWListener
            if bindLAN {
                newListener = try NWListener(using: params, on: nwPort)
            } else {
                newListener = try NWListener(using: params)
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.lock.lock()
                    self.running = true
                    self.lock.unlock()
                    ServerStats.shared.resetServerUptime()
                    self.onStatusChange?(true, nil)
                case .failed(let error):
                    self.lock.lock()
                    self.running = false
                    self.lock.unlock()
                    self.onStatusChange?(false, "listener failed: \(error.localizedDescription)")
                case .waiting(let error):
                    self.lock.lock()
                    self.running = false
                    self.lock.unlock()
                    self.onStatusChange?(false, "listener waiting: \(error.localizedDescription)")
                case .cancelled:
                    self.lock.lock()
                    self.running = false
                    self.lock.unlock()
                    self.onStatusChange?(false, nil)
                default:
                    break
                }
            }
            self.port = port
            self.bindLAN = bindLAN
            self.listener = newListener
            newListener.start(queue: queue)
            return nil
        } catch {
            return "listener start failed: \(error.localizedDescription)"
        }
    }

    func stop() {
        lock.lock()
        let l = listener
        listener = nil
        running = false
        let conns = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        l?.cancel()
        for c in conns { c.close() }
        WebSocketHub.shared.closeAll()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let client = HttpConnection.remoteAddress(connection)
        let hc = HttpConnection(connection: connection, queue: queue, clientAddress: client, server: self)
        lock.lock()
        connections[ObjectIdentifier(hc)] = hc
        lock.unlock()
        hc.onClosed = { [weak self, weak hc] in
            guard let self = self else { return }
            self.lock.lock()
            if let hc = hc { self.connections.removeValue(forKey: ObjectIdentifier(hc)) }
            self.lock.unlock()
        }
        hc.start()
    }

    // MARK: - Routing

    func route(_ req: HttpRequest, connection hc: HttpConnection, leftover: Data) {
        ServerStats.shared.requestServed()
        let path = req.path
        let method = req.method

        // GET /console — static HTML/JS shell with no device data or secrets.
        if path == "/console" {
            if method != "GET" {
                hc.respondError(status: 405, "method not allowed")
                return
            }
            hc.respondHTML(status: 200, ConsoleHTML.html)
            return
        }

        // GET /ws — RFC 6455 WebSocket upgrade.
        if path == "/ws" {
            handleWebSocketUpgrade(req, hc: hc, leftover: leftover)
            return
        }

        // /stream and /frame accept Bearer header, console session or ?token=.
        if path == "/stream" || path == "/frame" {
            if method != "GET" {
                hc.respondError(status: 405, "use GET")
                return
            }
            let sessionOk = core.sessions.isValid(req.query["session"])
            let tokenOk = core.checkToken(req.query["token"])
            let headerOk = core.checkAuthorization(req.headers["authorization"])
            if !(sessionOk || tokenOk || headerOk) {
                hc.respondJSON(status: 401, ["ok": false, "error": "unauthorized"])
                return
            }
            if path == "/frame" {
                handleFrame(req, hc: hc)
            } else {
                handleStream(req, hc: hc)
            }
            return
        }

        // GET /health — open by design (no auth, no secrets): version, iOS/model, battery,
        // uptime, ReplayKit broadcast state and the list of available ops.
        if path == "/health" {
            if method != "GET" && method != "POST" {
                hc.respondError(status: 405, "method not allowed")
                return
            }
            hc.respondJSON(status: 200, core.health())
            return
        }

        // Everything else requires Authorization: Bearer <token>.
        if !core.checkAuthorization(req.headers["authorization"]) {
            hc.respondJSON(status: 401, ["ok": false, "error": "unauthorized"])
            return
        }

        switch path {
        case "/rpc":
            if method != "POST" {
                hc.respondError(status: 405, "use POST")
                return
            }
            handleRpc(req, hc: hc)
        case "/proxy":
            if method != "POST" {
                hc.respondError(status: 405, "use POST")
                return
            }
            handleProxy(req, hc: hc)
        case "/console/session":
            if method != "POST" {
                hc.respondError(status: 405, "use POST")
                return
            }
            let created = core.sessions.create()
            hc.respondJSON(status: 200, ["ok": true, "session": created.session, "ttl_s": created.ttlS])
        case "/":
            hc.respondJSON(status: 200, [
                "ok": true,
                "app": AgentInfo.appName,
                "platform": "ios",
                "version": AgentInfo.version,
                "build": AgentInfo.build,
                "endpoints": AgentInfo.endpoints,
                "auth": "Authorization: Bearer <token>",
                "health_requires_auth": false,
                "console_path": "/console",
                "ws_path": "/ws",
                "stream_path": "/stream",
                "frame_path": "/frame",
                "proxy_path": "/proxy"
            ])
        default:
            hc.respondError(status: 404, "not found: \(path)")
        }
    }

    // MARK: - /rpc

    private func handleRpc(_ req: HttpRequest, hc: HttpConnection) {
        let text = String(data: req.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            hc.respondError(status: 400, "empty body")
            return
        }
        guard let parsed = PAJSON.parse(text), let obj = parsed as? PAObject else {
            hc.respondError(status: 400, "invalid JSON body")
            return
        }
        let res = core.processRpc(obj, client: req.clientAddress, source: "http")
        hc.respondJSON(status: 200, res)
    }

    // MARK: - /proxy

    private func handleProxy(_ req: HttpRequest, hc: HttpConnection) {
        let text = String(data: req.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var obj: PAObject = [:]
        if !text.isEmpty {
            guard let parsed = PAJSON.parse(text), let o = parsed as? PAObject else {
                hc.respondError(status: 400, "invalid JSON body")
                return
            }
            obj = o
        }
        var params = obj
        if let nested = obj["params"] as? PAObject, !PAJSON.has(obj, "url"), !PAJSON.has(obj, "mode"), !PAJSON.has(obj, "host") {
            params = nested
        }
        let outcome = core.executeSerialized(op: "proxy_forward", params: params)
        if let message = outcome.error {
            let status: Int
            if message.hasPrefix("private_network_blocked") {
                status = 403
            } else if message.hasPrefix("dns_failed") || message.hasPrefix("invalid") || message.hasPrefix("missing") || message.hasPrefix("unsupported") || message.hasPrefix("port out of range") || message.hasPrefix("url ") || message.hasPrefix("too many") || message.hasPrefix("header ") || message.hasPrefix("send data") || message.hasPrefix("request body") || message.hasPrefix("invalid_time") {
                status = 400
            } else if message.hasPrefix("proxy_") {
                status = 400
            } else {
                status = 400
            }
            hc.respondJSON(status: status, ProxyOps.error(message))
            return
        }
        var res = outcome.result ?? ProxyOps.error("proxy_failed: empty result")
        res["op"] = "proxy_forward"
        hc.respondJSON(status: 200, res)
    }

    // MARK: - /frame

    private func handleFrame(_ req: HttpRequest, hc: HttpConnection) {
        let quality = PAHttpUtil.clampInt(PAHttpUtil.parseIntOr(req.query["quality"], 80), 1, 100)
        let maxWidth = PAHttpUtil.clampInt(PAHttpUtil.parseIntOr(req.query["max_width"], 0), 0, 4096)
        guard let frame = ScreenOps.latestStreamFrame(quality: quality, maxWidth: maxWidth) else {
            hc.respondJSON(status: 503, [
                "ok": false,
                "error": "screen capture unavailable: no ReplayKit broadcast frame and no in-app snapshot",
                "broadcast_active": SharedFrameStore.shared.broadcastStatus().active
            ])
            return
        }
        hc.respond(status: 200, body: frame.data, contentType: "image/jpeg", headers: [
            "X-Frame-Width": "\(frame.width)",
            "X-Frame-Height": "\(frame.height)",
            "X-Frame-Source": frame.source,
            "X-Frame-Bytes": "\(frame.data.count)"
        ])
    }

    // MARK: - /stream (MJPEG)

    private static let streamBoundary = "pixelagentframe"

    private func handleStream(_ req: HttpRequest, hc: HttpConnection) {
        let fps = PAHttpUtil.clampInt(PAHttpUtil.parseIntOr(req.query["fps"], 3), 1, 10)
        let quality = PAHttpUtil.clampInt(PAHttpUtil.parseIntOr(req.query["quality"], 60), 1, 100)
        let maxWidth = PAHttpUtil.clampInt(PAHttpUtil.parseIntOr(req.query["max_width"], 720), 0, 4096)

        guard ScreenOps.latestStreamFrame(quality: quality, maxWidth: maxWidth) != nil else {
            hc.respondJSON(status: 503, [
                "ok": false,
                "error": "screen stream unavailable: start the ReplayKit screen broadcast from the PixelAgent Broadcast tab (no frame in the App Group container)",
                "broadcast_active": SharedFrameStore.shared.broadcastStatus().active
            ])
            return
        }

        hc.handoff()
        let head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: multipart/x-mixed-replace; boundary=\(HttpServer.streamBoundary)\r\n" +
            "Cache-Control: no-store, no-cache\r\n" +
            "Pragma: no-cache\r\n" +
            "Connection: close\r\n" +
            "X-Frame-FPS: \(fps)\r\n" +
            "\r\n"
        hc.connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        startStreamLoop(connection: hc.connection, fps: fps, quality: quality, maxWidth: maxWidth)
    }

    private func startStreamLoop(connection: NWConnection, fps: Int, quality: Int, maxWidth: Int) {
        let streamQueue = DispatchQueue(label: "app.withpic.pixelagent.stream")
        let timer = DispatchSource.makeTimerSource(queue: streamQueue)
        let lock = NSLock()
        var closed = false
        var counted = false

        func markClosed() {
            lock.lock()
            if counted {
                lock.unlock()
                return
            }
            counted = true
            closed = true
            lock.unlock()
            ServerStats.shared.streamClosed()
            timer.cancel()
            connection.cancel()
        }

        let boundary = HttpServer.streamBoundary
        let interval = DispatchTimeInterval.milliseconds(max(100, 1000 / max(fps, 1)))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(20))
        timer.setEventHandler {
            lock.lock()
            let isClosed = closed
            lock.unlock()
            if isClosed { return }
            guard let frame = ScreenOps.latestStreamFrame(quality: quality, maxWidth: maxWidth) else {
                return
            }
            var part = Data()
            let header = "--\(boundary)\r\nContent-Type: image/jpeg\r\nContent-Length: \(frame.data.count)\r\nX-Frame-Source: \(frame.source)\r\n\r\n"
            part.append(Data(header.utf8))
            part.append(frame.data)
            part.append(Data("\r\n".utf8))
            connection.send(content: part, completion: .contentProcessed { error in
                if error != nil {
                    markClosed()
                } else {
                    ServerStats.shared.frameSent()
                }
            })
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                markClosed()
            default:
                break
            }
        }
        ServerStats.shared.streamOpened()
        timer.resume()
    }

    // MARK: - /ws upgrade

    private func handleWebSocketUpgrade(_ req: HttpRequest, hc: HttpConnection, leftover: Data) {
        if req.method != "GET" {
            hc.respondError(status: 405, "use GET")
            return
        }
        let upgrade = (req.headers["upgrade"] ?? "").lowercased()
        let connectionHeader = (req.headers["connection"] ?? "").lowercased()
        if !upgrade.contains("websocket") || !connectionHeader.contains("upgrade") {
            hc.respondError(status: 400, "websocket upgrade required: send GET /ws with Upgrade: websocket, Connection: Upgrade, Sec-WebSocket-Key and Sec-WebSocket-Version: 13")
            return
        }
        if let version = req.headers["sec-websocket-version"], version.trimmingCharacters(in: .whitespaces) != "13" {
            hc.respond(status: 426, body: PAJSON.data(["ok": false, "error": "unsupported websocket version: \(version)"]) ?? Data(), contentType: "application/json; charset=utf-8", headers: ["Sec-WebSocket-Version": "13"])
            return
        }
        guard let key = req.headers["sec-websocket-key"], WebSocketFraming.isValidClientKey(key) else {
            hc.respondError(status: 400, "invalid Sec-WebSocket-Key")
            return
        }
        let preAuthenticated = core.checkAuthorization(req.headers["authorization"]) || core.checkToken(req.query["token"])
        let accept = WebSocketFraming.acceptKey(key)
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        hc.handoff()
        hc.connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        let ws = WebSocketConnection(connection: hc.connection, queue: hc.queue, clientAddress: hc.clientAddress, leftover: leftover)
        let session = WebSocketSession(ws: ws, core: core, client: hc.clientAddress, preAuthenticated: preAuthenticated)
        WebSocketHub.shared.add(session)
        ServerStats.shared.wsOpened()
        ws.onClosed = {
            WebSocketHub.shared.remove(session)
            ServerStats.shared.wsClosed()
        }
        session.start()
    }
}

/// One accepted TCP connection. Parses a single HTTP/1.1 request (Content-Length body up to 16 MB)
/// and either sends a normal response (Connection: close) or hands the socket to /ws or /stream.
final class HttpConnection {

    let connection: NWConnection
    let queue: DispatchQueue
    let clientAddress: String
    var onClosed: (() -> Void)?

    private weak var server: HttpServer?
    private var buffer = Data()
    private var headersParsed = false
    private var request: HttpRequest?
    private var contentLength = 0
    private let headerLimit = 65536
    private var handedOff = false
    private var responded = false
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue, clientAddress: String, server: HttpServer) {
        self.connection = connection
        self.queue = queue
        self.clientAddress = clientAddress
        self.server = server
    }

    static func remoteAddress(_ connection: NWConnection) -> String {
        if case let .hostPort(host, _) = connection.endpoint {
            return "\(host)"
        }
        return ""
    }

    func start() {
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if self.handedOff || self.closed || self.responded { return }
            if let data = data, !data.isEmpty { self.buffer.append(data) }
            if error != nil {
                self.close()
                return
            }
            self.processBuffer()
            if self.handedOff || self.closed || self.responded { return }
            if isComplete {
                self.close()
                return
            }
            self.receive()
        }
    }

    private func processBuffer() {
        if !headersParsed {
            guard let marker = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > headerLimit {
                    responded = true
                    respondError(status: 431, "headers too large")
                }
                return
            }
            if marker.lowerBound > headerLimit {
                responded = true
                respondError(status: 431, "headers too large")
                return
            }
            let headerData = buffer.subdata(in: buffer.startIndex..<marker.lowerBound)
            buffer.removeFirst(marker.upperBound - buffer.startIndex)
            guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                responded = true
                respondError(status: 400, "malformed request headers")
                return
            }
            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first, !requestLine.isEmpty else {
                responded = true
                respondError(status: 400, "malformed request line")
                return
            }
            let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            if parts.count < 2 {
                responded = true
                respondError(status: 400, "malformed request line")
                return
            }
            let method = parts[0].uppercased()
            let target = parts[1]
            var headers: [String: String] = [:]
            var totalBytes = requestLine.count
            for line in lines.dropFirst() {
                if line.isEmpty { continue }
                totalBytes += line.count + 2
                if totalBytes > headerLimit {
                    responded = true
                    respondError(status: 431, "headers too large")
                    return
                }
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                if let existing = headers[key] {
                    headers[key] = existing + ", " + value
                } else {
                    headers[key] = value
                }
            }

            if let expect = headers["expect"], expect.lowercased().contains("100-continue") {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }

            var cl = 0
            if let rawCl = headers["content-length"] {
                guard let parsed = Int(rawCl.trimmingCharacters(in: .whitespaces)), parsed >= 0 else {
                    responded = true
                    respondError(status: 400, "bad content-length")
                    return
                }
                if parsed > AgentCore.maxRequestBytes {
                    responded = true
                    respondError(status: 413, "body too large")
                    return
                }
                cl = parsed
            }
            contentLength = cl
            var path = target
            if let qIndex = path.firstIndex(of: "?") {
                path = String(path[..<qIndex])
            }
            let query = PAHttpUtil.parseQuery(target)
            request = HttpRequest(method: method, target: target, path: path, query: query, headers: headers, body: Data(), clientAddress: clientAddress)
            headersParsed = true
        }

        guard var req = request else { return }
        if buffer.count < contentLength { return }
        if contentLength > 0 {
            req.body = Data(buffer.prefix(contentLength))
            buffer.removeFirst(min(contentLength, buffer.count))
        }
        request = nil
        let leftover = buffer
        buffer = Data()
        if !handedOff && !responded {
            responded = true
            server?.route(req, connection: self, leftover: leftover)
        }
    }

    // MARK: - Handoff / respond

    func handoff() {
        handedOff = true
    }

    func respond(status: Int, body: Data, contentType: String, headers: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(PAHttpUtil.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        if status == 401 {
            head += "WWW-Authenticate: Bearer realm=\"PixelAgent\"\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    func respondJSON(status: Int, _ obj: PAObject, headers: [String: String] = [:]) {
        let body = PAJSON.data(obj) ?? Data("{\"ok\":false,\"error\":\"json_encode_failed\"}".utf8)
        respond(status: status, body: body, contentType: "application/json; charset=utf-8", headers: headers)
    }

    func respondError(status: Int, _ message: String, extra: PAObject = [:], headers: [String: String] = [:]) {
        var o: PAObject = ["ok": false, "error": message]
        for (k, v) in extra { o[k] = v }
        respondJSON(status: status, o, headers: headers)
    }

    func respondHTML(status: Int, _ html: String) {
        respond(status: status, body: Data(html.utf8), contentType: "text/html; charset=utf-8")
    }

    func close() {
        if closed { return }
        closed = true
        connection.cancel()
        onClosed?()
    }
}
