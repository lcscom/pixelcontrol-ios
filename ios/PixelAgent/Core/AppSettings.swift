import Foundation

/// Persistent settings for PixelAgent iOS (UserDefaults backed, thread safe).
/// Mirrors the Android `Prefs` subset that the iOS port actually supports.
final class AppSettings {

    static let shared = AppSettings()

    static let appGroupID = "group.app.withpic.pixelagent"
    static let defaultPort = 8765
    static let configFormat = "pixelagent-config"
    static let configBundleVersion = 1
    static let redactedPlaceholder = "__REDACTED__"

    private let defaults = UserDefaults.standard
    private let lock = NSRecursiveLock()

    private enum Key {
        static let token = "pa_token"
        static let port = "pa_port"
        static let bindLAN = "pa_bind_lan"
        static let keepScreenOn = "pa_keep_screen_on"
        static let relayEnabled = "pa_relay_enabled"
        static let relayURL = "pa_relay_url"
        static let relayToken = "pa_relay_token"
        static let relayName = "pa_relay_device_name"
        static let autoStartServer = "pa_auto_start_server"
        static let lastRelayState = "pa_last_relay_state"
    }

    private init() {
    }

    // MARK: - Master bearer token

    var token: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            if let existing = defaults.string(forKey: Key.token), existing.count >= 16 {
                return existing
            }
            let generated = PAHttpUtil.randomHex(32)
            defaults.set(generated, forKey: Key.token)
            defaults.synchronize()
            return generated
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.token)
            defaults.synchronize()
            lock.unlock()
        }
    }

    func regenerateToken() -> String {
        let fresh = PAHttpUtil.randomHex(32)
        token = fresh
        return fresh
    }

    // MARK: - Server

    var port: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            let v = defaults.object(forKey: Key.port) == nil ? AppSettings.defaultPort : defaults.integer(forKey: Key.port)
            if v < 1 || v > 65535 { return AppSettings.defaultPort }
            return v
        }
        set {
            lock.lock()
            let clamped = PAHttpUtil.clampInt(newValue, 1, 65535)
            defaults.set(clamped, forKey: Key.port)
            defaults.synchronize()
            lock.unlock()
        }
    }

    var bindLAN: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.bool(forKey: Key.bindLAN)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.bindLAN)
            defaults.synchronize()
            lock.unlock()
        }
    }

    var autoStartServer: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: Key.autoStartServer) == nil { return true }
            return defaults.bool(forKey: Key.autoStartServer)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.autoStartServer)
            defaults.synchronize()
            lock.unlock()
        }
    }

    // MARK: - Screen

    var keepScreenOn: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.bool(forKey: Key.keepScreenOn)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.keepScreenOn)
            defaults.synchronize()
            lock.unlock()
        }
    }

    // MARK: - Reverse WebSocket relay

    var relayEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.bool(forKey: Key.relayEnabled)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.relayEnabled)
            defaults.synchronize()
            lock.unlock()
        }
    }

    var relayURL: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.string(forKey: Key.relayURL) ?? ""
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.relayURL)
            defaults.synchronize()
            lock.unlock()
        }
    }

    var relayToken: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.string(forKey: Key.relayToken) ?? ""
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.relayToken)
            defaults.synchronize()
            lock.unlock()
        }
    }

    var relayDeviceName: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            let s = defaults.string(forKey: Key.relayName) ?? ""
            return s.isEmpty ? "iphone" : s
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Key.relayName)
            defaults.synchronize()
            lock.unlock()
        }
    }

    func snapshot() -> PAObject {
        lock.lock()
        defer { lock.unlock() }
        return [
            "port": port,
            "bind_lan": bindLAN,
            "keep_screen_on": keepScreenOn,
            "auto_start_server": autoStartServer,
            "relay_enabled": relayEnabled,
            "relay_url": relayURL,
            "relay_device_name": relayDeviceName,
            "relay_token_set": !relayToken.isEmpty
        ]
    }

    // MARK: - Config export / import (config_export / config_import)

    func exportConfig(redactSecrets: Bool) -> PAObject {
        lock.lock()
        defer { lock.unlock() }
        let actualToken = token
        let actualRelayToken = relayToken
        var bundle: PAObject = [
            "format": AppSettings.configFormat,
            "bundle_version": AppSettings.configBundleVersion,
            "platform": "ios",
            "app_version": AgentInfo.version,
            "exported_at": PAHttpUtil.isoString(ms: PAHttpUtil.nowMs()),
            "redact_secrets": redactSecrets,
            "sections": ["preferences", "relay", "token"],
            "preferences": [
                "port": port,
                "bind_lan": bindLAN,
                "keep_screen_on": keepScreenOn,
                "auto_start_server": autoStartServer
            ],
            "relay": [
                "enabled": relayEnabled,
                "url": relayURL,
                "device_name": relayDeviceName,
                "token": redactSecrets && !actualRelayToken.isEmpty ? AppSettings.redactedPlaceholder : actualRelayToken,
                "token_redacted": redactSecrets && !actualRelayToken.isEmpty
            ],
            "token": redactSecrets ? AppSettings.redactedPlaceholder : actualToken,
            "token_redacted": redactSecrets,
            "counts": [
                "sections": 3,
                "preferences": 4
            ]
        ]
        bundle["normalized"] = true
        return bundle
    }

    /// Applies a pixelagent-config bundle. Returns a summary object describing what changed.
    func importConfig(_ bundle: PAObject, sectionFilter: [String]?) -> PAObject {
        let format = PAJSON.stringValue(bundle["format"])
        if format != AppSettings.configFormat {
            return [
                "ok": false,
                "error": "invalid_config_bundle: format must be \(AppSettings.configFormat)"
            ]
        }
        let filter = sectionFilter.map { Set($0.map { $0.trimmingCharacters(in: .whitespaces) }) }
        func wanted(_ section: String) -> Bool {
            guard let filter = filter, !filter.isEmpty else { return true }
            return filter.contains(section) || filter.contains("all")
        }

        lock.lock()
        defer { lock.unlock() }

        var appliedSections: [String] = []
        var notes: [String] = []
        let oldPort = port
        let oldBind = bindLAN

        if wanted("preferences") {
            if let prefs = bundle["preferences"] as? PAObject {
                if let p = prefs["port"] as? NSNumber { port = PAHttpUtil.clampInt(p.intValue, 1, 65535); notes.append("preferences.port") }
                if let b = prefs["bind_lan"] as? NSNumber {
                    let n = b.doubleValue != 0
                    bindLAN = n
                    notes.append("preferences.bind_lan")
                }
                if let k = prefs["keep_screen_on"] as? NSNumber {
                    keepScreenOn = k.doubleValue != 0
                    notes.append("preferences.keep_screen_on")
                }
                if let a = prefs["auto_start_server"] as? NSNumber {
                    autoStartServer = a.doubleValue != 0
                    notes.append("preferences.auto_start_server")
                }
                appliedSections.append("preferences")
            }
        }

        var relayTokenRestored = false
        if wanted("relay"), let relay = bundle["relay"] as? PAObject {
            if let e = relay["enabled"] as? NSNumber { relayEnabled = e.doubleValue != 0; notes.append("relay.enabled") }
            if let u = relay["url"] as? String { relayURL = u; notes.append("relay.url") }
            if let n = relay["device_name"] as? String, !n.isEmpty { relayDeviceName = n; notes.append("relay.device_name") }
            if let t = relay["token"] as? String, !t.isEmpty, t != AppSettings.redactedPlaceholder {
                relayToken = t
                relayTokenRestored = true
                notes.append("relay.token")
            } else if let t = relay["token"] as? String, t == AppSettings.redactedPlaceholder {
                notes.append("relay.token_redacted_kept")
            }
            appliedSections.append("relay")
        }

        var tokenRestored = false
        if wanted("token") {
            if let t = bundle["token"] as? String, !t.isEmpty, t != AppSettings.redactedPlaceholder {
                if t.count >= 16 {
                    token = t
                    tokenRestored = true
                    notes.append("token")
                } else {
                    notes.append("token_skipped_too_short")
                }
            } else if let t = bundle["token"] as? String, t == AppSettings.redactedPlaceholder {
                notes.append("token_redacted_kept")
            }
            appliedSections.append("token")
        }

        defaults.synchronize()

        return [
            "ok": true,
            "applied": true,
            "sections": appliedSections,
            "notes": notes,
            "token_restored": tokenRestored,
            "relay_token_restored": relayTokenRestored,
            "preferences": [
                "port": port,
                "bind_lan": bindLAN,
                "keep_screen_on": keepScreenOn,
                "auto_start_server": autoStartServer
            ],
            "requires_server_restart": (oldPort != port) || (oldBind != bindLAN),
            "previous": [
                "port": oldPort,
                "bind_lan": oldBind
            ]
        ]
    }
}
