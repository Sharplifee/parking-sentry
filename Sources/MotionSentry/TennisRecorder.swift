import AVFoundation

/// Writes what the tennis camera sees, every picture, with sound, at full size.
///
/// The file is finished in small pieces as it goes, so a call, a crash or a
/// closed app loses at most the last couple of seconds.
final class TennisRecorder {
    private let q = DispatchQueue(label: "tennis.recorder", qos: .userInitiated)
    private var writer: AVAssetWriter?, video: AVAssetWriterInput?, sound: AVAssetWriterInput?
    private var job: Job?
    private var first: CMTime?, last: CMTime = .zero, ending = false
    private var written = 0, missed = 0
    /// Pictures the encoder wasn't ready for yet. A moment's wait beats losing one.
    private var waiting: [CMSampleBuffer] = []
    private var newest = CMTime.negativeInfinity, soundEnd = CMTime.negativeInfinity

    private let lock = NSLock()
    private var _seconds = 0.0
    /// Seconds recorded so far in this file.
    var seconds: Double { lock.withLock { _seconds } }

    struct Job {
        var url: URL
        /// Stops by itself after exactly this long.
        var limit: Double?
        var fps: Double
        /// Setup clips get twice the detail of an ordinary session.
        var best: Bool
        var title: String
        var withSound: Bool
        /// Called once on the main queue with how long the file is, 0 if nothing was kept.
        var done: (Double) -> Void
    }

    func start(_ new: Job) {
        lock.withLock { _seconds = 0 }      // at once, or the last clip's time is read for this one
        q.async {
            self.close()
            self.job = new
            self.first = nil; self.ending = false; self.written = 0; self.missed = 0
            self.waiting = []; self.newest = .negativeInfinity; self.soundEnd = .negativeInfinity
        }
    }

    func stop() { q.async { self.close() } }
    /// Waits for everything before it, so files can be moved safely.
    func settled(_ then: @escaping () -> Void) { q.async { DispatchQueue.main.async(execute: then) } }

    /// Camera queue.
    func add(_ sample: CMSampleBuffer) {
        q.async {
            guard let job = self.job, !self.ending, CMSampleBufferDataIsReady(sample) else { return }
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            if self.writer == nil {
                guard self.open(job, like: sample) else { self.give(0); return }
                self.writer?.startSession(atSourceTime: t)
                self.first = t
            }
            // A picture from before the last one would ruin the whole file.
            guard t > self.newest else { return }
            self.newest = t
            guard let first = self.first, self.video != nil, self.writer?.status == .writing else {
                if self.writer?.status == .failed { self.close() }
                return
            }
            let into = (t - first).seconds
            if let limit = job.limit, into >= limit - 0.0005 {
                self.last = first + CMTime(seconds: limit, preferredTimescale: 90_000)
                self.close(); return
            }
            self.waiting.append(sample)
            if self.waiting.count > 8 { self.waiting.removeFirst(); self.missed += 1 }
            self.drain()
            self.last = t
            self.lock.withLock { self._seconds = into }
        }
    }

    private func drain() {
        while let s = waiting.first, let video, video.isReadyForMoreMediaData {
            waiting.removeFirst()
            if video.append(s) { written += 1 } else { missed += 1 }
        }
    }

    /// Microphone thread. `clock` is the one the pictures are stamped with.
    func add(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime, clock: CMClock?) {
        guard time.isHostTimeValid else { return }
        let host = CMClockMakeHostTimeFromSystemUnits(time.hostTime)
        let t = clock.map { CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: $0) } ?? host
        q.async {
            guard self.job != nil, !self.ending, let first = self.first, t >= first,
                  let sound = self.sound, self.writer?.status == .writing, sound.isReadyForMoreMediaData else { return }
            // The microphone's stamps wobble by a few thousandths. Pieces that
            // follow on are laid end to end; a real gap stays a gap.
            let wobble = (t - self.soundEnd).seconds
            if wobble < -0.05 { return }
            let at = abs(wobble) <= 0.05 ? self.soundEnd : t
            guard let sample = TennisRecorder.sample(buffer, at: at) else { return }
            if sound.append(sample) { self.soundEnd = at + CMTime(value: CMTimeValue(buffer.frameLength), timescale: CMTimeScale(buffer.format.sampleRate)) }
        }
    }

    private func open(_ job: Job, like sample: CMSampleBuffer) -> Bool {
        guard let picture = CMSampleBufferGetImageBuffer(sample) else { return false }
        let w = CVPixelBufferGetWidth(picture), h = CVPixelBufferGetHeight(picture)
        do {
            try? FileManager.default.removeItem(at: job.url)
            let writer = try AVAssetWriter(outputURL: job.url, fileType: .mov)
            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            writer.metadata = TennisRecorder.labels(job.title, Date())
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: VideoBits.rate(width: w, height: h, fps: job.fps, best: job.best),
                    AVVideoExpectedSourceFrameRateKey: Int(job.fps.rounded()),
                    AVVideoMaxKeyFrameIntervalDurationKey: 1,
                    AVVideoAllowFrameReorderingKey: false
                ]
            ])
            v.expectsMediaDataInRealTime = true
            guard writer.canAdd(v) else { throw NSError(domain: "TennisRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "This device can't record \(w)x\(h) video."]) }
            writer.add(v)
            var s: AVAssetWriterInput?
            if job.withSound {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 160_000
                ])
                a.expectsMediaDataInRealTime = true
                if writer.canAdd(a) { writer.add(a); s = a }
            }
            guard writer.startWriting() else { throw writer.error ?? NSError(domain: "TennisRecorder", code: 2) }
            self.writer = writer; video = v; sound = s
            EventLog.action("tennis.record.start", ["file": job.url.lastPathComponent, "size": "\(w)x\(h)", "fps": job.fps, "sound": s != nil])
            return true
        } catch {
            EventLog.error(error, name: "tennis.record.open")
            return false
        }
    }

    private func give(_ seconds: Double) {
        guard let j = job else { return }
        job = nil
        DispatchQueue.main.async { j.done(seconds) }
    }

    private func close() {
        guard !ending, let j = job else { return }
        guard let w = writer, let first else { give(0); return }
        ending = true
        // The encoder gets up to a fifth of a second to take the last few.
        for _ in 0..<20 where !waiting.isEmpty && w.status == .writing { drain(); if !waiting.isEmpty { usleep(10_000) } }
        missed += waiting.count; waiting = []
        let length = max(0, (last - first).seconds)
        let (wrote, lost) = (written, missed)
        let fail: (Error?) -> Void = { e in
            if let e { EventLog.error(e, name: "tennis.record.close") }
        }
        writer = nil; video?.markAsFinished(); sound?.markAsFinished(); video = nil; sound = nil
        job = nil
        guard w.status == .writing else {
            fail(w.error)
            // What was already finished piece by piece is still on disk.
            TennisRecorder.measure(j.url) { s in DispatchQueue.main.async { j.done(s) } }
            return
        }
        w.endSession(atSourceTime: last)
        w.finishWriting {
            fail(w.error)
            EventLog.action("tennis.record.stop", ["file": j.url.lastPathComponent, "seconds": length, "pictures": wrote, "missed": lost])
            DispatchQueue.main.async { j.done(w.status == .completed ? length : 0) }
        }
    }

    /// How long a file is, 0 when it can't be read.
    static func measure(_ url: URL, _ then: @escaping (Double) -> Void) {
        Task {
            let d = try? await AVURLAsset(url: url).load(.duration)
            then(d.map { $0.isNumeric ? $0.seconds : 0 } ?? 0)
        }
    }

    static func labels(_ title: String, _ date: Date) -> [AVMetadataItem] {
        func item(_ id: AVMetadataIdentifier, _ v: String) -> AVMetadataItem {
            let i = AVMutableMetadataItem()
            i.identifier = id; i.value = v as NSString; i.extendedLanguageTag = "und"
            return i
        }
        return [item(.quickTimeMetadataTitle, title), item(.quickTimeMetadataDescription, title),
                item(.quickTimeMetadataSoftware, "MotionSentry"),
                item(.quickTimeMetadataCreationDate, ISO8601DateFormatter().string(from: date))]
    }

    private static func sample(_ b: AVAudioPCMBuffer, at t: CMTime) -> CMSampleBuffer? {
        guard b.frameLength > 0, b.format.sampleRate > 0 else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(b.format.sampleRate)),
                                        presentationTimeStamp: t, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: b.format.formatDescription, sampleCount: CMItemCount(b.frameLength),
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                   sampleBufferOut: &out) == noErr, let out,
              CMSampleBufferSetDataBufferFromAudioBufferList(out, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                             flags: 0, bufferList: b.audioBufferList) == noErr else { return nil }
        return out
    }
}
