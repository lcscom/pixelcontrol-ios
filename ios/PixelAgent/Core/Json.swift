import Foundation
import CoreFoundation

/// JSON object / array aliases used across PixelAgent iOS.
/// Kept as Foundation containers so the RPC layer matches the Android org.json output shape.
typealias PAObject = [String: Any]
typealias PAArray = [Any]

enum PAJSON {

    // MARK: - Encode

    static func data(_ obj: Any, pretty: Bool = false) -> Data? {
        guard JSONSerialization.isValidJSONObject(obj) else { return nil }
        var options: JSONSerialization.WritingOptions = []
        if pretty {
            options.insert(.prettyPrinted)
            options.insert(.sortedKeys)
        }
        return try? JSONSerialization.data(withJSONObject: obj, options: options)
    }

    static func string(_ obj: Any, pretty: Bool = false) -> String? {
        guard let d = data(obj, pretty: pretty) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    // MARK: - Decode

    static func parse(_ data: Data) -> Any? {
        guard !data.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func parse(_ string: String) -> Any? {
        guard let d = string.data(using: .utf8) else { return nil }
        return parse(d)
    }

    static func object(_ any: Any?) -> PAObject {
        if let o = any as? PAObject { return o }
        return [:]
    }

    static func array(_ any: Any?) -> PAArray {
        if let a = any as? PAArray { return a }
        return []
    }

    // MARK: - Loose typed accessors (org.json-like opt* behaviour)

    private static func isBooleanNumber(_ n: NSNumber) -> Bool {
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    static func stringValue(_ any: Any?, _ fallback: String = "") -> String {
        guard let any = any else { return fallback }
        if let s = any as? String { return s }
        if let n = any as? NSNumber {
            if isBooleanNumber(n) { return n.boolValue ? "true" : "false" }
            return n.stringValue
        }
        if let s = any as? Substring { return String(s) }
        return fallback
    }

    static func boolValue(_ any: Any?, _ fallback: Bool = false) -> Bool {
        guard let any = any else { return fallback }
        if let n = any as? NSNumber {
            if isBooleanNumber(n) { return n.boolValue }
            return n.doubleValue != 0
        }
        if let s = any as? String {
            let l = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if l == "true" || l == "1" || l == "yes" || l == "on" { return true }
            if l == "false" || l == "0" || l == "no" || l == "off" { return false }
        }
        return fallback
    }

    static func intValue(_ any: Any?, _ fallback: Int = 0) -> Int {
        guard let any = any else { return fallback }
        if let n = any as? NSNumber {
            if isBooleanNumber(n) { return n.boolValue ? 1 : 0 }
            return n.intValue
        }
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let s = any as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(t) { return v }
            if let v = Double(t) { return Int(v) }
        }
        return fallback
    }

    static func int64Value(_ any: Any?, _ fallback: Int64 = 0) -> Int64 {
        guard let any = any else { return fallback }
        if let n = any as? NSNumber {
            if isBooleanNumber(n) { return n.boolValue ? 1 : 0 }
            return n.int64Value
        }
        if let i = any as? Int64 { return i }
        if let i = any as? Int { return Int64(i) }
        if let d = any as? Double { return Int64(d) }
        if let s = any as? String, let v = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
        return fallback
    }

    static func doubleValue(_ any: Any?, _ fallback: Double = 0) -> Double {
        guard let any = any else { return fallback }
        if let n = any as? NSNumber {
            if isBooleanNumber(n) { return n.boolValue ? 1 : 0 }
            return n.doubleValue
        }
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
        return fallback
    }

    /// JSON-safe number: JSONSerialization rejects NaN / Infinity.
    static func num(_ value: Double) -> Any {
        return value.isFinite ? value : 0
    }

    static func round(_ value: Double, _ digits: Int = 3) -> Double {
        guard value.isFinite else { return 0 }
        let p = pow(10.0, Double(digits))
        return (value * p).rounded() / p
    }

    static func clampDouble(_ value: Double, _ minValue: Double, _ maxValue: Double) -> Double {
        if value.isNaN { return minValue }
        if value < minValue { return minValue }
        if value > maxValue { return maxValue }
        return value
    }

    static func has(_ obj: PAObject, _ key: String) -> Bool {
        return obj[key] != nil && !(obj[key] is NSNull)
    }
}

/// Extra JSON helpers for building responses.
extension Dictionary where Key == String, Value == Any {
    mutating func safeSet(_ key: String, _ value: Any?) {
        guard let value = value else { return }
        if let d = value as? Double, !d.isFinite { return }
        if let f = value as? Float, !f.isFinite { return }
        if value is NSNull { return }
        self[key] = value
    }
}
