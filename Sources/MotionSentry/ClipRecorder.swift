import AVFoundation
import CoreMedia
import UIKit

/// Saves a short video around each detection, including the seconds BEFORE the
/// trigger — by the time a subject is confirmed they have already walked into
/// frame, and the approach is the part worth seeing.
///
/// The ring holds JPEG-encoded frames, never CMSampleBuffers. Capture buffers
/// come from a small fixed pool owned by the camera; retaining six seconds of
/// them starves that pool and the system kills the app. That is exactly what
/// crashed on arming.
final class ClipRecorder {

    /// Read live from Settings rather than captured once: these are sliders the
    /// user can move, and as constants they made both of them do nothing.
    private var preRoll: TimeInterval { Settings.shared.clipPreRoll }
    private var postRoll: TimeInterval { Settings.shared.clipPostRoll }
    /// Pre-roll frame rate, from the power budget. Encoding a JPEG per frame
    /// for hours is a real cost even when nothing is ever detected.
    private var fps: Double { max(3, PowerManager.clipFPSSnapshot) }
    private let longEdge: CGFloat = 1280

    private struct Frame { let jpeg: Data; let t: TimeInterval }

    private var ring: [Frame] = []
    private let queue = DispatchQueue(label: "clip.recorder", qos: .utility)
    /// The asset writer's own queue. It must not be `queue`: the writer's
    /// ready-for-data callback is scheduled on whatever queue it is handed, and
    /// `write()` runs on `queue`, so asking for the callback there and then
    /// waiting for it on the same serial queue deadlocked on the very first clip.
    private let writeQueue = DispatchQueue(label: "clip.writer", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var recording: [Frame] = []
    private var recordingUntil: Date?
    private var currentLabel = "clip"
    private var lastAccepted: TimeInterval = -1

    // MARK: Full-session recording
    // A streaming writer that runs the whole time the user is watching, so a
    // session with no detection (hitting against a wall) is still saved. Unlike
    // the trigger clip above it never buffers frames in memory — each frame is
    // scaled and appended straight to the file, then released.
    private var wantSession = false
    private var sessionLabel = "session"
    private var sessionWriter: AVAssetWriter?
    private var sessionInput: AVAssetWriterInput?
    private var sessionAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionURL: URL?
    private var sessionStart: Double?
    private var sessionW = 0, sessionH = 0
    private var lastSession: TimeInterval = -1
    private var sessionDropped = 0

    var onClipFinished: ((URL) -> Void)?
    /// Fires as soon as the file is opened, so an event can show "recording…"
    /// rather than waiting the full post-roll before it links.
    var onClipAssigned: ((UUID, URL) -> Void)?

    static var clipsDirectory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Called for every camera frame while armed. Encodes on a background queue
    /// and lets the capture buffer go immediately.
    func ingest(_ sampleBuffer: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard t.isFinite else { return }
        ingest(image: CIImage(cvPixelBuffer: pixels), at: t)
    }

    /// Recording a frame from a feed that is not this device's camera, which has
    /// a pixel buffer and a wall-clock time but no sample buffer to read a
    /// presentation timestamp from.
    func ingest(external pixels: CVPixelBuffer, at seconds: Double) {
        guard seconds.isFinite else { return }
        ingest(image: CIImage(cvPixelBuffer: pixels), at: seconds)
    }

    /// Recording a redacted frame. A privacy layer has already composited the
    /// image, and this is the path that keeps the redaction in the clip rather
    /// than only on screen — a blur that exists in the preview and not in the
    /// recording has not protected anybody.
    func ingest(redacted image: CGImage, at seconds: Double) {
        guard seconds.isFinite else { return }
        ingest(image: CIImage(cgImage: image), at: seconds)
    }

    private func ingest(image ci: CIImage, at t: Double) {
        // Thin to the clip frame rate before doing any work.
        guard t - lastAccepted >= (1.0 / fps) - 0.002 else { return }
        lastAccepted = t

        let scale = min(1, longEdge / max(ci.extent.width, ci.extent.height))
        let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = ciContext.createCGImage(small, from: small.extent),
              let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.6) else { return }

        let frame = Frame(jpeg: jpeg, t: t)
        queue.async { [weak self] in
            guard let self else { return }
            if self.recordingUntil != nil {
                self.recording.append(frame)
                if let until = self.recordingUntil, Date() >= until { self.write() }
                return
            }
            self.ring.append(frame)
            while let first = self.ring.first, t - first.t > self.preRoll {
                self.ring.removeFirst()
            }
        }
    }

    /// Identifier of the detection that opened the current clip, so the event
    /// list can point at the right file once writing finishes.
    private var currentTag: UUID?

    func trigger(label: String, tag: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.recordingUntil != nil {
                // Same continuous event — extend rather than start a second file.
                self.recordingUntil = Date().addingTimeInterval(self.postRoll)
                return
            }
            self.currentLabel = label
            // The tag was accepted and then dropped on the floor. `currentTag` was
            // declared and never assigned, so `onClipAssigned` never fired and no
            // event in the list ever got its `clipURL` — every detection showed no
            // recording even though the file was on disk. The whole
            // event-to-clip link was dead.
            self.currentTag = tag
            self.recording = self.ring
            self.ring.removeAll()
            self.recordingUntil = Date().addingTimeInterval(self.postRoll)
        }
    }

    /// Begin recording the whole session. The file is opened lazily on the first
    /// frame, when the frame size is known.
    func startSession(label: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionLabel = label
            self.wantSession = true
        }
    }

    /// Finish and finalise the session file, making it available in the library.
    func stopSession() {
        queue.async { [weak self] in self?.finishSession() }
    }

    func ingestSession(pixelBuffer: CVPixelBuffer, at seconds: Double) {
        guard seconds.isFinite else { return }
        feedSession(CIImage(cvPixelBuffer: pixelBuffer), at: seconds)
    }

    func ingestSession(cgImage: CGImage, at seconds: Double) {
        guard seconds.isFinite else { return }
        feedSession(CIImage(cgImage: cgImage), at: seconds)
    }

    private func feedSession(_ ci: CIImage, at t: Double) {
        // Thin to the clip frame rate, independently of the trigger-clip ring.
        guard t - lastSession >= (1.0 / fps) - 0.002 else { return }
        lastSession = t
        queue.async { [weak self] in
            guard let self, self.wantSession else { return }
            if self.sessionWriter == nil { self.openSession(from: ci) }
            guard let input = self.sessionInput, let adaptor = self.sessionAdaptor else { return }
            if self.sessionStart == nil { self.sessionStart = t }
            let start = self.sessionStart ?? t
            guard input.isReadyForMoreMediaData else { self.sessionDropped += 1; return }
            guard let pool = adaptor.pixelBufferPool else { return }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
            guard let dst = out else { return }
            // Scale the frame to the session's fixed size so one encode holds the
            // whole clip even if orientation shifts mid-session.
            let scaleX = CGFloat(self.sessionW) / max(1, ci.extent.width)
            let scaleY = CGFloat(self.sessionH) / max(1, ci.extent.height)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            self.ciContext.render(scaled, to: dst)
            adaptor.append(dst, withPresentationTime:
                CMTime(seconds: max(0, t - start), preferredTimescale: 600))
        }
    }

    private func openSession(from ci: CIImage) {
        let w = Int(ci.extent.width / 2) * 2
        let h = Int(ci.extent.height / 2) * 2
        guard w > 0, h > 0 else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = Self.clipsDirectory.appendingPathComponent("\(stamp)_\(sessionLabel).mp4")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000]
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ])
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: .zero)
        sessionWriter = writer; sessionInput = input; sessionAdaptor = adaptor
        sessionURL = url; sessionW = w; sessionH = h; sessionDropped = 0
    }

    private func finishSession() {
        wantSession = false
        guard let writer = sessionWriter, let input = sessionInput else {
            sessionWriter = nil; sessionInput = nil; sessionAdaptor = nil
            sessionURL = nil; sessionStart = nil; lastSession = -1
            return
        }
        let url = sessionURL
        input.markAsFinished()
        writer.finishWriting { [weak self] in
            if writer.status == .completed, let url {
                DispatchQueue.main.async { self?.onClipFinished?(url) }
                Self.prune()
            } else {
                print("session write failed: \(writer.error?.localizedDescription ?? "unknown")")
            }
        }
        sessionWriter = nil; sessionInput = nil; sessionAdaptor = nil
        sessionURL = nil; sessionStart = nil; lastSession = -1
    }

    private func write() {
        let frames = recording
        let tag = currentTag
        recording.removeAll()
        recordingUntil = nil
        currentTag = nil
        guard frames.count > 4, let first = UIImage(data: frames[0].jpeg) else { return }

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = Self.clipsDirectory.appendingPathComponent("\(stamp)_\(currentLabel).mp4")

        let w = Int(first.size.width / 2) * 2
        let h = Int(first.size.height / 2) * 2
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000]
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { return }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ])
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: .zero)

        // The event can show "recording…" and link to the file as soon as it
        // exists, rather than only after the post-roll has elapsed.
        if let tag {
            DispatchQueue.main.async { [weak self] in self?.onClipAssigned?(tag, url) }
        }

        let base = frames[0].t
        var index = 0
        // No semaphore. Finishing is driven from inside the callback when the
        // frames run out, which is the pattern this API is built for — the
        // previous version blocked the calling queue waiting for a callback it
        // had scheduled onto that same queue, so the first clip hung the clip
        // queue permanently and every later frame piled up behind it.
        input.requestMediaDataWhenReady(on: writeQueue) {
            while input.isReadyForMoreMediaData {
                guard index < frames.count else {
                    input.markAsFinished()
                    writer.finishWriting { [weak self] in
                        guard writer.status == .completed else {
                            print("clip write failed: \(writer.error?.localizedDescription ?? "unknown")")
                            return
                        }
                        DispatchQueue.main.async { self?.onClipFinished?(url) }
                    }
                    return
                }
                let f = frames[index]; index += 1
                guard let img = UIImage(data: f.jpeg)?.cgImage,
                      let pool = adaptor.pixelBufferPool else { continue }
                var out: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
                guard let dst = out else { continue }
                CVPixelBufferLockBaseAddress(dst, [])
                if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(dst),
                                       width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(dst),
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                   | CGBitmapInfo.byteOrder32Little.rawValue) {
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
                CVPixelBufferUnlockBaseAddress(dst, [])
                adaptor.append(dst, withPresentationTime:
                    CMTime(seconds: max(0, f.t - base), preferredTimescale: 600))
            }
        }
    }

    static func existingClips() -> [URL] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: clipsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return [] }
        return files.filter { $0.pathExtension == "mp4" }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return a > b
        }
    }

    /// Total bytes the clip folder is using right now.
    static func storageUsed() -> Int64 {
        existingClips().reduce(0) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    /// Space used, device space left, and how many clips there are. Without the
    /// free-space half, a recording folder grows invisibly until the device is
    /// full and the camera starts failing for reasons nobody connects to video.
    static func storageReport() -> (used: Int64, free: Int64, count: Int) {
        let clips = existingClips()
        let used = clips.reduce(Int64(0)) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        return (used, free, clips.count)
    }

    /// Delete every saved clip.
    static func deleteAll() {
        let fm = FileManager.default
        for url in existingClips() { try? fm.removeItem(at: url) }
    }

    static func prune(keeping limit: Int = Settings.shared.clipRetention) {
        let fm = FileManager.default
        for old in existingClips().dropFirst(limit) { try? fm.removeItem(at: old) }
    }
}
