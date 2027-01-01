import AVFoundation
import Accelerate

/// Continuous sound-level metering, running alongside the camera.
///
/// Two jobs: report a live level so the operator can see how loud a scene is, and
/// act as a second trigger. A car door, breaking glass or a raised voice happens
/// before anything walks into frame, so a sharp transient wakes the vision pass
/// even when the picture has not changed at all.
///
/// Apple gives no calibrated SPL, only dBFS relative to full scale. The offset
/// below maps that onto an approximate dB SPL for iPhone-class mics; treat the
/// number as a good relative meter, not a certified sound-level reading.
/// `@unchecked Sendable` with a lock, because the lifecycle genuinely spans
/// threads: `start()` and `stop()` are called from the capture queue,
/// `finishStart()` runs on the main actor once the session is configured, and
/// `isRunning` is read from the capture queue on every frame.
final class AudioMonitor: @unchecked Sendable {

    private let engine = AVAudioEngine()
    private let lifecycle = NSLock()
    private var running = false

    /// dBFS -> approximate dB SPL. Apple's mics clip around 120 dB SPL.
    private let splOffset: Float = 120.0

    /// Rolling background level, so "loud" means loud *for this place*.
    ///
    /// Seeded from the first buffer rather than from a constant. Starting at a
    /// fixed 45 dB meant that anywhere genuinely louder than that — a road, a
    /// plant room, a busy shop — sat permanently above the transient margin, and
    /// because a transient deliberately suppresses learning, the estimate could
    /// never climb out of it. The trigger latched on, the Vision pass was woken on
    /// every single frame, and the battery went with it.
    private var ambient: Float?
    private let ambientAlpha: Float = 0.02
    /// Ambient still creeps during a sustained transient, far more slowly. Without
    /// this the suppression above is a trap: anything loud enough to trigger also
    /// prevents the estimate from ever catching up to it.
    private let ambientAlphaDuringTransient: Float = 0.0015

    private(set) var currentDB: Float = 0
    private(set) var peakDB: Float = 0
    /// Set true for a moment when a transient well above ambient lands.
    private(set) var transient = false
    private var transientUntil = Date.distantPast

    /// How far above the learned ambient level counts as an event.
    var transientMarginDB: Float = 14

    /// Every buffer, for a recording that wants the sound too. Set before `start`.
    var onBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    /// False when the system stopped the microphone underneath us, as it does when
    /// headphones connect or a call comes in.
    var alive: Bool { engine.isRunning }

    var isRunning: Bool { lifecycle.withLock { running } }
    /// A start is in flight. Without this the per-frame caller in
    /// DetectionEngine.runLayers queues a fresh attempt on every single frame
    /// while the first one is still waiting on the main actor.
    private var starting = false
    /// Don't retry instantly when there is genuinely no input to tap.
    private var nextAttempt = Date.distantPast

    /// Starts metering, or gives up quietly until the next attempt window.
    ///
    /// This used to `throw` and the two callers wrapped it in do/catch, which was
    /// worthless: `installTap` reports a bad format by raising an Objective-C
    /// exception, and a Swift `catch` cannot catch one. It aborts the process.
    /// Build 181 died exactly that way — SIGABRT out of
    /// AVAudioEngineGraph::InstallTapOnNode, 79 seconds after launch, on the
    /// capture queue.
    ///
    /// The cause was an ordering bug. The audio session is owned by a MainActor
    /// coordinator, so `beginMetering()` could only be reached through a
    /// `Task { @MainActor }` — which is fire-and-forget. The next two lines then
    /// read `inputNode.outputFormat(forBus: 0)` and installed a tap immediately,
    /// on the capture queue, before that Task had run. Until the coordinator
    /// switches the category to `.playAndRecord` the session is on `.playback`,
    /// which has no input route at all, so the format came back with a sample
    /// rate and channel count of zero and `installTap` raised on it.
    ///
    /// So: wait for the session to actually be configured, then check the format
    /// before handing it to AVAudioEngine rather than finding out by crashing.
    func start() {
        let go: Bool = lifecycle.withLock {
            guard !running, !starting, Date() >= nextAttempt else { return false }
            starting = true
            return true
        }
        guard go else { return }
        Task { @MainActor in
            // The session is owned centrally; configuring it here used to clobber
            // the intercom's voice-chat mode and vice versa. This now completes
            // before anything looks at the input node.
            AudioSessionCoordinator.shared.beginMetering()
            self.finishStart()
        }
    }

    /// Runs only once the session is configured for recording.
    private func finishStart() {
        let proceed: Bool = lifecycle.withLock {
            guard starting else { return false }   // a stop() landed first
            starting = false
            return !running
        }
        guard proceed else { return }

        let session = AVAudioSession.sharedInstance()
        guard session.isInputAvailable else {
            // No microphone route — another app may hold it exclusively, or
            // there is no input on this device. Try again shortly.
            lifecycle.withLock { nextAttempt = Date().addingTimeInterval(2) }
            EventLog.action("layer.audio.start.deferred", ["reason": "no input route"])
            return
        }

        let input = engine.inputNode
        var format = input.outputFormat(forBus: 0)
        if !AudioMonitor.usable(format) {
            // Fall back to what the hardware says it has; outputFormat can still
            // report nothing for a moment after the route changes.
            format = input.inputFormat(forBus: 0)
        }
        guard AudioMonitor.usable(format) else {
            // This is the exact condition that used to abort the process.
            lifecycle.withLock { nextAttempt = Date().addingTimeInterval(2) }
            EventLog.action("layer.audio.start.deferred",
                            ["reason": "input format not ready",
                             "sampleRate": format.sampleRate,
                             "channels": format.channelCount])
            return
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, when in
            self?.process(buffer)
            // The audio layers see the same buffers from the same single tap.
            // Each layer opening its own tap on the input node is not allowed by
            // AVAudioEngine anyway, and would fight this one for the session.
            LayerRegistry.shared.runAudio(buffer: buffer, at: when)
            self?.onBuffer?(buffer, when)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // This one IS a Swift error, so it really is catchable.
            input.removeTap(onBus: 0)
            lifecycle.withLock { nextAttempt = Date().addingTimeInterval(2) }
            EventLog.error(error, name: "layer.audio.engineStart")
            return
        }
        lifecycle.withLock { running = true }
    }

    /// AVAudioEngine raises rather than returning an error when either of these
    /// is zero, so they have to be checked before the tap goes on.
    private static func usable(_ f: AVAudioFormat) -> Bool {
        f.sampleRate > 0 && f.channelCount > 0
    }

    func stop() {
        // Cancel a start that has not landed yet, so it cannot install a tap
        // after the caller asked for the microphone to be released.
        let wasRunning: Bool = lifecycle.withLock {
            starting = false
            return running
        }
        // Guard after that. Releasing the shared audio session on a stop() that
        // was a no-op could tear metering out from under whatever still had it.
        guard wasRunning else { return }
        Task { @MainActor in AudioSessionCoordinator.shared.endMetering() }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lifecycle.withLock { running = false }
        transient = false
        // Relearn on the next start: the device may have been moved somewhere
        // with a completely different noise floor.
        ambient = nil
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = vDSP_Length(buffer.frameLength)
        guard n > 0 else { return }

        var rms: Float = 0
        vDSP_rmsqv(ch, 1, &rms, n)
        var peak: Float = 0
        vDSP_maxmgv(ch, 1, &peak, n)

        let dbfs = 20 * log10(max(rms, 1e-7))
        let peakfs = 20 * log10(max(peak, 1e-7))
        let spl = max(0, dbfs + splOffset)
        let peakSPL = max(0, peakfs + splOffset)

        currentDB = spl
        peakDB = peakSPL

        guard let current = ambient else {
            ambient = spl
            return
        }

        if spl > current + transientMarginDB {
            transientUntil = Date().addingTimeInterval(1.5)
            // The spike must not drag the estimate up at the normal rate, but it
            // cannot be allowed to freeze it either.
            ambient = current + (spl - current) * ambientAlphaDuringTransient
        } else {
            ambient = current + (spl - current) * ambientAlpha
        }
        transient = Date() < transientUntil
    }

    var ambientDB: Float { ambient ?? 0 }
}
