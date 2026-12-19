import Foundation

enum AgentInfo {
    static let appName = "PixelAgent"
    static let platform = "ios"
    static let bundleID = "app.withpic.pixelagent"
    static let broadcastBundleID = "app.withpic.pixelagent.broadcast"
    static let appGroupID = "group.app.withpic.pixelagent"

    static let fallbackVersion = "1.0.0"
    static let fallbackBuild = "1"

    static var version: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return v
        }
        return fallbackVersion
    }

    static var build: String {
        if let v = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !v.isEmpty {
            return v
        }
        return fallbackBuild
    }

    static let endpoints: [String] = [
        "/health", "/rpc", "/ws", "/console", "/stream", "/frame", "/proxy", "/console/session"
    ]

    /// Endpoints that require Authorization: Bearer (or a console session / ?token= for media).
    static let protectedEndpoints: [String] = [
        "/", "/rpc", "/ws", "/console/session", "/stream", "/frame", "/proxy"
    ]
}

/// Error type used inside RPC op implementations to short-circuit with a message.
struct PAAgentError: Error {
    let message: String
    init(_ message: String) {
        self.message = message
    }
}

/// Runs a closure on the main thread and returns its result (never deadlocks when already on main).
func runOnMain<T>(_ block: () -> T) -> T {
    if Thread.isMainThread { return block() }
    return DispatchQueue.main.sync(execute: block)
}
