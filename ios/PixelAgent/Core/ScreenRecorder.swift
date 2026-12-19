import Foundation
import AVFoundation
import CoreVideo
import UIKit

/// Records the ReplayKit broadcast frames (the JPEG written by the Broadcast Upload
/// Extension into the App Group container) into an H.264 `.mp4` with AVAssetWriter.
/// The main app polls the shared latest frame at `fps` and appends it to the video.
final class ScreenRecorder {

    static let shared = ScreenRecorder()

    private let queue = DispatchQueue(label: "app.withpic.pixelagent.screenrecorder")
    private let lock = NSLock()
    private let fm = FileManager.default

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var timer: DispatchSourceTimer?

    private var recording = false
    private var startedAtMs: Int64 = 0
    private var outputURL: URL?
    private var relativePath = ""
    private var fps = 5
    private var maxDurationMs: Int64 = 0
    private var videoWidth = 0
    private var videoHeight = 0
    private var bitrateKbps = 1500
    private var frameCount = 0
    private var appendedAtMs: Int64 = 0

    private var cachedSeq = -1
    private var cachedTs: Int64 = -1
    private var cachedImage: UIImage?

    private var lastFinished: PAObject?
    private var lastError = ""

    var onRecordingFinished: ((PAObject) -> Void)?

    private init() {
    }

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    // MARK: - Paths

    func recordingsDirectory() -> URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = docs.appendingPathComponent("screen_recordings", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }

    private func fileSize(_ url: URL?) -> Int {
        guard let url = url else { return 0 }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    private func sanitizeFilename(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        var out = ""
        for ch in raw.unicodeScalars {
            if allowed.contains(ch) { out.unicodeScalars.append(ch) } else { out.append("_") }
        }
        if out.isEmpty { out = "screen.mp4" }
        if !out.lowercased().hasSuffix(".mp4") { out += ".mp4" }
        return out
    }

    private func timestampName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "screen_\(f.string(from: Date())).mp4"
    }

    // MARK: - Start

    func start(_ params: PAObject) -> PAObject {
        let store = SharedFrameStore.shared
        let bStatus = store.broadcastStatus()
        guard bStatus.active else {
            return [
                "ok": false,
                "op": "screen_record_start",
                "error": "screen_record_unavailable: ReplayKit broadcast is not active. Start the screen broadcast from the Broadcast tab (or RPSystemBroadcastPickerView) first."
            ]
        }
        guard let frame = store.latestFrame(), let uiImage = UIImage(data: frame.data) else {
            return [
                "ok": false,
                "op": "screen_record_start",
                "error": "screen_record_unavailable: no broadcast frame has been written to the App Group container yet"
            ]
        }

        lock.lock()
        if recording {
            lock.unlock()
            var res = statusLocked()
            res["already_recording"] = true
            return res
        }
        lock.unlock()

        let fpsValue = PAHttpUtil.clampInt(PAJSON.intValue(params["fps"], 5), 1, 10)
        let maxDuration = PAHttpUtil.clampInt(PAJSON.intValue(params["max_duration_ms"], 0), 0, 3600000)
        let bitrate = PAHttpUtil.clampInt(PAJSON.intValue(params["bitrate_kbps"], 1500), 200, 8000)
        let maxWidth = PAHttpUtil.clampInt(PAJSON.intValue(params["max_width"], 0), 0, 4096)

        var width = Int((uiImage.size.width * max(uiImage.scale, 1.0)).rounded())
        var height = Int((uiImage.size.height * max(uiImage.scale, 1.0)).rounded())
        if maxWidth > 0 && width > maxWidth {
            let ratio = Double(maxWidth) / Double(width)
            width = maxWidth
            height = Int((Double(height) * ratio).rounded())
        }
        // H.264 requires even dimensions.
        if width < 2 { width = 2 }
        if height < 2 { height = 2 }
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }

        let name = sanitizeFilename(PAJSON.stringValue(params["filename"], timestampName()))
        let dir = recordingsDirectory()
        var url = dir.appendingPathComponent(name)
        var suffix = 1
        while fm.fileExists(atPath: url.path) {
            let base = (name as NSString).deletingPathExtension
            url = dir.appendingPathComponent("\(base)_\(suffix).mp4")
            suffix += 1
        }

        guard let newWriter = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            return ["ok": false, "op": "screen_record_start", "error": "screen_record_start_failed: could not create AVAssetWriter at \(url.lastPathComponent)"]
        }

        let compression: PAObject = [
            AVVideoAverageBitRateKey: bitrate * 1000,
            AVVideoMaxKeyFrameIntervalKey: fpsValue * 2,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel
        ]
        let settings: PAObject = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let attrs: PAObject = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        guard newWriter.canAdd(input) else {
            return ["ok": false, "op": "screen_record_start", "error": "screen_record_start_failed: AVAssetWriter rejected the video input"]
        }
        newWriter.add(input)
        guard newWriter.startWriting() else {
            let msg = newWriter.error?.localizedDescription ?? "startWriting failed"
            return ["ok": false, "op": "screen_record_start", "error": "screen_record_start_failed: \(msg)"]
        }
        newWriter.startSession(atSourceTime: .zero)

        let now = PAHttpUtil.nowMs()
        lock.lock()
        writer = newWriter
        videoInput = input
        adaptor = pixelAdaptor
        outputURL = url
        relativePath = "screen_recordings/\(url.lastPathComponent)"
        fps = fpsValue
        maxDurationMs = Int64(maxDuration)
        videoWidth = width
        videoHeight = height
        bitrateKbps = bitrate
        frameCount = 0
        startedAtMs = now
        appendedAtMs = now
        lastError = ""
        cachedSeq = -1
        cachedTs = -1
        cachedImage = nil
        recording = true
        lock.unlock()

        let interval = DispatchTimeInterval.milliseconds(max(50, 1000 / fpsValue))
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(10), repeating: interval, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        lock.lock()
        timer = t
        lock.unlock()
        t.resume()

        var res: PAObject = [
            "ok": true,
            "op": "screen_record_start",
            "recording": true,
            "started_at": now,
            "path": relativePath,
            "location": "documents",
            "absolute_path": url.path,
            "format": "mp4",
            "mime": "video/mp4",
            "video_codec": "h264",
            "fps": fpsValue,
            "width": width,
            "height": height,
            "bitrate_kbps": bitrate,
            "max_duration_ms": maxDuration,
            "auto_stop": maxDuration > 0,
            "source": "replaykit",
            "frame_poll_ms": 1000 / fpsValue
        ]
        res["file_read_hint"] = [
            "op": "file_read",
            "params": ["location": "documents", "path": relativePath, "encoding": "base64"]
        ]
        return res
    }

    // MARK: - Tick (recorder queue)

    private func tick() {
        lock.lock()
        let isOn = recording
        let input = videoInput
        let pixelAdaptor = adaptor
        let currentFps = fps
        let started = startedAtMs
        let maxDur = maxDurationMs
        let width = videoWidth
        let height = videoHeight
        lock.unlock()
        guard isOn, let videoInput = input, let adaptor = pixelAdaptor else { return }

        let now = PAHttpUtil.nowMs()
        if maxDur > 0 && now - started >= maxDur {
            finish(autoStopped: true, wait: false, notify: true)
            return
        }
        if !videoInput.isReadyForMoreMediaData { return }

        guard let frame = SharedFrameStore.shared.latestFrame() else { return }
        let seq = PAJSON.intValue(frame.meta["seq"], -1)
        let ts = PAJSON.int64Value(frame.meta["ts_ms"], 0)

        lock.lock()
        let needDecode = (seq != cachedSeq || ts != cachedTs || cachedImage == nil)
        let cached = cachedImage
        lock.unlock()

        var image = cached
        if needDecode {
            guard let decoded = UIImage(data: frame.data) else { return }
            image = decoded
            lock.lock()
            cachedSeq = seq
            cachedTs = ts
            cachedImage = decoded
            lock.unlock()
        }
        guard let usableImage = image else { return }

        guard let pixelBuffer = makePixelBuffer(from: usableImage, width: width, height: height, pool: adaptor.pixelBufferPool) else {
            lock.lock()
            lastError = "pixel buffer allocation failed"
            lock.unlock()
            return
        }

        lock.lock()
        let count = frameCount
        lock.unlock()
        let presentation = CMTime(value: Int64(count), timescale: Int32(max(currentFps, 1)))
        if adaptor.append(pixelBuffer, withPresentationTime: presentation) {
            lock.lock()
            frameCount += 1
            appendedAtMs = PAHttpUtil.nowMs()
            lock.unlock()
        } else {
            lock.lock()
            lastError = writer?.error?.localizedDescription ?? "append failed"
            lock.unlock()
        }
    }

    private func makePixelBuffer(from image: UIImage, width: Int, height: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool = pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        }
        if buffer == nil {
            let attrs: PAObject = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
        }
        guard let pb = buffer else { return nil }
        guard let cgImage = image.cgImage else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // aspect-fit the CGImage into width x height
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        if imgW > 0 && imgH > 0 {
            let scale = min(CGFloat(width) / imgW, CGFloat(height) / imgH)
            let drawW = imgW * scale
            let drawH = imgH * scale
            let rect = CGRect(x: (CGFloat(width) - drawW) / 2.0, y: (CGFloat(height) - drawH) / 2.0, width: drawW, height: drawH)
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: rect)
        }
        return pb
    }

    // MARK: - Stop / Finish

    func stop(_ params: PAObject) -> PAObject {
        let autoStopped = PAJSON.boolValue(params["auto_stopped"], false)
        if !isRecording {
            return [
                "ok": false,
                "op": "screen_record_stop",
                "recording": false,
                "error": "screen_record_not_active: no screen recording is in progress"
            ]
        }
        return finish(autoStopped: autoStopped, wait: true, notify: false)
    }

    private func finish(autoStopped: Bool, wait: Bool, notify: Bool) -> PAObject {
        lock.lock()
        guard recording else {
            lock.unlock()
            return ["ok": false, "op": "screen_record_stop", "recording": false, "error": "screen_record_not_active: no screen recording is in progress"]
        }
        recording = false
        let t = timer
        timer = nil
        let writer = self.writer
        let input = self.videoInput
        let adaptor = self.adaptor
        let url = outputURL
        let rel = relativePath
        let started = startedAtMs
        let currentFps = fps
        let width = videoWidth
        let height = videoHeight
        let frames = frameCount
        let bitrate = bitrateKbps
        let err = lastError
        lock.unlock()

        t?.cancel()
        if !notify {
            // Called from the RPC queue: wait for an in-flight tick to finish appending.
            queue.sync { }
        }

        adaptor?.assetWriterInput.markAsFinished()
        input?.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        var finishError: String = ""
        if let writer = writer {
            writer.finishWriting {
                if writer.status == .failed {
                    finishError = writer.error?.localizedDescription ?? "finishWriting failed"
                }
                sem.signal()
            }
            if wait {
                _ = sem.wait(timeout: .now() + 20)
            } else {
                _ = sem.wait(timeout: .now() + 20)
            }
        } else {
            sem.signal()
        }

        let stoppedAt = PAHttpUtil.nowMs()
        let bytes = fileSize(url)
        var sha = ""
        if let url = url, let data = try? Data(contentsOf: url) {
            sha = PAHttpUtil.sha256Hex(data)
        }
        let elapsed = max(0, stoppedAt - started)
        let videoDurationMs: Int64 = frames > 0 ? Int64(Double(frames) * 1000.0 / Double(max(currentFps, 1))) : 0

        var res: PAObject = [
            "ok": finishError.isEmpty,
            "op": "screen_record_stop",
            "stopped": true,
            "recording": false,
            "auto_stopped": autoStopped,
            "path": rel,
            "location": "documents",
            "format": "mp4",
            "mime": "video/mp4",
            "video_codec": "h264",
            "bytes": bytes,
            "size": bytes,
            "duration_ms": elapsed,
            "video_duration_ms": videoDurationMs,
            "elapsed_ms": elapsed,
            "frames": frames,
            "fps": currentFps,
            "width": width,
            "height": height,
            "bitrate_kbps": bitrate,
            "sha256": sha,
            "started_at": started,
            "stopped_at": stoppedAt
        ]
        if let url = url {
            res["absolute_path"] = url.path
            res["file_read_hint"] = [
                "op": "file_read",
                "params": ["location": "documents", "path": rel, "encoding": "base64"]
            ]
        }
        if !finishError.isEmpty {
            res["error"] = "screen_record_stop_failed: \(finishError)"
        } else if !err.isEmpty {
            res["last_append_error"] = err
        }

        lock.lock()
        lastFinished = res
        self.writer = nil
        self.videoInput = nil
        self.adaptor = nil
        lock.unlock()

        if notify {
            onRecordingFinished?(res)
        }
        return res
    }

    // MARK: - Status

    func status() -> PAObject {
        lock.lock()
        defer { lock.unlock() }
        return statusLocked()
    }

    private func statusLocked() -> PAObject {
        var res: PAObject = [
            "ok": true,
            "op": "screen_record_status",
            "recording": recording
        ]
        if recording {
            let now = PAHttpUtil.nowMs()
            res["path"] = relativePath
            res["location"] = "documents"
            res["started_at"] = startedAtMs
            res["elapsed_ms"] = max(0, now - startedAtMs)
            res["fps"] = fps
            res["frames"] = frameCount
            res["width"] = videoWidth
            res["height"] = videoHeight
            res["bitrate_kbps"] = bitrateKbps
            res["max_duration_ms"] = maxDurationMs
            if maxDurationMs > 0 {
                res["remaining_ms"] = max(0, maxDurationMs - max(0, now - startedAtMs))
            }
            res["bytes"] = fileSize(outputURL)
            if let u = outputURL { res["absolute_path"] = u.path }
            if !lastError.isEmpty { res["last_error"] = lastError }
        } else if let last = lastFinished {
            res["last_result"] = last
            if let p = last["path"] { res["last_path"] = p }
            if let b = last["bytes"] { res["last_bytes"] = b }
        }
        return res
    }
}
