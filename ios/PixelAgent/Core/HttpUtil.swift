import Foundation
import CryptoKit
import CommonCrypto

/// Small pure helpers shared by the HTTP server, the console and the RPC ops.
/// Ported from the Android `HttpUtil` so the wire behaviour stays identical.
enum PAHttpUtil {

    static let maxQueryParams = 32
    static let maxQueryValue = 2048
    static let defaultHttpTimeoutMs = 10000
    static let maxHttpTimeoutMs = 60000

    // MARK: - Query string

    static func parseQuery(_ target: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let q = target.firstIndex(of: "?") else { return out }
        let query = String(target[target.index(after: q)...])
        for part in query.split(separator: "&", omittingEmptySubsequences: true) {
            if out.count >= maxQueryParams { break }
            let s = String(part)
            let eq = s.firstIndex(of: "=")
            let rawKey = eq == nil ? s : String(s[s.startIndex..<eq!])
            let rawValue = eq == nil ? "" : String(s[s.index(after: eq!)...])
            let key = urlDecode(rawKey)
            let value = urlDecode(rawValue)
            if key.isEmpty { continue }
            if key.count > 200 || value.count > maxQueryValue { continue }
            out[key] = value
        }
        return out
    }

    static func urlDecode(_ s: String) -> String {
        let plusFixed = s.replacingOccurrences(of: "+", with: " ")
        return plusFixed.removingPercentEncoding ?? plusFixed
    }

    static func urlEncode(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: - Numbers / strings

    static func clampInt(_ value: Int, _ minValue: Int, _ maxValue: Int) -> Int {
        if value < minValue { return minValue }
        if value > maxValue { return maxValue }
        return value
    }

    static func clampDouble(_ value: Double, _ minValue: Double, _ maxValue: Double) -> Double {
        if value.isNaN { return minValue }
        if value < minValue { return minValue }
        if value > maxValue { return maxValue }
        return value
    }

    static func parseIntOr(_ s: String?, _ fallback: Int) -> Int {
        guard let s = s else { return fallback }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return fallback }
        return Int(t) ?? fallback
    }

    static func upper(_ s: String) -> String {
        return s.uppercased()
    }

    // MARK: - Constant-time comparisons / bearer token

    static func secureEquals(_ a: String?, _ b: String?) -> Bool {
        guard let a = a, let b = b else { return false }
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        if ab.count != bb.count { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    /// Extracts the token part of an exact "Bearer <token>" header, or nil.
    static func extractBearer(_ header: String?) -> String? {
        guard let header = header else { return nil }
        let h = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.count <= 7 { return nil }
        let prefix = String(h.prefix(7)).lowercased()
        if prefix != "bearer " { return nil }
        let token = String(h.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    static func matchesBearer(_ header: String?, token: String) -> Bool {
        guard let supplied = extractBearer(header) else { return false }
        return secureEquals(supplied, token)
    }

    // MARK: - HTTP reason phrases

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 426: return "Upgrade Required"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    // MARK: - Time / ISO

    static func nowMs() -> Int64 {
        return Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    static func isoString(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        return isoFormatter.string(from: date)
    }

    static func msFromDate(_ date: Date) -> Int64 {
        return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    static func parseIsoMs(_ s: String?) -> Int64? {
        guard let s = s, !s.isEmpty else { return nil }
        if let d = isoFormatter.date(from: s) { return msFromDate(d) }
        if let d = isoFormatterWithFraction.date(from: s) { return msFromDate(d) }
        return nil
    }

    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static let isoFormatterWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: - Bytes / hashing / ids

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomHex(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha1(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            if let base = raw.baseAddress {
                _ = CC_SHA1(base, CC_LONG(data.count), &digest)
            }
        }
        return Data(digest)
    }

    static func base64(_ data: Data) -> String {
        return data.base64EncodedString()
    }

    // MARK: - MIME

    static let mimeMap: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif",
        "heic": "image/heic", "webp": "image/webp", "bmp": "image/bmp",
        "mp4": "video/mp4", "mov": "video/quicktime", "m4v": "video/x-m4v",
        "m4a": "audio/mp4", "mp3": "audio/mpeg", "wav": "audio/wav", "caf": "audio/x-caf", "aac": "audio/aac",
        "txt": "text/plain", "log": "text/plain", "md": "text/markdown", "json": "application/json",
        "html": "text/html", "htm": "text/html", "css": "text/css", "js": "application/javascript",
        "xml": "application/xml", "plist": "application/xml", "csv": "text/csv",
        "pdf": "application/pdf", "zip": "application/zip", "entitlements": "application/xml"
    ]

    static func mimeType(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if let m = mimeMap[ext] { return m }
        return "application/octet-stream"
    }
}
