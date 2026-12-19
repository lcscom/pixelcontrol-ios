import Foundation
import UIKit

/// State / utility ops: ping, device_info, battery_status, keep_screen_on, screen_brightness.
enum DeviceOps {

    private static let seqLock = NSLock()
    private static var pingSeq: Int64 = 0
    private static var cachedMachine: String?
    private static var cachedMarketingName: String?

    // MARK: - ping

    static func ping(_ params: PAObject) -> PAObject {
        seqLock.lock()
        pingSeq += 1
        let seq = pingSeq
        seqLock.unlock()
        var res: PAObject = [
            "ok": true,
            "op": "ping",
            "pong": true,
            "ts": PAHttpUtil.nowMs(),
            "seq": seq,
            "uptime_s": Int64(ProcessInfo.processInfo.systemUptime),
            "version": AgentInfo.version
        ]
        if let echo = params["echo"] {
            res["echo"] = echo
        }
        return res
    }

    // MARK: - device_info

    static func deviceInfo(_ params: PAObject) -> PAObject {
        let machine = machineIdentifier()
        let model = marketingName(for: machine)
        let device = runOnMain { () -> (name: String, systemName: String, systemVersion: String, model: String) in
            let d = UIDevice.current
            return (d.name, d.systemName, d.systemVersion, d.model)
        }
        let screen = runOnMain { () -> (w: Int, h: Int, scale: Double, boundsW: Double, boundsH: Double) in
            let b = UIScreen.main.bounds
            let s = Double(UIScreen.main.scale)
            return (Int((Double(b.width) * s).rounded()), Int((Double(b.height) * s).rounded()), s, Double(b.width), Double(b.height))
        }
        let proc = ProcessInfo.processInfo
        let battery = batteryInfo()
        let settings = AppSettings.shared
        let frameInfo = SharedFrameStore.shared.latestFrameInfo()
        let broadcast = SharedFrameStore.shared.broadcastStatus()
        let locale = Locale.current
        var res: PAObject = [
            "ok": true,
            "op": "device_info",
            "app": AgentInfo.appName,
            "version": AgentInfo.version,
            "build": AgentInfo.build,
            "bundle_id": AgentInfo.bundleID,
            "platform": "ios",
            "manufacturer": "Apple",
            "model": model,
            "machine": machine,
            "device_name": device.name,
            "system_name": device.systemName,
            "system_version": device.systemVersion,
            "release": device.systemVersion,
            "sdk": systemMajorVersion(),
            "screen_width": screen.w,
            "screen_height": screen.h,
            "screen_scale": screen.scale,
            "screen_logical_width": PAJSON.round(screen.boundsW, 1),
            "screen_logical_height": PAJSON.round(screen.boundsH, 1),
            "battery_level": battery["level"] ?? 0,
            "battery_percent": battery["percent"] ?? -1,
            "battery_state": battery["state"] ?? "unknown",
            "charging": battery["charging"] ?? false,
            "low_power_mode": proc.isLowPowerModeEnabled,
            "uptime_s": Int64(proc.systemUptime),
            "processor_count": proc.processorCount,
            "physical_memory_mb": Int(proc.physicalMemory / (1024 * 1024)),
            "locale": locale.identifier,
            "language": locale.languageCode ?? "",
            "region": locale.regionCode ?? "",
            "timezone": TimeZone.current.identifier,
            "timestamp_ms": PAHttpUtil.nowMs(),
            "broadcast_active": broadcast.active,
            "broadcast_started_at_ms": broadcast.startedAtMs,
            "frame_available": frameInfo.exists,
            "frame_age_ms": frameInfo.ageMs,
            "app_group_available": SharedFrameStore.shared.isAppGroupAvailable,
            "keep_screen_on": settings.keepScreenOn,
            "bind_lan": settings.bindLAN,
            "port": settings.port,
            "lan_addresses": lanIPv4Addresses(),
            "address": "\(settings.bindLAN ? "0.0.0.0" : "127.0.0.1"):\(settings.port)",
            "ops_count": AgentOps.supported.count,
            "ops": AgentOps.supported
        ]
        res["storage"] = storageInfo()
        return res
    }

    // MARK: - battery_status

    static func batteryStatus(_ params: PAObject) -> PAObject {
        var res = batteryInfo()
        res["ok"] = true
        res["op"] = "battery_status"
        res["low_power_mode"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        res["timestamp_ms"] = PAHttpUtil.nowMs()
        return res
    }

    static func batteryInfo() -> PAObject {
        let info = runOnMain { () -> PAObject in
            let d = UIDevice.current
            if !d.isBatteryMonitoringEnabled { d.isBatteryMonitoringEnabled = true }
            let level = d.batteryLevel
            var stateName = "unknown"
            switch d.batteryState {
            case .unplugged: stateName = "unplugged"
            case .charging: stateName = "charging"
            case .full: stateName = "full"
            default: stateName = "unknown"
            }
            let percent = level < 0 ? -1 : Int((level * 100.0).rounded())
            return [
                "level": level < 0 ? -1.0 : PAJSON.round(Double(level), 3),
                "percent": percent,
                "state": stateName,
                "battery_state": stateName,
                "charging": d.batteryState == .charging || d.batteryState == .full
            ]
        }
        return info
    }

    // MARK: - keep_screen_on

    static func keepScreenOn(_ params: PAObject) -> PAObject {
        let enabled: Bool
        if PAJSON.has(params, "enabled") {
            enabled = PAJSON.boolValue(params["enabled"], true)
        } else if PAJSON.has(params, "on") {
            enabled = PAJSON.boolValue(params["on"], true)
        } else {
            enabled = true
        }
        runOnMain {
            UIApplication.shared.isIdleTimerDisabled = enabled
        }
        AppSettings.shared.keepScreenOn = enabled
        AgentCore.shared.notifySettingsChanged()
        return [
            "ok": true,
            "op": "keep_screen_on",
            "enabled": enabled,
            "keep_screen_on": enabled,
            "idle_timer_disabled": enabled
        ]
    }

    // MARK: - screen_brightness

    static func screenBrightness(_ params: PAObject) -> PAObject {
        return runOnMain { () -> PAObject in
            let screen = UIScreen.main
            let current = Double(screen.brightness)
            var level = current
            var changed = false
            if PAJSON.has(params, "level") {
                level = PAJSON.clampDouble(PAJSON.doubleValue(params["level"], current), 0.0, 1.0)
                changed = true
            } else if PAJSON.has(params, "brightness") {
                level = PAJSON.clampDouble(PAJSON.doubleValue(params["brightness"], current), 0.0, 1.0)
                changed = true
            } else if PAJSON.has(params, "percent") {
                let p = PAJSON.doubleValue(params["percent"], current * 100.0)
                level = PAJSON.clampDouble(p / 100.0, 0.0, 1.0)
                changed = true
            } else if PAJSON.has(params, "delta") {
                let d = PAJSON.doubleValue(params["delta"], 0.0)
                level = PAJSON.clampDouble(current + d, 0.0, 1.0)
                changed = true
            }
            if changed {
                screen.brightness = CGFloat(level)
                level = Double(screen.brightness)
            }
            return [
                "ok": true,
                "op": "screen_brightness",
                "brightness": PAJSON.round(level, 3),
                "level": PAJSON.round(level, 3),
                "percent": Int((level * 100.0).rounded()),
                "changed": changed,
                "min": 0.0,
                "max": 1.0,
                "note": "UIScreen.main.brightness (0.0~1.0, applies while the app is in the foreground)"
            ]
        }
    }

    // MARK: - Device identification

    static func machineIdentifier() -> String {
        if let cached = cachedMachine { return cached }
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        var id = ""
        for child in mirror.children {
            if let v = child.value as? Int8, v != 0 {
                id.append(Character(UnicodeScalar(UInt8(bitPattern: v))))
            }
        }
        let result = id.isEmpty ? "iPhone" : id
        cachedMachine = result
        return result
    }

    static func systemMajorVersion() -> Int {
        let s = runOnMain { UIDevice.current.systemVersion }
        let major = s.split(separator: ".").first.map(String.init) ?? "15"
        return Int(major) ?? 15
    }

    static func marketingName(for machine: String) -> String {
        if let cached = cachedMarketingName { return cached }
        if let name = modelMap[machine] {
            cachedMarketingName = name
            return name
        }
        if machine == "x86_64" || machine == "arm64" { return "iOS Simulator" }
        return machine
    }

    static let modelMap: [String: String] = [
        // iPhone 6s (the primary target of this build) and neighbours
        "iPhone8,1": "iPhone 6s",
        "iPhone8,2": "iPhone 6s Plus",
        "iPhone8,4": "iPhone SE (1st generation)",
        "iPhone7,1": "iPhone 6 Plus",
        "iPhone7,2": "iPhone 6",
        "iPhone9,1": "iPhone 7",
        "iPhone9,3": "iPhone 7",
        "iPhone9,2": "iPhone 7 Plus",
        "iPhone9,4": "iPhone 7 Plus",
        "iPhone10,1": "iPhone 8",
        "iPhone10,4": "iPhone 8",
        "iPhone10,2": "iPhone 8 Plus",
        "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X",
        "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max",
        "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        // iPad (best effort)
        "iPad2,5": "iPad mini", "iPad2,6": "iPad mini", "iPad2,7": "iPad mini",
        "iPad4,7": "iPad mini 3", "iPad4,8": "iPad mini 3", "iPad4,9": "iPad mini 3",
        "iPad5,1": "iPad mini 4", "iPad5,2": "iPad mini 4",
        "iPad11,1": "iPad mini (5th generation)", "iPad11,2": "iPad mini (5th generation)",
        "iPad11,3": "iPad Air (3rd generation)", "iPad11,4": "iPad Air (3rd generation)"
    ]

    // MARK: - Network info

    static func lanIPv4Addresses() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard let sa = p.pointee.ifa_addr else { continue }
            if sa.pointee.sa_family != UInt8(AF_INET) { continue }
            if (flags & IFF_LOOPBACK) != 0 || (flags & IFF_UP) == 0 { continue }
            let name = String(cString: p.pointee.ifa_name)
            if !name.hasPrefix("en") && !name.hasPrefix("pdp_ip") { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(sa.pointee.sa_len)
            if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !ip.isEmpty && !ip.hasPrefix("127.") && !results.contains(ip) {
                    results.append(ip)
                }
            }
        }
        return results
    }

    static func storageInfo() -> PAObject {
        var res: PAObject = [:]
        do {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
            if let total = attrs[.systemSize] as? NSNumber, let free = attrs[.systemFreeSize] as? NSNumber {
                res["total_bytes"] = total.int64Value
                res["free_bytes"] = free.int64Value
                res["used_bytes"] = total.int64Value - free.int64Value
            }
        } catch {
            // ignore
        }
        return res
    }
}
