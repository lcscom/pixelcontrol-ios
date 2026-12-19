import Foundation

/// Tiny thread-safe counters for live connections (reported by /health and stream_status).
final class ServerStats {
    static let shared = ServerStats()

    private let lock = NSLock()
    private var streamClients = 0
    private var wsClients = 0
    private var framesSent: Int64 = 0
    private var requestsServed: Int64 = 0
    private var startedAtMs: Int64 = PAHttpUtil.nowMs()

    private init() {
    }

    func streamOpened() {
        lock.lock(); streamClients += 1; lock.unlock()
    }

    func streamClosed() {
        lock.lock(); streamClients = max(0, streamClients - 1); lock.unlock()
    }

    func wsOpened() {
        lock.lock(); wsClients += 1; lock.unlock()
    }

    func wsClosed() {
        lock.lock(); wsClients = max(0, wsClients - 1); lock.unlock()
    }

    func frameSent() {
        lock.lock(); framesSent += 1; lock.unlock()
    }

    func requestServed() {
        lock.lock(); requestsServed += 1; lock.unlock()
    }

    func resetServerUptime() {
        lock.lock(); startedAtMs = PAHttpUtil.nowMs(); lock.unlock()
    }

    func snapshot() -> PAObject {
        lock.lock()
        defer { lock.unlock() }
        return [
            "stream_clients": streamClients,
            "ws_clients": wsClients,
            "frames_sent": framesSent,
            "requests_served": requestsServed,
            "server_started_at_ms": startedAtMs
        ]
    }
}
