import ReplayKit
import UIKit
import CoreImage
import CoreMedia
import CoreVideo

/// ReplayKit Broadcast Upload Extension.
/// Converts the incoming screen video sample buffers into JPEG frames and writes them into the
/// App Group container so the main PixelAgent app can serve screenshot · /frame · /stream and
/// record MP4 clips:
///
///   group.app.withpic.pixelagent/PixelAgentFrames/frame.jpg       latest JPEG frame
///   group.app.withpic.pixelagent/PixelAgentFrames/frame.json      {ts_ms, width, height, seq, quality}
///   group.app.withpic.pixelagent/PixelAgentFrames/broadcast.json  {active, started_at_ms, updated_at_ms, seq}
///
/// Throttled to ~4 fps (minIntervalMs 250) to keep CPU / battery use low on an iPhone 6s.
final class SampleHandler: RPBroadcastSampleHandler {

    private let appGroupID = "group.app.withpic.pixelagent"
    private let folderName = "PixelAgentFrames"
    private let frameFile = "frame.jpg"
    private let metaFile = "frame.json"
    private let broadcastFile = "broadcast.json"

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "app.withpic.pixelagent.broadcast", qos: .utility)
    private let maxWidth: CGFloat = 720
    private let jpegQuality: CGFloat = 0.55
    private let minIntervalMs: Int64 = 250

    private var seq = 0
    private var startedAtMs: Int64 = 0
    private var lastAcceptedMs: Int64 = 0

    private var directoryURL: URL? {
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(folderName, isDirectory: true)
    }

    private func nowMs() -> Int64 {
        return Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    private func ensureDirectory() -> URL? {
        guard let dir = directoryURL else { return nil }
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }

    // MARK: - RPBroadcastSampleHandler lifecycle

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        startedAtMs = nowMs()
        seq = 0
        lastAcceptedMs = 0
        writeBroadcastState(active: true)
    }

    override func broadcastPaused() {
        // Keep the last state; frames simply stop arriving while paused.
    }

    override func broadcastResumed() {
        writeBroadcastState(active: true)
    }

    override func broadcastFinished() {
        writeBroadcastState(active: false)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        let now = nowMs()
        if now - lastAcceptedMs < minIntervalMs { return }
        lastAcceptedMs = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        queue.async { [weak self] in
            self?.handleVideo(pixelBuffer: pixelBuffer, tsMs: now)
        }
    }

    // MARK: - Frame conversion

    private func handleVideo(pixelBuffer: CVPixelBuffer, tsMs: Int64) {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        if extent.width <= 0 || extent.height <= 0 { return }
        let scale = min(1.0, maxWidth / extent.width)
        if scale < 1.0 {
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let outputExtent = image.extent.integral
        guard outputExtent.width > 0, outputExtent.height > 0 else { return }
        guard let cgImage = ciContext.createCGImage(image, from: outputExtent) else { return }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: jpegQuality) else { return }
        guard let dir = ensureDirectory() else { return }

        seq += 1
        let frameURL = dir.appendingPathComponent(frameFile)
        let metaURL = dir.appendingPathComponent(metaFile)
        do {
            try jpeg.write(to: frameURL, options: [.atomic])
        } catch {
            return
        }
        let meta: [String: Any] = [
            "ts_ms": tsMs,
            "width": Int(outputExtent.width),
            "height": Int(outputExtent.height),
            "seq": seq,
            "quality": Int((jpegQuality * 100.0).rounded())
        ]
        if let metaData = try? JSONSerialization.data(withJSONObject: meta, options: []) {
            try? metaData.write(to: metaURL, options: [.atomic])
        }
        writeBroadcastState(active: true)
    }

    private func writeBroadcastState(active: Bool) {
        guard let dir = ensureDirectory() else { return }
        let url = dir.appendingPathComponent(broadcastFile)
        var state: [String: Any] = [
            "active": active,
            "started_at_ms": startedAtMs,
            "updated_at_ms": nowMs(),
            "seq": seq
        ]
        if !active {
            state["ended_at_ms"] = nowMs()
        }
        if let data = try? JSONSerialization.data(withJSONObject: state, options: []) {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
