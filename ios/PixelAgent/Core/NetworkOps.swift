import Foundation
import Network

/// Phone-side network diagnostics (ported from Android NetworkOps):
///   http_probe  - HTTP/HTTPS request from the device's own network
///   net_check   - TCP connect reachability check
///   dns_lookup  - A / AAAA / ALL resolution via getaddrinfo
enum NetworkOps {

    static let defaultHttpBodyBytes = 8192
    static let maxHttpBodyBytes = 512 * 1024
    static let defaultTcpTimeoutMs = 3000
    static let maxTcpTimeoutMs = 30000
    static let maxUrlLength = 4096
    static let defaultPublicIpUrl = "https://api.ipify.org?format=json"

    // MARK: - Dispatch

    static func handle(_ op: String, _ params: PAObject) throws -> PAObject {
        switch op {
        case "http_probe": return try httpProbe(params)
        case "net_check": return try netCheck(params)
        case "dns_lookup": return try dnsLookup(params)
        default: throw PAAgentError("unknown op: \(op)")
        }
    }

    // MARK: - URL validation

    static func validateProbeUrl(_ raw: String) throws -> URL {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { throw PAAgentError("missing param: url") }
        if url.count > maxUrlLength { throw PAAgentError("url too long (max \(maxUrlLength))") }
        for scalar in url.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7f {
                throw PAAgentError("url contains whitespace or control characters")
            }
        }
        guard let comps = URLComponents(string: url) else {
            throw PAAgentError("invalid url")
        }
        let scheme = (comps.scheme ?? "").lowercased()
        if scheme != "http" && scheme != "https" {
            throw PAAgentError("url must use http or https")
        }
        guard let host = comps.host, !host.isEmpty else {
            throw PAAgentError("url needs a host")
        }
        guard let final = comps.url else {
            throw PAAgentError("invalid url")
        }
        return final
    }

    // MARK: - http_probe

    static func httpProbe(_ params: PAObject) throws -> PAObject {
        let rawUrl = PAJSON.stringValue(params["url"], PAJSON.stringValue(params["probe_url"], ""))
        let url = try validateProbeUrl(rawUrl)
        let method = PAJSON.stringValue(params["method"], "GET").trimmingCharacters(in: .whitespaces).uppercased()
        let allowedMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
        if !allowedMethods.contains(method) { throw PAAgentError("unsupported method: \(method)") }
        let timeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(params["timeout_ms"], PAHttpUtil.defaultHttpTimeoutMs), 100, PAHttpUtil.maxHttpTimeoutMs)
        let maxBody = PAHttpUtil.clampInt(PAJSON.intValue(params["max_body_bytes"], defaultHttpBodyBytes), 0, maxHttpBodyBytes)
        let follow = !PAJSON.has(params, "follow_redirects") || PAJSON.boolValue(params["follow_redirects"], true)
        let reqBody = PAJSON.stringValue(params["body"], "")
        let reqHeaders = PAJSON.object(params["headers"])

        var res: PAObject = [
            "op": "http_probe",
            "url": url.absoluteString,
            "method": method,
            "timeout_ms": timeoutMs,
            "max_body_bytes": maxBody
        ]

        if !reqHeaders.isEmpty {
            if reqHeaders.count > 64 { throw PAAgentError("too many headers (max 64)") }
            for (k, v) in reqHeaders {
                if k.isEmpty { throw PAAgentError("invalid empty header name") }
                let s = PAJSON.stringValue(v)
                if s.contains("\r") || s.contains("\n") { throw PAAgentError("invalid header value for \(k): CR/LF not allowed") }
                if s.count > 4096 { throw PAAgentError("header value too long for \(k) (max 4096)") }
            }
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Double(timeoutMs) / 1000.0
        request.setValue("PixelAgent/\(AgentInfo.version)", forHTTPHeaderField: "User-Agent")
        for (k, v) in reqHeaders {
            request.setValue(PAJSON.stringValue(v), forHTTPHeaderField: k)
        }
        if ["POST", "PUT", "PATCH", "DELETE"].contains(method) {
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

        let waitMs = timeoutMs + 2000
        let finished = delegate.wait(ms: waitMs)
        if !finished {
            task.cancel()
        }
        session.finishTasksAndInvalidate()

        let elapsedMs = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
        res["latency_ms"] = elapsedMs

        if !finished {
            res["ok"] = false
            res["reachable"] = false
            res["error"] = "http_probe_failed: timed out after \(timeoutMs) ms"
            return res
        }
        if let err = delegate.error, !delegate.truncated {
            res["ok"] = false
            res["reachable"] = false
            res["error"] = "http_probe_failed: \(err.localizedDescription)"
            return res
        }
        guard delegate.statusCode > 0 else {
            res["ok"] = false
            res["reachable"] = false
            res["error"] = "http_probe_failed: no HTTP response"
            return res
        }

        let finalUrl = delegate.finalURL?.absoluteString ?? url.absoluteString
        res["ok"] = true
        res["reachable"] = true
        res["status"] = delegate.statusCode
        res["reason"] = PAHttpUtil.reason(delegate.statusCode)
        res["final_url"] = finalUrl
        res["redirected"] = (finalUrl != url.absoluteString)
        res["content_type"] = delegate.contentType
        res["content_length"] = delegate.contentLength
        res["response_headers"] = delegate.headers
        let bodyData = delegate.bodyData
        res["body"] = String(data: bodyData, encoding: .utf8) ?? bodyData.base64EncodedString()
        res["body_bytes"] = delegate.totalRead
        res["body_returned_bytes"] = bodyData.count
        res["body_truncated"] = delegate.truncated

        if PAJSON.boolValue(params["include_public_ip"], false) {
            addPublicIp(&res, params: params, timeoutMs: min(timeoutMs, 8000))
        }
        return res
    }

    private static func addPublicIp(_ res: inout PAObject, params: PAObject, timeoutMs: Int) {
        let pubUrl = PAJSON.stringValue(params["public_ip_url"], defaultPublicIpUrl)
        do {
            let url = try validateProbeUrl(pubUrl)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = Double(timeoutMs) / 1000.0
            request.setValue("PixelAgent/\(AgentInfo.version)", forHTTPHeaderField: "User-Agent")
            let delegate = HttpProbeDelegate(maxBody: 8192, followRedirects: true)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Double(timeoutMs) / 1000.0
            config.timeoutIntervalForResource = Double(timeoutMs) / 1000.0
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
            let task = session.dataTask(with: request)
            delegate.attach(task)
            task.resume()
            let ok = delegate.wait(ms: timeoutMs + 1000)
            if !ok { task.cancel() }
            session.finishTasksAndInvalidate()
            if !ok || delegate.statusCode != 200 {
                res["public_ip_error"] = ok ? "HTTP \(delegate.statusCode)" : "timeout"
                return
            }
            let text = (String(data: delegate.bodyData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var ip = text
            if text.hasPrefix("{"), let obj = PAJSON.parse(text) as? PAObject {
                ip = PAJSON.stringValue(obj["ip"], text)
            }
            res["public_ip"] = ip
        } catch {
            res["public_ip_error"] = (error as? PAAgentError)?.message ?? error.localizedDescription
        }
    }

    // MARK: - net_check

    static func netCheck(_ params: PAObject) throws -> PAObject {
        let host = PAJSON.stringValue(params["host"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty { throw PAAgentError("missing param: host") }
        let port = PAJSON.intValue(params["port"], -1)
        if port < 1 || port > 65535 { throw PAAgentError("port out of range (1..65535)") }
        let timeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(params["timeout_ms"], defaultTcpTimeoutMs), 100, maxTcpTimeoutMs)
        var res: PAObject = [
            "op": "net_check",
            "host": host,
            "port": port,
            "timeout_ms": timeoutMs
        ]
        let t0 = DispatchTime.now().uptimeNanoseconds
        let resolved = resolveAddresses(host: host)
        let elapsedResolve = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
        if let err = resolved.error, resolved.v4.isEmpty && resolved.v6.isEmpty {
            res["ok"] = true
            res["reachable"] = false
            res["latency_ms"] = elapsedResolve
            res["resolved_ip"] = ""
            res["error"] = "dns_failed: \(err)"
            return res
        }
        let resolvedIp = resolved.v4.first ?? resolved.v6.first ?? ""
        res["resolved_ip"] = resolvedIp
        res["resolved_ipv4"] = resolved.v4
        res["resolved_ipv6"] = resolved.v6

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            res["ok"] = false
            res["reachable"] = false
            res["error"] = "connect_failed: invalid port"
            return res
        }

        let tConnect = DispatchTime.now().uptimeNanoseconds
        let params = NWParameters.tcp
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        let queue = DispatchQueue(label: "app.withpic.pixelagent.netcheck")
        let sem = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var finished = false
        var reachable = false
        var failure = ""

        connection.stateUpdateHandler = { state in
            stateLock.lock()
            if finished {
                stateLock.unlock()
                return
            }
            switch state {
            case .ready:
                finished = true
                reachable = true
                stateLock.unlock()
                sem.signal()
            case .failed(let err):
                finished = true
                reachable = false
                failure = err.localizedDescription
                stateLock.unlock()
                sem.signal()
            case .waiting(let err):
                finished = true
                reachable = false
                failure = err.localizedDescription
                stateLock.unlock()
                sem.signal()
            case .cancelled:
                finished = true
                reachable = false
                failure = "cancelled"
                stateLock.unlock()
                sem.signal()
            default:
                stateLock.unlock()
            }
        }
        connection.start(queue: queue)
        let waitResult = sem.wait(timeout: .now() + .milliseconds(timeoutMs))
        let elapsed = max(0, Int64((DispatchTime.now().uptimeNanoseconds - tConnect) / 1_000_000))
        connection.cancel()
        res["latency_ms"] = elapsed
        if waitResult == .timedOut {
            res["ok"] = true
            res["reachable"] = false
            res["error"] = "connect_failed: timed out after \(timeoutMs) ms"
            return res
        }
        stateLock.lock()
        let okReachable = reachable
        let msg = failure
        stateLock.unlock()
        res["ok"] = true
        res["reachable"] = okReachable
        if !okReachable {
            res["error"] = "connect_failed: \(msg.isEmpty ? "connection failed" : msg)"
        }
        return res
    }

    // MARK: - dns_lookup

    static func dnsLookup(_ params: PAObject) throws -> PAObject {
        let host = PAJSON.stringValue(params["host"], PAJSON.stringValue(params["name"], "")).trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty { throw PAAgentError("missing param: host") }
        var type = PAJSON.stringValue(params["type"], PAJSON.stringValue(params["record_type"], "ALL")).trimmingCharacters(in: .whitespaces).uppercased()
        if type.isEmpty { type = "ALL" }
        if type != "A" && type != "AAAA" && type != "ALL" {
            throw PAAgentError("unsupported record type: \(type) (use A, AAAA or ALL)")
        }
        var res: PAObject = [
            "op": "dns_lookup",
            "host": host,
            "record_type": type
        ]
        let t0 = DispatchTime.now().uptimeNanoseconds
        let resolved = resolveAddresses(host: host)
        let elapsed = max(0, Int64((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
        res["latency_ms"] = elapsed
        if let err = resolved.error, resolved.v4.isEmpty && resolved.v6.isEmpty {
            res["ok"] = true
            res["found"] = false
            res["addresses"] = [String]()
            res["ipv4"] = [String]()
            res["ipv6"] = [String]()
            res["count"] = 0
            res["canonical_host"] = ""
            res["error"] = "dns_lookup_failed: \(err)"
            return res
        }
        var addresses: [String] = []
        if type == "A" {
            addresses = resolved.v4
        } else if type == "AAAA" {
            addresses = resolved.v6
        } else {
            addresses = resolved.v4 + resolved.v6
        }
        res["ok"] = true
        res["found"] = !addresses.isEmpty
        res["addresses"] = addresses
        res["ipv4"] = resolved.v4
        res["ipv6"] = resolved.v6
        res["count"] = addresses.count
        res["canonical_host"] = resolved.canonical
        if addresses.isEmpty && resolved.error == nil {
            res["error"] = "dns_lookup_failed: no \(type) records found"
        }
        return res
    }

    // MARK: - getaddrinfo wrapper

    struct ResolvedAddresses {
        let v4: [String]
        let v6: [String]
        let canonical: String
        let error: String?
    }

    static func resolveAddresses(host: String) -> ResolvedAddresses {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_CANONNAME
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        if status != 0 {
            let msg = String(cString: gai_strerror(status))
            return ResolvedAddresses(v4: [], v6: [], canonical: "", error: msg)
        }
        defer { if let r = result { freeaddrinfo(r) } }
        var v4: [String] = []
        var v6: [String] = []
        var canonical = ""
        var ptr = result
        while let p = ptr {
            if canonical.isEmpty, let cn = p.pointee.ai_canonname {
                canonical = String(cString: cn)
            }
            if let sa = p.pointee.ai_addr {
                let family = p.pointee.ai_family
                if family == AF_INET || family == AF_INET6 {
                    var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let len = socklen_t(sa.pointee.sa_len)
                    if getnameinfo(sa, len, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: buf)
                        if family == AF_INET {
                            if !v4.contains(ip) { v4.append(ip) }
                        } else {
                            if !v6.contains(ip) { v6.append(ip) }
                        }
                    }
                }
            }
            ptr = p.pointee.ai_next
        }
        return ResolvedAddresses(v4: v4, v6: v6, canonical: canonical, error: nil)
    }
}

/// URLSession delegate used by http_probe and proxy_forward (bounded body + optional redirect block).
final class HttpProbeDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {

    let maxBody: Int
    let followRedirects: Bool

    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var completed = false
    private var cancelledByUs = false

    private(set) var statusCode = 0
    private(set) var headers: [String: String] = [:]
    private(set) var bodyData = Data()
    private(set) var truncated = false
    private(set) var totalRead = 0
    private(set) var finalURL: URL?
    private(set) var contentType = ""
    private(set) var contentLength: Int64 = -1
    private(set) var error: Error?

    init(maxBody: Int, followRedirects: Bool) {
        self.maxBody = maxBody
        self.followRedirects = followRedirects
        super.init()
    }

    func attach(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    /// Blocks until the task completes or `ms` elapses. Returns false on timeout.
    func wait(ms: Int) -> Bool {
        let r = sem.wait(timeout: .now() + .milliseconds(max(1, ms)))
        return r == .success
    }

    private func finishIfNeeded() {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        sem.signal()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            statusCode = http.statusCode
            finalURL = http.url
            contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            if let cl = http.value(forHTTPHeaderField: "Content-Length"), let v = Int64(cl) { contentLength = v }
            var index = 0
            for (rawKey, rawValue) in http.allHeaderFields {
                let key = "\(rawKey)".lowercased()
                let value = "\(rawValue)"
                let lowerKey = key.trimmingCharacters(in: .whitespaces)
                if lowerKey.isEmpty { continue }
                if headers[lowerKey] == nil {
                    headers[lowerKey] = value
                } else {
                    index += 1
                    headers["\(lowerKey)_\(index)"] = value
                }
            }
            let zeroBody = maxBody <= 0
            if zeroBody && contentLength != 0 {
                truncated = true
            }
            lock.unlock()
            if zeroBody {
                cancelledByUs = true
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        totalRead += data.count
        if maxBody > 0 {
            let room = maxBody - bodyData.count
            if room > 0 {
                if data.count <= room {
                    bodyData.append(data)
                } else {
                    bodyData.append(data.prefix(room))
                }
            }
            if bodyData.count >= maxBody && totalRead > bodyData.count {
                truncated = true
            }
            if data.count > room && room >= 0 && bodyData.count >= maxBody {
                truncated = true
            }
        }
        let shouldCancel = truncated && bodyData.count >= maxBody
        if shouldCancel { cancelledByUs = true }
        lock.unlock()
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error {
            let ns = e as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled && cancelledByUs {
                // Cancellation we requested after reaching maxBody is a normal completion.
            } else {
                self.error = e
            }
        }
        finishIfNeeded()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if followRedirects {
            completionHandler(request)
        } else {
            // Do not follow: return the 3xx response as the final response.
            completionHandler(nil)
        }
    }
}
