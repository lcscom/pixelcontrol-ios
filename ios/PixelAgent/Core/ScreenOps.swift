import Foundation
import UIKit
import ReplayKit

/// Screen / streaming / recording ops.
///   screenshot           - latest ReplayKit broadcast frame, or an in-app window snapshot fallback
///   stream_status        - broadcast / frame freshness / stream client info
///   screen_record_start / screen_record_stop / screen_record_status - see ScreenRecorder
enum ScreenOps {

    static let staleFrameMs: Int64 = 30000

    // MARK: - screenshot

    static func screenshot(_ params: PAObject) -> PAObject {
        let quality = PAHttpUtil.clampInt(PAJSON.intValue(params["quality"], 80), 1, 100)
        let maxWidth = PAHttpUtil.clampInt(PAJSON.intValue(params["max_width"], 0), 0, 4096)
        let requested = PAJSON.stringValue(params["source"], "auto").lowercased()

        let store = SharedFrameStore.shared
        let info = store.latestFrameInfo()
        let broadcast = store.broadcastStatus()

        if requested != "in_app" && requested != "app" {
            if info.exists && (broadcast.active || info.ageMs <= staleFrameMs) {
                if let frame = store.latestFrame(),
                   let encoded = ImageUtil.reencode(frame.data, maxWidth: maxWidth, quality: quality) {
                    var res: PAObject = [
                        "ok": true,
                        "op": "screenshot",
                        "source": "replaykit",
                        "format": "jpeg",
                        "mime": "image/jpeg",
                        "width": encoded.width,
                        "height": encoded.height,
                        "bytes": encoded.data.count,
                        "quality": quality,
                        "max_width": maxWidth,
                        "image_base64": PAHttpUtil.base64(encoded.data),
                        "broadcast_active": broadcast.active,
                        "age_ms": info.ageMs,
                        "frame_seq": info.seq,
                        "timestamp_ms": PAHttpUtil.nowMs()
                    ]
                    res["stream_status_hint"] = ["op": "stream_status"]
                    return res
                }
            }
        }

        // Fallback: snapshot of this app's own window (works without a ReplayKit broadcast).
        if requested != "replaykit" && requested != "broadcast" {
            if let image = inAppSnapshot(), let encoded = ImageUtil.encode(image, maxWidth: maxWidth, quality: quality) {
                return [
                    "ok": true,
                    "op": "screenshot",
                    "source": "in_app",
                    "format": "jpeg",
                    "mime": "image/jpeg",
                    "width": encoded.width,
                    "height": encoded.height,
                    "bytes": encoded.data.count,
                    "quality": quality,
                    "max_width": maxWidth,
                    "image_base64": PAHttpUtil.base64(encoded.data),
                    "broadcast_active": broadcast.active,
                    "age_ms": 0,
                    "note": "No fresh ReplayKit frame was available, so the PixelAgent app window itself was captured. Start the ReplayKit screen broadcast for real screen frames.",
                    "timestamp_ms": PAHttpUtil.nowMs()
                ]
            }
            return [
                "ok": false,
                "op": "screenshot",
                "error": "screen_capture_unavailable: no ReplayKit frame and no app window snapshot available",
                "broadcast_active": broadcast.active,
                "frame_available": info.exists
            ]
        }

        return [
            "ok": false,
            "op": "screenshot",
            "error": "screen_capture_unavailable: ReplayKit broadcast frame is not available (broadcast_active=\(broadcast.active), frame_available=\(info.exists)). Start the screen broadcast from the Broadcast tab.",
            "broadcast_active": broadcast.active,
            "frame_available": info.exists
        ]
    }

    /// Latest frame for /stream and /frame: prefers the ReplayKit broadcast frame, falls back to the app window.
    static func latestStreamFrame(quality: Int, maxWidth: Int) -> (data: Data, source: String, width: Int, height: Int)? {
        let store = SharedFrameStore.shared
        let info = store.latestFrameInfo()
        let broadcast = store.broadcastStatus()
        if info.exists && (broadcast.active || info.ageMs <= staleFrameMs) {
            if let frame = store.latestFrame(),
               let encoded = ImageUtil.reencode(frame.data, maxWidth: maxWidth, quality: quality) {
                return (encoded.data, "replaykit", encoded.width, encoded.height)
            }
        }
        if let image = inAppSnapshot(), let encoded = ImageUtil.encode(image, maxWidth: maxWidth, quality: quality) {
            return (encoded.data, "in_app", encoded.width, encoded.height)
        }
        return nil
    }

    /// Renders a snapshot of this app's own visible window (UIKit drawHierarchy fallback).
    static func inAppSnapshot() -> UIImage? {
        return runOnMain { () -> UIImage? in
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            var candidate: UIWindow?
            for scene in scenes {
                if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                    candidate = key
                    break
                }
                if candidate == nil { candidate = scene.windows.first }
            }
            if candidate == nil {
                for scene in scenes { if let w = scene.windows.first { candidate = w; break } }
            }
            guard let window = candidate else { return nil }
            let bounds = window.bounds
            if bounds.width <= 1 || bounds.height <= 1 { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = UIScreen.main.scale
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
            return renderer.image { ctx in
                if !window.drawHierarchy(in: bounds, afterScreenUpdates: false) {
                    window.layer.render(in: ctx.cgContext)
                }
            }
        }
    }

    // MARK: - stream_status

    static func streamStatus(_ params: PAObject) -> PAObject {
        let store = SharedFrameStore.shared
        let info = store.latestFrameInfo()
        let raw = store.broadcastState()
        let broadcast = store.broadcastStatus()
        let stats = ServerStats.shared.snapshot()
        let source = info.exists ? (broadcast.active ? "replaykit" : (info.ageMs <= staleFrameMs ? "replaykit_stale" : "replaykit_old")) : "none"
        var res: PAObject = [
            "ok": true,
            "op": "stream_status",
            "broadcast_active": broadcast.active,
            "broadcast_flag_active": raw != nil ? PAJSON.boolValue(raw?["active"], false) : false,
            "broadcast_started_at_ms": broadcast.startedAtMs,
            "broadcast_updated_at_ms": broadcast.updatedAtMs,
            "frame_available": info.exists,
            "frame_age_ms": info.ageMs,
            "frame_width": info.width,
            "frame_height": info.height,
            "frame_seq": info.seq,
            "frame_bytes": info.bytes,
            "frame_quality": info.quality,
            "frame_ts_ms": info.tsMs,
            "source": source,
            "stream_path": "/stream",
            "frame_path": "/frame",
            "stream_clients": stats["stream_clients"] ?? 0,
            "ws_clients": stats["ws_clients"] ?? 0,
            "app_group_available": store.isAppGroupAvailable,
            "replaykit_picker_available": true,
            "suggested": ["fps": 3, "quality": 60, "max_width": 720],
            "screen_recording": ScreenRecorder.shared.isRecording,
            "screen_record": ScreenRecorder.shared.status(),
            "hint": broadcast.active ? "ReplayKit broadcast is writing frames into the App Group container." : "Start the ReplayKit screen broadcast from the PixelAgent Broadcast tab (RPSystemBroadcastPickerView) to publish real screen frames to /stream and /frame."
        ]
        if let r = raw, let ended = r["ended_at_ms"] {
            res["broadcast_ended_at_ms"] = ended
        }
        return res
    }

    // MARK: - screen recording

    static func screenRecordStart(_ params: PAObject) -> PAObject {
        return ScreenRecorder.shared.start(params)
    }

    static func screenRecordStop(_ params: PAObject) -> PAObject {
        return ScreenRecorder.shared.stop(params)
    }

    static func screenRecordStatus(_ params: PAObject) -> PAObject {
        return ScreenRecorder.shared.status()
    }
}
