import Foundation
import Network
import CryptoKit
import CommonCrypto

/// RFC 6455 framing helpers (no external dependencies).
enum WebSocketFraming {

    static let opContinuation: UInt8 = 0x0
    static let opText: UInt8 = 0x1
    static let opBinary: UInt8 = 0x2
    static let opClose: UInt8 = 0x8
    static let opPing: UInt8 = 0x9
    static let opPong: UInt8 = 0xA

    static let closeNormal: UInt16 = 1000
    static let closeGoingAway: UInt16 = 1001
    static let closeProtocolError: UInt16 = 1002
    static let closePolicyViolation: UInt16 = 1008
    static let closeMessageTooBig: UInt16 = 1009
    static let closeInternalError: UInt16 = 1011

    static let maxMessageSize = 16 * 1024 * 1024

    /// Sec-WebSocket-Accept = BASE64(SHA1(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
    static func acceptKey(_ key: String) -> String {
        let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let combined = key.trimmingCharacters(in: .whitespacesAndNewlines) + guid
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    static func isValidClientKey(_ key: String?) -> Bool {
        guard let key = key else { return false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed) else { return false }
        return data.count == 16
    }

    static func encodeFrame(opcode: UInt8, payload: Data, fin: Bool = true, masked: Bool = false, maskKey: [UInt8]? = nil) -> Data {
        var out = Data()
        let b0: UInt8 = (fin ? 0x80 : 0x00) | (opcode & 0x0F)
        out.append(b0)
        let maskBit: UInt8 = masked ? 0x80 : 0x00
        let length = payload.count
        if length < 126 {
            out.append(maskBit | UInt8(length))
        } else if length <= 0xFFFF {
            out.append(maskBit | 126)
            out.append(UInt8((length >> 8) & 0xFF))
            out.append(UInt8(length & 0xFF))
        } else {
            out.append(maskBit | 127)
            let len64 = UInt64(length)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> UInt64(shift)) & 0xFF))
            }
        }
        if masked {
            let key = maskKey ?? [0x12, 0x34, 0x56, 0x78]
            out.append(contentsOf: key)
            let bytes = [UInt8](payload)
            var maskedBytes = [UInt8](repeating: 0, count: bytes.count)
            for i in 0..<bytes.count {
                maskedBytes[i] = bytes[i] ^ key[i % 4]
            }
            out.append(contentsOf: maskedBytes)
        } else {
            out.append(payload)
        }
        return out
    }

    static func closePayload(code: UInt16, reason: String = "") -> Data {
        var data = Data()
        data.append(UInt8((code >> 8) & 0xFF))
        data.append(UInt8(code & 0xFF))
        if !reason.isEmpty {
            data.append(reason.data(using: .utf8) ?? Data())
        }
        return data
    }

    struct Frame {
        let fin: Bool
        let opcode: UInt8
        let payload: Data
    }

    enum ParseResult {
        case needMore
        case frame(Frame)
        case protocolError(String)
    }

    /// Parses one frame from the front of `buffer` (removes consumed bytes on success).
    static func parseOne(from buffer: inout Data) -> ParseResult {
        if buffer.count < 2 { return .needMore }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]
        let fin = (b0 & 0x80) != 0
        if (b0 & 0x70) != 0 { return .protocolError("reserved bits set") }
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        let len7 = b1 & 0x7F
        var offset = 2
        var payloadLen = 0
        if len7 < 126 {
            payloadLen = Int(len7)
        } else if len7 == 126 {
            if buffer.count < offset + 2 { return .needMore }
            payloadLen = (Int(buffer[buffer.startIndex + offset]) << 8) | Int(buffer[buffer.startIndex + offset + 1])
            offset += 2
        } else {
            if buffer.count < offset + 8 { return .needMore }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(buffer[buffer.startIndex + offset + i])
            }
            offset += 8
            if len64 > UInt64(Int.max) { return .protocolError("payload length overflow") }
            payloadLen = Int(len64)
        }
        if payloadLen < 0 || payloadLen > maxMessageSize { return .protocolError("message too big") }
        if !masked {
            // Client-to-server frames MUST be masked (RFC 6455 5.1).
            return .protocolError("client frame is not masked")
        }
        if buffer.count < offset + 4 + payloadLen { return .needMore }
        let keyStart = buffer.startIndex + offset
        let mask: [UInt8] = [
            buffer[keyStart], buffer[keyStart + 1], buffer[keyStart + 2], buffer[keyStart + 3]
        ]
        offset += 4
        let payloadStart = buffer.startIndex + offset
        var payload = [UInt8](repeating: 0, count: payloadLen)
        for i in 0..<payloadLen {
            payload[i] = buffer[payloadStart + i] ^ mask[i % 4]
        }
        let consumed = offset + payloadLen
        buffer.removeFirst(consumed)
        return .frame(Frame(fin: fin, opcode: opcode, payload: Data(payload)))
    }
}

/// One server-side WebSocket connection over an accepted NWConnection.
/// Handles masking, fragmentation (continuation frames), control frames and close handshake.
final class WebSocketConnection {

    let id = UUID()
    let clientAddress: String

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var leftover: Data
    private let lock = NSLock()

    private var fragmentOpcode: UInt8 = 0
    private var fragmentPayload = Data()
    private var closedFlag = false
    private var finishNotified = false

    var onMessage: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClosed: (() -> Void)?

    init(connection: NWConnection, queue: DispatchQueue, clientAddress: String, leftover: Data) {
        self.connection = connection
        self.queue = queue
        self.clientAddress = clientAddress
        self.leftover = leftover
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closedFlag
    }

    func start() {
        // Called on the connection queue right after the 101 response was written.
        // Feed any bytes that were already buffered with the HTTP upgrade request first.
        if !leftover.isEmpty {
            let data = leftover
            leftover = Data()
            feed(data)
        }
        receiveNext()
    }

    private func receiveNext() {
        if !isOpen { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.feed(data)
            }
            if error != nil || isComplete {
                self.finishClosed(notify: true)
                return
            }
            if self.isOpen {
                self.receiveNext()
            }
        }
    }

    private func feed(_ data: Data) {
        buffer.append(data)
        while true {
            if !isOpen { return }
            let result = WebSocketFraming.parseOne(from: &buffer)
            switch result {
            case .needMore:
                return
            case .protocolError(let message):
                let code: UInt16 = message == "message too big" ? WebSocketFraming.closeMessageTooBig : WebSocketFraming.closeProtocolError
                sendClose(code: code, reason: message, thenClose: true)
                return
            case .frame(let frame):
                if !handle(frame) { return }
            }
        }
    }

    /// Returns false when the connection should stop processing further frames.
    private func handle(_ frame: WebSocketFraming.Frame) -> Bool {
        switch frame.opcode {
        case WebSocketFraming.opPing:
            let pong = WebSocketFraming.encodeFrame(opcode: WebSocketFraming.opPong, payload: frame.payload)
            connection.send(content: pong, completion: .contentProcessed { _ in })
            return true
        case WebSocketFraming.opPong:
            return true
        case WebSocketFraming.opClose:
            var code = WebSocketFraming.closeNormal
            if frame.payload.count >= 2 {
                let p = [UInt8](frame.payload)
                code = (UInt16(p[0]) << 8) | UInt16(p[1])
            }
            sendClose(code: code, reason: "", thenClose: true)
            return false
        case WebSocketFraming.opText, WebSocketFraming.opBinary:
            if fragmentOpcode != 0 {
                sendClose(code: WebSocketFraming.closeProtocolError, reason: "interleaved data frame during fragmentation", thenClose: true)
                return false
            }
            if frame.fin {
                deliver(opcode: frame.opcode, payload: frame.payload)
            } else {
                fragmentOpcode = frame.opcode
                fragmentPayload = frame.payload
            }
            return true
        case WebSocketFraming.opContinuation:
            if fragmentOpcode == 0 {
                sendClose(code: WebSocketFraming.closeProtocolError, reason: "unexpected continuation frame", thenClose: true)
                return false
            }
            if fragmentPayload.count + frame.payload.count > WebSocketFraming.maxMessageSize {
                sendClose(code: WebSocketFraming.closeMessageTooBig, reason: "message too big", thenClose: true)
                return false
            }
            fragmentPayload.append(frame.payload)
            if frame.fin {
                let op = fragmentOpcode
                let payload = fragmentPayload
                fragmentOpcode = 0
                fragmentPayload = Data()
                deliver(opcode: op, payload: payload)
            }
            return true
        default:
            sendClose(code: WebSocketFraming.closeProtocolError, reason: "unknown opcode", thenClose: true)
            return false
        }
    }

    private func deliver(opcode: UInt8, payload: Data) {
        if opcode == WebSocketFraming.opText {
            let text = String(data: payload, encoding: .utf8) ?? ""
            onMessage?(text)
        } else {
            onBinary?(payload)
            if let text = String(data: payload, encoding: .utf8) {
                onMessage?(text)
            }
        }
    }

    // MARK: - Sending

    func sendText(_ text: String) {
        let data = WebSocketFraming.encodeFrame(opcode: WebSocketFraming.opText, payload: text.data(using: .utf8) ?? Data())
        send(data)
    }

    func sendJSON(_ obj: PAObject) {
        guard let text = PAJSON.string(obj) else { return }
        sendText(text)
    }

    private func send(_ data: Data) {
        if !isOpen { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.finishClosed(notify: true)
            }
        })
    }

    func sendClose(code: UInt16, reason: String, thenClose: Bool) {
        let payload = WebSocketFraming.closePayload(code: code, reason: reason)
        let data = WebSocketFraming.encodeFrame(opcode: WebSocketFraming.opClose, payload: payload)
        if isOpen {
            connection.send(content: data, completion: .contentProcessed { [weak self] _ in
                if thenClose { self?.finishClosed(notify: true) }
            })
        }
        if thenClose {
            lock.lock()
            closedFlag = true
            lock.unlock()
        }
    }

    func close() {
        sendClose(code: WebSocketFraming.closeGoingAway, reason: "server shutting down", thenClose: false)
        finishClosed(notify: true)
    }

    private func finishClosed(notify: Bool) {
        lock.lock()
        let already = finishNotified
        finishNotified = true
        closedFlag = true
        lock.unlock()
        if already { return }
        connection.cancel()
        if notify {
            onClosed?()
        }
    }
}

/// Wraps a WebSocketConnection with the PixelAgent auth + RPC semantics
/// (mirrors Android HttpRpcServer.handleWsMessage).
final class WebSocketSession {

    let ws: WebSocketConnection
    private let core: AgentCore
    private let client: String
    private var authenticated: Bool
    private var subscriptions: Set<String> = ["*"]
    private let lock = NSLock()

    init(ws: WebSocketConnection, core: AgentCore, client: String, preAuthenticated: Bool) {
        self.ws = ws
        self.core = core
        self.client = client
        self.authenticated = preAuthenticated
    }

    func start() {
        ws.onMessage = { [weak self] text in
            self?.handleMessage(text)
        }
        ws.start()
    }

    private func sendError(_ message: String, type: String = "error") {
        ws.sendJSON(["type": type, "ok": false, "error": message])
    }

    private func handleMessage(_ text: String) {
        guard let obj = PAJSON.parse(text) as? PAObject else {
            sendError("invalid JSON frame")
            return
        }

        if !authenticated {
            let token = extractAuthToken(obj)
            if let token = token, core.checkToken(token) {
                authenticated = true
                ws.sendJSON([
                    "type": "auth",
                    "ok": true,
                    "token": "master",
                    "scopes": ["read", "control", "admin"]
                ])
                return
            }
            ws.sendJSON([
                "type": "auth",
                "ok": false,
                "error": "unauthorized: send {\"type\":\"auth\",\"token\":\"<bearer token>\"} as the first frame, or connect with Authorization: Bearer or ?token="
            ])
            ws.sendClose(code: WebSocketFraming.closePolicyViolation, reason: "unauthorized", thenClose: true)
            return
        }

        let type = PAJSON.stringValue(obj["type"]).trimmingCharacters(in: .whitespaces).lowercased()
        if type == "ping" {
            ws.sendJSON(["type": "pong", "ts": PAHttpUtil.nowMs()])
            return
        }
        if type == "subscribe" || type == "unsubscribe" {
            let events = PAJSON.array(obj["events"]).map { PAJSON.stringValue($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            lock.lock()
            if type == "unsubscribe" {
                if events.isEmpty {
                    subscriptions.removeAll()
                } else {
                    for ev in events { subscriptions.remove(ev) }
                }
            } else {
                if events.isEmpty {
                    subscriptions.removeAll()
                    subscriptions.insert("*")
                } else {
                    for ev in events { subscriptions.insert(ev) }
                }
            }
            var current = Array(subscriptions).sorted()
            if current.isEmpty { current = ["*"] }
            lock.unlock()
            ws.sendJSON(["type": "subscribed", "ok": true, "events": current])
            return
        }
        if type == "auth" && !PAJSON.has(obj, "op") && !PAJSON.has(obj, "batch") {
            ws.sendJSON(["type": "auth", "ok": true, "already_authenticated": true, "token": "master", "scopes": ["read", "control", "admin"]])
            return
        }
        if !PAJSON.has(obj, "op") && !PAJSON.has(obj, "batch") {
            sendError("invalid message: expected {op,params}, {batch:[...]} or {type:\"subscribe\"|\"ping\"|\"auth\"}")
            return
        }

        var resp = core.processRpc(obj, client: client, source: "ws")
        resp["type"] = "rpc_result"
        if let id = obj["id"] {
            resp["id"] = id
        }
        ws.sendJSON(resp)
    }

    private func extractAuthToken(_ obj: PAObject) -> String? {
        let direct = PAJSON.stringValue(obj["token"], "")
        if !direct.isEmpty { return direct }
        if let data = obj["data"] as? PAObject {
            let t = PAJSON.stringValue(data["token"], "")
            if !t.isEmpty { return t }
        }
        if let auth = obj["auth"] as? String, !auth.isEmpty { return auth }
        return nil
    }

    func pushEvent(_ event: String, data: PAObject) {
        lock.lock()
        let wanted = subscriptions.contains("*") || subscriptions.contains(event)
        lock.unlock()
        guard wanted else { return }
        ws.sendJSON([
            "type": "event",
            "event": event,
            "ts": PAHttpUtil.nowMs(),
            "data": data
        ])
    }
}

/// Keeps track of live /ws sessions so events can be broadcast to subscribers.
final class WebSocketHub {
    static let shared = WebSocketHub()

    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: WebSocketSession] = [:]

    private init() {
    }

    func add(_ session: WebSocketSession) {
        lock.lock()
        sessions[ObjectIdentifier(session)] = session
        lock.unlock()
    }

    func remove(_ session: WebSocketSession) {
        lock.lock()
        sessions.removeValue(forKey: ObjectIdentifier(session))
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    func closeAll() {
        lock.lock()
        let all = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        for s in all { s.ws.close() }
    }

    func broadcastEvent(_ event: String, _ data: PAObject) {
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        for s in all { s.pushEvent(event, data: data) }
    }
}
