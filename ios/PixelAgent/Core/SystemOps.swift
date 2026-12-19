import Foundation
import UIKit

/// Deep link / clipboard ops:
///   deeplink       - UIApplication.shared.open(url)
///   clipboard_get  - UIPasteboard.general.string
///   clipboard_set  - UIPasteboard.general.string = text
enum SystemOps {

    static func handle(_ op: String, _ params: PAObject) -> PAObject {
        switch op {
        case "deeplink": return deeplink(params)
        case "clipboard_get": return clipboardGet(params)
        case "clipboard_set": return clipboardSet(params)
        default: return ["ok": false, "op": op, "error": "unknown_op: \(op)"]
        }
    }

    // MARK: - deeplink

    static func deeplink(_ params: PAObject) -> PAObject {
        let raw = PAJSON.stringValue(params["url"], PAJSON.stringValue(params["uri"], "")).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            return ["ok": false, "op": "deeplink", "error": "missing param: url"]
        }
        guard let url = URL(string: raw), let scheme = url.scheme, !scheme.isEmpty else {
            return ["ok": false, "op": "deeplink", "error": "invalid_url: \(raw)"]
        }
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var opened = false
        runOnMain {
            UIApplication.shared.open(url, options: [:]) { success in
                lock.lock()
                opened = success
                lock.unlock()
                sem.signal()
            }
        }
        let waitResult = sem.wait(timeout: .now() + .seconds(10))
        if waitResult == .timedOut {
            return [
                "ok": false,
                "op": "deeplink",
                "url": raw,
                "scheme": scheme,
                "opened": false,
                "handled": false,
                "error": "deeplink_timeout: UIApplication.open did not complete within 10s"
            ]
        }
        lock.lock()
        let success = opened
        lock.unlock()
        var res: PAObject = [
            "ok": success,
            "op": "deeplink",
            "url": raw,
            "scheme": scheme,
            "opened": success,
            "handled": success,
            "timestamp_ms": PAHttpUtil.nowMs()
        ]
        if !success {
            res["error"] = "deeplink_failed: no installed app accepted \(scheme):// URL (on iOS only schemes allowed by the system can be opened)"
        }
        return res
    }

    // MARK: - clipboard

    static func clipboardGet(_ params: PAObject) -> PAObject {
        let text = runOnMain { UIPasteboard.general.string ?? "" }
        return [
            "ok": true,
            "op": "clipboard_get",
            "has_text": !text.isEmpty,
            "text": text,
            "length": text.count,
            "timestamp_ms": PAHttpUtil.nowMs()
        ]
    }

    static func clipboardSet(_ params: PAObject) -> PAObject {
        let hasText = PAJSON.has(params, "text")
        let hasValue = PAJSON.has(params, "value")
        if !hasText && !hasValue {
            return ["ok": false, "op": "clipboard_set", "error": "missing param: text"]
        }
        let text = PAJSON.stringValue(params["text"], PAJSON.stringValue(params["value"], ""))
        let label = PAJSON.stringValue(params["label"], "")
        runOnMain {
            if label.isEmpty {
                UIPasteboard.general.string = text
            } else {
                let item: [String: Any] = [label: text]
                UIPasteboard.general.items = [item]
            }
        }
        // Read back to confirm.
        let readBack = runOnMain { UIPasteboard.general.string ?? "" }
        return [
            "ok": true,
            "op": "clipboard_set",
            "set": true,
            "has_text": !text.isEmpty,
            "length": text.count,
            "text_length": text.count,
            "label": label,
            "verified": readBack == text
        ]
    }
}
