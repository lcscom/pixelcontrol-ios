import Foundation
import UIKit

struct PAFrameInfo {
    var exists: Bool = false
    var ageMs: Int64 = -1
    var tsMs: Int64 = 0
    var width: Int = 0
    var height: Int = 0
    var seq: Int = 0
    var bytes: Int = 0
    var quality: Int = 0
}

/// Reads the App Group files written by the ReplayKit Broadcast Upload Extension:
///   PixelAgentFrames/frame.jpg      latest JPEG screen frame
///   PixelAgentFrames/frame.json     {ts_ms, width, height, seq, quality}
///   PixelAgentFrames/broadcast.json {active, started_at_ms, updated_at_ms, seq, ended_at_ms?}
/// The extension writes the same layout with the constants duplicated in SampleHandler.swift.
final class SharedFrameStore {

    static let shared = SharedFrameStore()

    static let appGroupID = "group.app.withpic.pixelagent"
    static let folderName = "PixelAgentFrames"
    static let frameFile = "frame.jpg"
    static let metaFile = "frame.json"
    static let broadcastFile = "broadcast.json"

    private let fm = FileManager.default

    var containerURL: URL? {
        return fm.containerURL(forSecurityApplicationGroupIdentifier: SharedFrameStore.appGroupID)
    }

    var directoryURL: URL? {
        return containerURL?.appendingPathComponent(SharedFrameStore.folderName, isDirectory: true)
    }

    var isAppGroupAvailable: Bool {
        return containerURL != nil
    }

    private var frameURL: URL? { directoryURL?.appendingPathComponent(SharedFrameStore.frameFile) }
    private var metaURL: URL? { directoryURL?.appendingPathComponent(SharedFrameStore.metaFile) }
    private var broadcastURL: URL? { directoryURL?.appendingPathComponent(SharedFrameStore.broadcastFile) }

    // MARK: - Reading

    /// Raw latest JPEG frame + its metadata (nil when the extension has not written a frame).
    func latestFrame() -> (data: Data, meta: PAObject)? {
        guard let fURL = frameURL, let mURL = metaURL else { return nil }
        guard let data = try? Data(contentsOf: fURL), !data.isEmpty else { return nil }
        var meta: PAObject = [:]
        if let metaData = try? Data(contentsOf: mURL), let parsed = PAJSON.parse(metaData) as? PAObject {
            meta = parsed
        }
        return (data, meta)
    }

    func latestFrameInfo() -> PAFrameInfo {
        var info = PAFrameInfo()
        guard let fURL = frameURL, let mURL = metaURL else { return info }
        guard fm.fileExists(atPath: fURL.path), let mData = try? Data(contentsOf: mURL),
              let meta = PAJSON.parse(mData) as? PAObject else { return info }
        let ts = PAJSON.int64Value(meta["ts_ms"])
        let attrs = try? fm.attributesOfItem(atPath: fURL.path)
        let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        info.exists = true
        info.tsMs = ts
        info.ageMs = ts > 0 ? max(0, PAHttpUtil.nowMs() - ts) : -1
        info.width = PAJSON.intValue(meta["width"])
        info.height = PAJSON.intValue(meta["height"])
        info.seq = PAJSON.intValue(meta["seq"])
        info.bytes = bytes
        info.quality = PAJSON.intValue(meta["quality"])
        return info
    }

    func broadcastState() -> PAObject? {
        guard let bURL = broadcastURL, let data = try? Data(contentsOf: bURL) else { return nil }
        return PAJSON.parse(data) as? PAObject
    }

    /// True when the extension reported "active" and has been updated recently.
    /// The extension refreshes updated_at_ms every time it writes a frame (throttled to ~4 fps).
    func broadcastStatus() -> (active: Bool, state: PAObject?, startedAtMs: Int64, updatedAtMs: Int64, seq: Int) {
        guard let state = broadcastState() else {
            return (false, nil, 0, 0, 0)
        }
        let now = PAHttpUtil.nowMs()
        let started = PAJSON.int64Value(state["started_at_ms"])
        let updated = PAJSON.int64Value(state["updated_at_ms"])
        let seq = PAJSON.intValue(state["seq"])
        let flag = PAJSON.boolValue(state["active"], false)
        let fresh = (updated > 0 && now - updated < 15000) || (started > 0 && now - started < 5000)
        return (flag && fresh, state, started, updated, seq)
    }

    func isBroadcastActive() -> Bool {
        return broadcastStatus().active
    }

    // MARK: - Maintenance

    func resetBroadcastState() {
        guard let bURL = broadcastURL else { return }
        let state: PAObject = [
            "active": false,
            "started_at_ms": 0,
            "updated_at_ms": PAHttpUtil.nowMs(),
            "seq": 0
        ]
        writeAtomically(state, to: bURL)
    }

    func clearFrames() {
        guard let dir = directoryURL else { return }
        try? fm.removeItem(at: dir)
    }

    private func writeAtomically(_ obj: PAObject, to url: URL) {
        guard let data = PAJSON.data(obj) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
