import Foundation
import Network

/// proxy_forward / POST /proxy — performs HTTP/HTTPS or short TCP exchanges from the
/// device's own network. Loopback / private / link-local destinations are refused unless
/// `allow_private:true` is passed explicitly (same policy as the Android ProxySupport).
enum ProxyOps {

    static let opName = "proxy_forward"
    static let defaultTimeoutMs = 10000
    static let maxTimeoutMs = 60000
    static let defaultMaxBodyBytes = 65536
    static let maxBodyBytes = 1024 * 1024
    static let maxHeaderCount = 64
    static let maxHeaderValue = 4096
    static let defaultTcpTimeoutMs = 5000
    static let maxTcpTimeoutMs = 30000
    static let defaultMaxReadBytes = 4096
    static let maxReadBytes = 65536
    static let maxSendBytes = 65536
    static let defaultTcpReadTimeoutMs = 1500
    static let maxTcpReadTimeoutMs = 30000

    static func error(_ message: String) -> PAObject {
        return ["ok": false, "op": opName, "error": message]
    }

    static func handle(_ params: PAObject) throws -> PAObject {
        let p = params
        let modeRaw = PAJSON.stringValue(p["mode"], "").trimmingCharacters(in: .whitespaces).lowercased()
        let mode: String
        if modeRaw.isEmpty {
            mode = PAJSON.has(p, "url") ? "http" : (PAJSON.has(p, "host") ? "tcp" : "http")
        } else {
            mode = modeRaw
        }
        if mode == "tcp" {
            return try tcpForward(p)
        }
        if mode == "http" || mode == "https" {
            return try httpForward(p)
        }
        throw PAAgentError("unsupported mode: \(mode) (use http or tcp)")
    }

    // MARK: - HTTP forward

    private static func httpForward(_ p: PAObject) throws -> PAObject {
        let rawUrl = PAJSON.stringValue(p["url"], "")
        let url = try NetworkOps.validateProbeUrl(rawUrl)
        let method = PAJSON.stringValue(p["method"], "GET").trimmingCharacters(in: .whitespaces).uppercased()
        let allowedMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
        if !allowedMethods.contains(method) { throw PAAgentError("unsupported method: \(method)") }
        let timeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(p["timeout_ms"], defaultTimeoutMs), 100, maxTimeoutMs)
        let maxBody = PAHttpUtil.clampInt(PAJSON.intValue(p["max_body_bytes"], defaultMaxBodyBytes), 0, maxBodyBytes)
        let allowPrivate = PAJSON.boolValue(p["allow_private"], false)
        let follow = !PAJSON.has(p, "follow_redirects") || PAJSON.boolValue(p["follow_redirects"], true)

        guard let host = url.host, !host.isEmpty else {
            throw PAAgentError("url needs a host")
        }
        try checkDestination(host: host, allowPrivate: allowPrivate)

        var reqHeaders: [String: String] = [:]
        if let rawHeaders = p["headers"] as? PAObject {
            if rawHeaders.count > maxHeaderCount { throw PAAgentError("too many headers (max \(maxHeaderCount))") }
            for (k, v) in rawHeaders {
                if k.isEmpty { throw PAAgentError("invalid empty header name") }
                let s = PAJSON.stringValue(v)
                if s.contains("\r") || s.contains("\n") { throw PAAgentError("invalid header value for \(k): CR/LF not allowed") }
                if s.count > maxHeaderValue { throw PAAgentError("header value too long for \(k) (max \(maxHeaderValue))") }
                reqHeaders[k] = s
            }
        }
        let reqBody = PAJSON.stringValue(p["body"], "")
        if reqBody.utf8.count > maxBodyBytes { throw PAAgentError("request body too large (max \(maxBodyBytes))") }

        var res: PAObject = [
            "op": opName,
            "mode": "http",
            "url": url.absoluteString,
            "method": method,
            "timeout_ms": timeoutMs,
            "allow_private": allowPrivate
        ]

        let t0 = DispatchTime.now().uptimeNanoseconds
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Double(timeoutMs) / 1000.0
        request.setValue("PixelAgent/\(AgentInfo.version)", forHTTPHeaderField: "User-Agent")
        for (k, v) in reqHeaders { request.setValue(v, forHTTPHeaderField: k) }
        if ["POST", "PUT", "PATCH", "DELETE"].contains(method) && !reqBody.isEmpty {
            request.httpBody = reqBody.data(using: .utf8)
        }

        let delegate = HttpProbeDelegate(maxBody: maxBody, followRedirects: follow)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Double(timeoutMs) / 1000.0
        config.timeoutIntervalForResource = Double(timeoutMs) / 1000.0
        config.httpShouldSetCookies = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        let task = session.dataTask(with: request)
        delegate.attach(task)
        task.resume()

        let finished = delegate.wait(ms: timeoutMs + 2000)
        if !finished { task.cancel() }
        session.finishTasksAndInvalidate()
        let elapsed = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))

        if !finished {
            res["ok"] = false
            res["elapsed_ms"] = elapsed
            res["error"] = "proxy_failed: timed out after \(timeoutMs) ms"
            return res
        }
        if let err = delegate.error {
            res["ok"] = false
            res["elapsed_ms"] = elapsed
            res["error"] = "proxy_failed: \(err.localizedDescription)"
            return res
        }
        guard delegate.statusCode > 0 else {
            res["ok"] = false
            res["elapsed_ms"] = elapsed
            res["error"] = "proxy_failed: no HTTP response"
            return res
        }

        let bodyData = delegate.bodyData
        let truncated = delegate.truncated || delegate.totalRead > bodyData.count
        res["ok"] = true
        res["status"] = delegate.statusCode
        res["content_type"] = delegate.contentType
        res["headers"] = delegate.headers
        res["bytes_read"] = delegate.totalRead
        res["truncated"] = truncated
        res["elapsed_ms"] = elapsed
        res["body"] = String(data: bodyData, encoding: .utf8) ?? bodyData.base64EncodedString()
        res["body_bytes"] = bodyData.count
        return res
    }

    // MARK: - TCP forward

    private static func tcpForward(_ p: PAObject) throws -> PAObject {
        let host = PAJSON.stringValue(p["host"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty { throw PAAgentError("missing param: host") }
        let port = PAJSON.intValue(p["port"], -1)
        if port < 1 || port > 65535 { throw PAAgentError("port out of range (1..65535)") }
        let timeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(p["timeout_ms"], defaultTcpTimeoutMs), 100, maxTcpTimeoutMs)
        let readTimeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(p["read_timeout_ms"], defaultTcpReadTimeoutMs), 100, maxTcpReadTimeoutMs)
        let maxRead = PAHttpUtil.clampInt(PAJSON.intValue(p["max_read_bytes"], defaultMaxReadBytes), 0, maxReadBytes)
        let allowPrivate = PAJSON.boolValue(p["allow_private"], false)

        var sendBytes = Data()
        if let b64 = p["data_base64"] as? String, !b64.isEmpty {
            guard let decoded = Data(base64Encoded: b64) else { throw PAAgentError("invalid data_base64") }
            sendBytes = decoded
        } else if let s = p["send"] as? String {
            sendBytes = s.data(using: .utf8) ?? Data()
        }
        if sendBytes.count > maxSendBytes { throw PAAgentError("send data too large (max \(maxSendBytes))") }

        try checkDestination(host: host, allowPrivate: allowPrivate)

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw PAAgentError("port out of range (1..65535)")
        }
        let exchange = TCPExchange(host: host, port: nwPort, timeoutMs: timeoutMs, readTimeoutMs: readTimeoutMs, maxRead: maxRead, sendBytes: sendBytes)
        var res = exchange.run()
        res["op"] = opName
        res["mode"] = "tcp"
        res["host"] = host
        res["port"] = port
        res["timeout_ms"] = timeoutMs
        res["read_timeout_ms"] = readTimeoutMs
        res["allow_private"] = allowPrivate
        return res
    }

    // MARK: - Private network guard

    /// Resolves the host and refuses private / loopback / link-local destinations unless
    /// allowPrivate is true. Throws PAAgentError("dns_failed: ...") or
    /// PAAgentError("private_network_blocked: ...").
    static func checkDestination(host: String, allowPrivate: Bool) throws {
        if allowPrivate { return }
        let resolved = NetworkOps.resolveAddresses(host: host)
        if resolved.v4.isEmpty && resolved.v6.isEmpty {
            throw PAAgentError("dns_failed: \(host)\(resolved.error.map { " (\($0))" } ?? "")")
        }
        for ip in resolved.v4 {
            if isPrivateIPv4(ip) {
                throw PAAgentError("private_network_blocked: \(host) resolves to \(ip) (pass allow_private:true to permit private/LAN destinations)")
            }
        }
        for ip in resolved.v6 {
            if isPrivateIPv6(ip) {
                throw PAAgentError("private_network_blocked: \(host) resolves to \(ip) (pass allow_private:true to permit private/LAN destinations)")
            }
        }
    }

    static func isPrivateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        if parts.count != 4 { return true }
        let b0 = parts[0], b1 = parts[1], b2 = parts[2]
        if b0 == 0 { return true }                                // 0.0.0.0/8
        if b0 == 127 { return true }                              // loopback
        if b0 == 10 { return true }                               // private
        if b0 == 172 && b1 >= 16 && b1 <= 31 { return true }      // 172.16/12
        if b0 == 192 && b1 == 168 { return true }                 // 192.168/16
        if b0 == 169 && b1 == 254 { return true }                 // link-local
        if b0 == 100 && b1 >= 64 && b1 <= 127 { return true }     // CGNAT 100.64/10
        if b0 == 192 && b1 == 0 && b2 == 0 { return true }        // 192.0.0.0/24
        if b0 == 192 && b1 == 0 && b2 == 2 { return true }        // TEST-NET-1
        if b0 == 198 && (b1 == 18 || b1 == 19) { return true }    // benchmarking
        if b0 == 198 && b1 == 51 && b2 == 100 { return true }     // TEST-NET-2
        if b0 == 203 && b1 == 0 && b2 == 113 { return true }      // TEST-NET-3
        if b0 >= 224 { return true }                              // multicast / reserved
        return false
    }

    static func isPrivateIPv6(_ ip: String) -> Bool {
        let lower = ip.lowercased()
        let base = lower.components(separatedBy: "%").first ?? lower
        if base == "::" || base == "::1" { return true }
        if base.hasPrefix("fe8") || base.hasPrefix("fe9") || base.hasPrefix("fea") || base.hasPrefix("feb") { return true } // link-local fe80::/10
        if base.hasPrefix("fc") || base.hasPrefix("fd") { return true }  // ULA fc00::/7
        if base.hasPrefix("ff") { return true }                          // multicast
        if base.hasPrefix("fec") || base.hasPrefix("fed") || base.hasPrefix("fee") || base.hasPrefix("fef") { return true } // site-local fec0::/10
        if base.hasPrefix("::ffff:") {
            let v4 = String(base.dropFirst("::ffff:".count))
            if isPrivateIPv4(v4) { return true }
        }
        return false
    }

    static func isPrivateAddress(_ ip: String) -> Bool {
        if ip.contains(":") { return isPrivateIPv6(ip) }
        return isPrivateIPv4(ip)
    }
}

/// Short TCP exchange over NWConnection for proxy_forward mode:"tcp".
private final class TCPExchange {

    private let host: String
    private let port: NWEndpoint.Port
    private let timeoutMs: Int
    private let readTimeoutMs: Int
    private let maxRead: Int
    private let sendBytes: Data

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.withpic.pixelagent.proxytcp")
    private var connection: NWConnection?
    private var finished = false
    private var connected = false
    private var failureMessage = ""
    private var data = Data()
    private var timedOut = false
    private var truncated = false

    init(host: String, port: NWEndpoint.Port, timeoutMs: Int, readTimeoutMs: Int, maxRead: Int, sendBytes: Data) {
        self.host = host
        self.port = port
        self.timeoutMs = timeoutMs
        self.readTimeoutMs = readTimeoutMs
        self.maxRead = maxRead
        self.sendBytes = sendBytes
    }

    func run() -> PAObject {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        connection = conn
        let connectSem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                connectSem.signal()
            case .failed(let err):
                self.lock.lock()
                if !self.connected { self.failureMessage = err.localizedDescription }
                self.lock.unlock()
                connectSem.signal()
                self.finishOnce(doneSem)
            case .waiting(let err):
                self.lock.lock()
                if !self.connected { self.failureMessage = err.localizedDescription }
                self.lock.unlock()
                connectSem.signal()
                self.finishOnce(doneSem)
            case .cancelled:
                connectSem.signal()
                self.finishOnce(doneSem)
            default:
                break
            }
        }
        conn.start(queue: queue)

        let connectResult = connectSem.wait(timeout: .now() + .milliseconds(timeoutMs))
        if connectResult == .timedOut {
            conn.cancel()
            return failResult("connect timed out after \(timeoutMs) ms", t0: t0)
        }
        lock.lock()
        let ready = !finished
        let connectFailure = failureMessage
        connected = ready
        lock.unlock()
        if !ready {
            conn.cancel()
            return failResult(connectFailure.isEmpty ? "connection failed" : connectFailure, t0: t0)
        }

        let sendSem = DispatchSemaphore(value: 0)
        if sendBytes.isEmpty {
            sendSem.signal()
        } else {
            conn.send(content: sendBytes, completion: .contentProcessed { [weak self] err in
                if let err = err {
                    self?.lock.lock()
                    if self?.connected == false { self?.failureMessage = err.localizedDescription }
                    self?.lock.unlock()
                }
                sendSem.signal()
            })
        }
        _ = sendSem.wait(timeout: .now() + .milliseconds(timeoutMs))

        if maxRead > 0 {
            let deadline = DispatchTime.now() + .milliseconds(readTimeoutMs)
            receiveLoop(conn: conn, deadline: deadline, doneSem: doneSem)
            _ = doneSem.wait(timeout: .now() + .milliseconds(readTimeoutMs + 1000))
            lock.lock()
            if !finished {
                finished = true
                timedOut = true
            }
            lock.unlock()
        } else {
            Thread.sleep(forTimeInterval: Double(readTimeoutMs) / 1000.0)
            lock.lock(); timedOut = true; lock.unlock()
        }
        conn.cancel()

        let elapsed = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
        lock.lock()
        let outData = data
        let wasTimedOut = timedOut
        let wasTruncated = truncated
        let sendFailure = failureMessage
        lock.unlock()

        var res: PAObject = [
            "ok": true,
            "connected": true,
            "sent_bytes": sendBytes.count,
            "received_bytes": outData.count,
            "truncated": wasTruncated,
            "timed_out": wasTimedOut,
            "elapsed_ms": elapsed,
            "data_text": String(data: outData, encoding: .utf8) ?? "",
            "data_base64": PAHttpUtil.base64(outData)
        ]
        if !sendFailure.isEmpty && outData.isEmpty {
            res["ok"] = false
            res["error"] = "proxy_tcp_failed: \(sendFailure)"
        }
        return res
    }

    private func failResult(_ message: String, t0: UInt64) -> PAObject {
        let elapsed = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
        return [
            "ok": false,
            "connected": false,
            "elapsed_ms": elapsed,
            "error": "proxy_tcp_failed: \(message)"
        ]
    }

    private func finishOnce(_ doneSem: DispatchSemaphore) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        doneSem.signal()
    }

    private func receiveLoop(conn: NWConnection, deadline: DispatchTime, doneSem: DispatchSemaphore) {
        lock.lock()
        let isDone = finished
        let currentSize = data.count
        lock.unlock()
        if isDone { return }
        if currentSize >= maxRead {
            lock.lock(); truncated = true; lock.unlock()
            finishOnce(doneSem)
            return
        }
        if DispatchTime.now() >= deadline {
            lock.lock(); timedOut = true; lock.unlock()
            finishOnce(doneSem)
            return
        }
        let room = maxRead - currentSize
        conn.receive(minimumIncompleteLength: 1, maximumLength: room) { [weak self] chunk, _, isComplete, err in
            guard let self = self else { return }
            if let chunk = chunk, !chunk.isEmpty {
                self.lock.lock()
                let space = self.maxRead - self.data.count
                if space > 0 {
                    if chunk.count <= space {
                        self.data.append(chunk)
                    } else {
                        self.data.append(chunk.prefix(space))
                        self.truncated = true
                    }
                }
                if chunk.count > space { self.truncated = true }
                self.lock.unlock()
            }
            if err != nil || isComplete {
                self.finishOnce(doneSem)
                return
            }
            if DispatchTime.now() >= deadline {
                self.lock.lock(); self.timedOut = true; self.lock.unlock()
                self.finishOnce(doneSem)
                return
            }
            self.queue.async { self.receiveLoop(conn: conn, deadline: deadline, doneSem: doneSem) }
        }
    }
}
