import Foundation
import AVFoundation
import UIKit

/// Camera / audio / TTS ops:
///   camera_snap         - one-shot AVCapturePhotoOutput capture (front/back) as Base64 JPEG
///   audio_record_start / audio_record_stop - AVAudioRecorder to Documents/recordings/*.m4a
///   audio_play          - AVAudioPlayer playback of an app Documents recording
///   tts_speak / tts_stop - AVSpeechSynthesizer
enum MediaOps {

    static func handle(_ op: String, _ params: PAObject) throws -> PAObject {
        switch op {
        case "camera_snap": return CameraCapturer.shared.snap(params)
        case "audio_record_start": return AudioManager.shared.startRecording(params)
        case "audio_record_stop": return AudioManager.shared.stopRecording(params)
        case "audio_play": return AudioManager.shared.play(params)
        case "tts_speak": return TTSSpeaker.shared.speak(params)
        case "tts_stop": return TTSSpeaker.shared.stop(params)
        default: throw PAAgentError("unknown op: \(op)")
        }
    }
}

// MARK: - Camera

final class CameraCapturer: NSObject {

    static let shared = CameraCapturer()

    private let sessionQueue = DispatchQueue(label: "app.withpic.pixelagent.camera.session")

    private override init() {
        super.init()
    }

    func snap(_ params: PAObject) -> PAObject {
        let cameraRaw = PAJSON.stringValue(params["camera"], "back").trimmingCharacters(in: .whitespaces).lowercased()
        let camera = (cameraRaw == "front" || cameraRaw == "selfie" || cameraRaw == "facing_front") ? "front" : "back"
        let position: AVCaptureDevice.Position = camera == "front" ? .front : .back
        let quality = PAHttpUtil.clampInt(PAJSON.intValue(params["quality"], 80), 1, 100)
        let maxWidth = PAHttpUtil.clampInt(PAJSON.intValue(params["max_width"], 0), 0, 4096)
        let includeBase64 = PAJSON.has(params, "include_base64") ? PAJSON.boolValue(params["include_base64"], true) : true

        // Permission
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authStatus == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { ok in
                granted = ok
                sem.signal()
            }
            let r = sem.wait(timeout: .now() + .seconds(20))
            if r == .timedOut || !granted {
                return permissionError(camera: camera, status: "not_determined")
            }
        } else if authStatus != .authorized {
            return permissionError(camera: camera, status: authStatus == .restricted ? "restricted" : "denied")
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) ?? AVCaptureDevice.default(for: .video) else {
            return [
                "ok": false,
                "op": "camera_snap",
                "camera": camera,
                "error": "camera_unavailable: no \(camera) camera is available on this device"
            ]
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        let output = AVCapturePhotoOutput()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_unavailable: capture session rejected input"]
            }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_unavailable: capture session rejected photo output"]
            }
            session.addOutput(output)
            session.commitConfiguration()
        } catch {
            return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_unavailable: \(error.localizedDescription)"]
        }

        if let conn = output.connection(with: .video), conn.isVideoOrientationSupported {
            let orientation = runOnMain { UIDevice.current.orientation }
            switch orientation {
            case .portraitUpsideDown: conn.videoOrientation = .portraitUpsideDown
            case .landscapeLeft: conn.videoOrientation = .landscapeLeft
            case .landscapeRight: conn.videoOrientation = .landscapeRight
            default: conn.videoOrientation = .portrait
            }
        }

        sessionQueue.sync {
            session.startRunning()
        }

        let settings = AVCapturePhotoSettings()
        if output.supportedFlashModes.contains(.off) {
            settings.flashMode = .off
        }

        let sem = DispatchSemaphore(value: 0)
        let delegate = PhotoCaptureDelegate(semaphore: sem)
        output.capturePhoto(with: settings, delegate: delegate)
        let waitResult = sem.wait(timeout: .now() + .seconds(20))

        sessionQueue.sync {
            session.stopRunning()
        }

        if waitResult == .timedOut {
            return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_capture_timeout: no photo was delivered within 20s"]
        }
        if let err = delegate.errorMessage {
            return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_capture_failed: \(err)"]
        }
        guard let photoData = delegate.photoData, let image = UIImage(data: photoData) else {
            return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_capture_failed: photo data could not be decoded"]
        }
        guard let encoded = ImageUtil.encode(image, maxWidth: maxWidth, quality: quality) else {
            return ["ok": false, "op": "camera_snap", "camera": camera, "error": "camera_capture_failed: JPEG encoding failed"]
        }

        var res: PAObject = [
            "ok": true,
            "op": "camera_snap",
            "camera": camera,
            "lens_facing": camera,
            "width": encoded.width,
            "height": encoded.height,
            "bytes": encoded.data.count,
            "format": "jpeg",
            "mime": "image/jpeg",
            "quality": quality,
            "max_width": maxWidth,
            "source_bytes": photoData.count,
            "timestamp_ms": PAHttpUtil.nowMs()
        ]
        if includeBase64 {
            res["image_base64"] = PAHttpUtil.base64(encoded.data)
        } else {
            res["image_base64_skipped"] = true
        }
        return res
    }

    private func permissionError(camera: String, status: String) -> PAObject {
        return [
            "ok": false,
            "op": "camera_snap",
            "camera": camera,
            "permission_granted": false,
            "status": status,
            "error": "camera_permission_denied: grant Camera permission in the PixelAgent app (Permissions tab)"
        ]
    }
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {

    private let sem: DispatchSemaphore
    private let lock = NSLock()
    private var finished = false
    private(set) var photoData: Data?
    private(set) var errorMessage: String?

    init(semaphore: DispatchSemaphore) {
        self.sem = semaphore
        super.init()
    }

    private func complete(data: Data?, error: String?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        photoData = data
        errorMessage = error
        lock.unlock()
        sem.signal()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error = error {
            complete(data: nil, error: error.localizedDescription)
            return
        }
        if let data = photo.fileDataRepresentation() {
            complete(data: data, error: nil)
        } else {
            complete(data: nil, error: "empty photo data")
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error {
            complete(data: nil, error: error.localizedDescription)
        }
    }
}

// MARK: - Audio record / play

final class AudioManager: NSObject, AVAudioPlayerDelegate {

    static let shared = AudioManager()

    private let lock = NSLock()
    private let fm = FileManager.default
    private var recorder: AVAudioRecorder?
    private var recURL: URL?
    private var recRelPath = ""
    private var recStartedAt: Int64 = 0
    private var recMaxMs: Int64 = 0
    private var recAutoStopped = false
    private var recFormat = "m4a"
    private var recSampleRate = 44100
    private var recChannels = 1
    private var recBitRate = 128000
    private var recTimer: DispatchSourceTimer?

    private var player: AVAudioPlayer?
    private var playerPath = ""
    private var playerLoop = false

    private override init() {
        super.init()
    }

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recorder != nil
    }

    func recordingsDirectory() -> URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = docs.appendingPathComponent("recordings", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }

    private func timestampName(_ ext: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "rec_\(f.string(from: Date())).\(ext)"
    }

    private func fileSize(_ url: URL?) -> Int {
        guard let url = url else { return 0 }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    // MARK: start

    func startRecording(_ params: PAObject) -> PAObject {
        lock.lock()
        let already = recorder != nil
        lock.unlock()
        if already {
            return [
                "ok": false,
                "op": "audio_record_start",
                "recording": true,
                "error": "already_recording: stop the current recording with audio_record_stop first"
            ]
        }

        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .undetermined:
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            session.requestRecordPermission { ok in
                granted = ok
                sem.signal()
            }
            let r = sem.wait(timeout: .now() + .seconds(20))
            if r == .timedOut || !granted {
                return [
                    "ok": false,
                    "op": "audio_record_start",
                    "permission_granted": false,
                    "status": "not_determined",
                    "error": "audio_permission_denied: grant Microphone permission in the PixelAgent app (Permissions tab)"
                ]
            }
        case .denied:
            return [
                "ok": false,
                "op": "audio_record_start",
                "permission_granted": false,
                "status": "denied",
                "error": "audio_permission_denied: grant Microphone permission in the PixelAgent app (Permissions tab)"
            ]
        default:
            break
        }

        let formatRaw = PAJSON.stringValue(params["format"], "m4a").trimmingCharacters(in: .whitespaces).lowercased()
        let format = formatRaw == "aac" ? "m4a" : formatRaw
        let ext: String
        let settings: [String: Any]
        let sampleRate = PAHttpUtil.clampInt(PAJSON.intValue(params["sample_rate"], 44100), 8000, 48000)
        let channels = PAHttpUtil.clampInt(PAJSON.intValue(params["channels"], 1), 1, 2)
        let bitRate = PAHttpUtil.clampInt(PAJSON.intValue(params["bit_rate"], 128000), 32000, 320000)
        switch format {
        case "m4a":
            ext = "m4a"
            settings = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: bitRate,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]
        case "wav":
            ext = "wav"
            settings = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        case "caf":
            ext = "caf"
            settings = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        default:
            return ["ok": false, "op": "audio_record_start", "error": "unsupported format: \(formatRaw) (use m4a, wav or caf)"]
        }

        let maxDurationMs = PAHttpUtil.clampInt(PAJSON.intValue(params["max_duration_ms"], 0), 0, 3600000)

        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            return ["ok": false, "op": "audio_record_start", "error": "audio_session_failed: \(error.localizedDescription)"]
        }

        let dir = recordingsDirectory()
        var url = dir.appendingPathComponent(timestampName(ext))
        var suffix = 1
        while fm.fileExists(atPath: url.path) {
            let base = (url.lastPathComponent as NSString).deletingPathExtension
            url = dir.appendingPathComponent("\(base)_\(suffix).\(ext)")
            suffix += 1
        }

        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.prepareToRecord()
            guard rec.record() else {
                return ["ok": false, "op": "audio_record_start", "error": "audio_record_start_failed: AVAudioRecorder.record() returned false"]
            }
            let now = PAHttpUtil.nowMs()
            lock.lock()
            recorder = rec
            recURL = url
            recRelPath = "recordings/\(url.lastPathComponent)"
            recStartedAt = now
            recMaxMs = Int64(maxDurationMs)
            recAutoStopped = false
            recFormat = format
            recSampleRate = sampleRate
            recChannels = channels
            recBitRate = bitRate
            lock.unlock()

            if maxDurationMs > 0 {
                let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                t.schedule(deadline: .now() + .milliseconds(maxDurationMs))
                t.setEventHandler { [weak self] in
                    guard let self = self else { return }
                    self.lock.lock()
                    let stillRecording = self.recorder != nil
                    self.recAutoStopped = true
                    self.lock.unlock()
                    if stillRecording {
                        _ = self.stopRecording(["auto_stopped": true])
                    }
                }
                t.resume()
                lock.lock()
                recTimer = t
                lock.unlock()
            }

            var res: PAObject = [
                "ok": true,
                "op": "audio_record_start",
                "recording": true,
                "started_at": now,
                "path": recRelPath,
                "location": "documents",
                "absolute_path": url.path,
                "format": format,
                "mime": PAHttpUtil.mimeType(forPath: url.path),
                "sample_rate": sampleRate,
                "channels": channels,
                "bit_rate": bitRate,
                "max_duration_ms": maxDurationMs,
                "auto_stop": maxDurationMs > 0
            ]
            res["file_read_hint"] = [
                "op": "file_read",
                "params": ["location": "documents", "path": recRelPath, "encoding": "base64"]
            ]
            return res
        } catch {
            return ["ok": false, "op": "audio_record_start", "error": "audio_record_start_failed: \(error.localizedDescription)"]
        }
    }

    // MARK: stop

    func stopRecording(_ params: PAObject) -> PAObject {
        lock.lock()
        guard let rec = recorder else {
            lock.unlock()
            return [
                "ok": false,
                "op": "audio_record_stop",
                "recording": false,
                "error": "audio_record_not_active: no audio recording is in progress"
            ]
        }
        let timer = recTimer
        recTimer = nil
        let url = recURL
        let rel = recRelPath
        let started = recStartedAt
        let autoStopped = recAutoStopped || PAJSON.boolValue(params["auto_stopped"], false)
        let format = recFormat
        let sampleRate = recSampleRate
        let channels = recChannels
        let bitRate = recBitRate
        recorder = nil
        recURL = nil
        recRelPath = ""
        lock.unlock()

        timer?.cancel()
        let recorderTime = rec.currentTime
        rec.stop()
        let now = PAHttpUtil.nowMs()
        let elapsed = max(0, now - started)
        let durationMs = recorderTime > 0.01 ? Int64((recorderTime * 1000.0).rounded()) : elapsed

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // ignore
        }

        let bytes = fileSize(url)
        var sha = ""
        var base64Out: String?
        var base64Skipped = false
        let includeBase64 = PAJSON.boolValue(params["include_base64"], false)
        if let url = url {
            if let data = try? Data(contentsOf: url) {
                sha = PAHttpUtil.sha256Hex(data)
                if includeBase64 {
                    if data.count <= 8 * 1024 * 1024 {
                        base64Out = PAHttpUtil.base64(data)
                    } else {
                        base64Skipped = true
                    }
                }
            }
        }

        var res: PAObject = [
            "ok": true,
            "op": "audio_record_stop",
            "stopped": true,
            "recording": false,
            "auto_stopped": autoStopped,
            "path": rel,
            "location": "documents",
            "bytes": bytes,
            "duration_ms": durationMs,
            "elapsed_ms": elapsed,
            "format": format,
            "mime": url != nil ? PAHttpUtil.mimeType(forPath: url!.path) : "audio/mp4",
            "sample_rate": sampleRate,
            "channels": channels,
            "bit_rate": bitRate,
            "sha256": sha,
            "started_at": started,
            "stopped_at": now
        ]
        if let url = url {
            res["absolute_path"] = url.path
            res["file_read_hint"] = [
                "op": "file_read",
                "params": ["location": "documents", "path": rel, "encoding": "base64"]
            ]
        }
        if let b = base64Out {
            res["data_base64"] = b
        } else if base64Skipped {
            res["data_base64_skipped"] = true
        }
        return res
    }

    // MARK: play

    func play(_ params: PAObject) -> PAObject {
        if PAJSON.boolValue(params["stop"], false) {
            lock.lock()
            let had = player != nil
            player?.stop()
            player = nil
            playerPath = ""
            lock.unlock()
            return [
                "ok": true,
                "op": "audio_play",
                "stopped": true,
                "playing": false,
                "had_player": had
            ]
        }
        let path = PAJSON.stringValue(params["path"], PAJSON.stringValue(params["file"], "")).trimmingCharacters(in: .whitespaces)
        if path.isEmpty {
            return ["ok": false, "op": "audio_play", "error": "missing param: path"]
        }
        guard let url = FileOps.resolveSandboxURL(locationRaw: "documents", relative: path) else {
            return ["ok": false, "op": "audio_play", "error": "invalid_path: path escapes the documents sandbox"]
        }
        guard fm.fileExists(atPath: url.path) else {
            return ["ok": false, "op": "audio_play", "error": "file_not_found: \(path)"]
        }
        let loop = PAJSON.boolValue(params["loop"], false)
        let volume = PAJSON.clampDouble(PAJSON.doubleValue(params["volume"], 1.0), 0.0, 1.0)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.numberOfLoops = loop ? -1 : 0
            p.volume = Float(volume)
            p.prepareToPlay()
            guard p.play() else {
                return ["ok": false, "op": "audio_play", "error": "audio_play_failed: AVAudioPlayer.play() returned false"]
            }
            lock.lock()
            player = p
            playerPath = path
            playerLoop = loop
            lock.unlock()
            return [
                "ok": true,
                "op": "audio_play",
                "playing": true,
                "path": path,
                "absolute_path": url.path,
                "bytes": fileSize(url),
                "duration_ms": Int64((p.duration * 1000.0).rounded()),
                "loop": loop,
                "volume": PAJSON.round(volume, 2),
                "mime": PAHttpUtil.mimeType(forPath: url.path)
            ]
        } catch {
            return ["ok": false, "op": "audio_play", "error": "audio_play_failed: \(error.localizedDescription)"]
        }
    }

    private func throwError(_ message: String) {
        // Unused placeholder kept intentionally empty.
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lock.lock()
        self.player = nil
        self.playerPath = ""
        lock.unlock()
    }
}

// MARK: - TTS

final class TTSSpeaker: NSObject {

    static let shared = TTSSpeaker()

    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var utteranceCounter = 0
    private var lastUtteranceId = ""
    private var lastLanguage = ""
    private var lastText = ""

    private override init() {
        super.init()
    }

    private func normalizeLanguage(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty {
            let preferred = Locale.preferredLanguages.first ?? "ko-KR"
            return preferred
        }
        if s.contains("-") || s.contains("_") {
            return s.replacingOccurrences(of: "_", with: "-")
        }
        switch s.lowercased() {
        case "ko": return "ko-KR"
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "zh": return "zh-CN"
        case "es": return "es-ES"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "it": return "it-IT"
        case "pt": return "pt-BR"
        case "ru": return "ru-RU"
        case "vi": return "vi-VN"
        case "th": return "th-TH"
        case "id": return "id-ID"
        default: return s
        }
    }

    func speak(_ params: PAObject) -> PAObject {
        let text = PAJSON.stringValue(params["text"], PAJSON.stringValue(params["message"], ""))
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ["ok": false, "op": "tts_speak", "error": "missing param: text"]
        }
        let lang = normalizeLanguage(PAJSON.stringValue(params["lang"], PAJSON.stringValue(params["language"], "")))
        let rate = clampRate(PAJSON.has(params, "rate") ? PAJSON.doubleValue(params["rate"], 0.5) : 0.5)
        let pitch = PAJSON.clampDouble(PAJSON.doubleValue(params["pitch"], 1.0), 0.5, 2.0)
        let volume = PAJSON.clampDouble(PAJSON.doubleValue(params["volume"], 1.0), 0.0, 1.0)
        let queue = PAJSON.stringValue(params["queue"], "interrupt").lowercased()

        lock.lock()
        utteranceCounter += 1
        let n = utteranceCounter
        lock.unlock()
        let utteranceId = "utt-\(PAHttpUtil.nowMs())-\(n)"

        let voiceAvailable = AVSpeechSynthesisVoice(language: lang) != nil

        let synth = self.synthesizer
        runOnMain {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? session.setActive(true)
            if queue != "add" && synth.isSpeaking {
                synth.stopSpeaking(at: .immediate)
            }
            let utterance = AVSpeechUtterance(string: text)
            if let voice = AVSpeechSynthesisVoice(language: lang) {
                utterance.voice = voice
            }
            utterance.rate = Float(rate)
            utterance.pitchMultiplier = Float(pitch)
            utterance.volume = Float(volume)
            synth.speak(utterance)
        }

        lock.lock()
        lastUtteranceId = utteranceId
        lastLanguage = lang
        lastText = text
        lock.unlock()

        return [
            "ok": true,
            "op": "tts_speak",
            "speaking": true,
            "utterance_id": utteranceId,
            "lang": lang,
            "requested_lang": PAJSON.stringValue(params["lang"], ""),
            "rate": PAJSON.round(rate, 3),
            "pitch": PAJSON.round(pitch, 3),
            "volume": PAJSON.round(volume, 3),
            "queue": queue == "add" ? "add" : "interrupt",
            "text_length": text.count,
            "voice_available": voiceAvailable
        ]
    }

    private func clampRate(_ raw: Double) -> Double {
        // AVSpeechUtteranceDefaultSpeechRate is 0.5; allow 0.0 ... 1.0.
        return PAHttpUtil.clampDouble(raw, 0.0, 1.0)
    }

    func stop(_ params: PAObject) -> PAObject {
        let release = PAJSON.boolValue(params["release"], false)
        let synth = self.synthesizer
        runOnMain {
            synth.stopSpeaking(at: .immediate)
        }
        return [
            "ok": true,
            "op": "tts_stop",
            "stopped": true,
            "speaking": synth.isSpeaking,
            "engine_released": release,
            "last_utterance_id": lastUtteranceId,
            "lang": lastLanguage
        ]
    }
}
