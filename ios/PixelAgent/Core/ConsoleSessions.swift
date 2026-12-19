import Foundation

/// Short-lived console session tokens (10 minutes) issued by POST /console/session so the
/// browser console can put a session token in `<img src="/stream?session=...">` URLs.
final class ConsoleSessions {

    static let shared = ConsoleSessions()
    static let ttlSeconds: Int64 = 600

    private let lock = NSLock()
    private var sessions: [String: Int64] = [:]

    private init() {
    }

    func create() -> (session: String, ttlS: Int64) {
        let token = PAHttpUtil.randomHex(32)
        let expires = PAHttpUtil.nowMs() + ConsoleSessions.ttlSeconds * 1000
        lock.lock()
        cleanupLocked()
        sessions[token] = expires
        lock.unlock()
        return (token, ConsoleSessions.ttlSeconds)
    }

    func isValid(_ session: String?) -> Bool {
        guard let session = session, !session.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        cleanupLocked()
        guard let exp = sessions[session] else { return false }
        return exp > PAHttpUtil.nowMs()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        cleanupLocked()
        return sessions.count
    }

    private func cleanupLocked() {
        let now = PAHttpUtil.nowMs()
        sessions = sessions.filter { $0.value > now }
    }
}
