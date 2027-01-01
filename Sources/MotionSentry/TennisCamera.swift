import AVFoundation
import UIKit

/// Tennis mode's own camera. It sets everything itself and shares nothing with
/// the security camera, which is why leaving tennis finds the security side
/// exactly as it was.
///
/// Every picture goes to `onFrame` for recording. A thinned-out copy goes to
/// `onLook`, on another queue, so slow thinking never costs the recording a frame.
final class TennisCamera: NSObject, ObservableObject {
    @Published private(set) var live = false
    @Published private(set) var problem: String?
    @Published private(set) var wide = false
    /// For the record: "1080p at 60, 1x lens, shutter 1/1000".
    @Published private(set) var summary = ""

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "tennis.session")
    private let frames = DispatchQueue(label: "tennis.frames", qos: .userInteractive)
    private let brain = DispatchQueue(label: "tennis.brain", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()

    /// Set these before `start`.
    var onFrame: ((CMSampleBuffer) -> Void)?
    var onLook: ((CVPixelBuffer, CMTime) -> Void)?
    /// True when the camera was taken away, false when it's back.
    var onInterrupted: ((Bool, String?) -> Void)?
    /// The phone was turned while the picture was being held one way up.
    var onTurned: (() -> Void)?

    private let lock = NSLock()
    private var _lookEvery = 0.030, _lastLook = -1.0, _busy = false, _dark = false
    private var _settings = Chosen()

    /// What the camera settled on.
    struct Chosen: Codable, Equatable {
        var width = 0, height = 0, fps = 0.0, lens = "1x", shutter = 1000.0, device = ""
        var words: String { "\(min(width, height))p at \(Int(fps.rounded())), \(lens) lens, shutter 1/\(Int(shutter))" }
    }
    var chosen: Chosen { lock.withLock { _settings } }
    /// Seconds between the pictures handed to `onLook`.
    var lookEvery: Double { get { lock.withLock { _lookEvery } } set { lock.withLock { _lookEvery = newValue } } }

    // Session queue only.
    private var device: AVCaptureDevice?
    private var shutter = ShutterRule()
    private var timer: DispatchSourceTimer?
    private var pressure: NSKeyValueObservation?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var turnWatch: NSKeyValueObservation?, previewWatch: NSKeyValueObservation?
    private var angle: CGFloat = 0, held = false, turnedWhileHeld = false
    private var wanted = false
    private var observers: [NSObjectProtocol] = []

    weak var previewLayer: AVCaptureVideoPreviewLayer? {
        didSet { queue.async { [weak self] in self?.watchRotation() } }
    }

    private static func lens(_ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? {
        AVCaptureDevice.default(type, for: .video, position: .back)
    }
    /// A wide lens that films as well as the normal one. An older phone's wide
    /// lens may only manage 30, and the ball matters more than the extra room.
    static let hasWide: Bool = {
        guard let w = lens(.builtInUltraWideCamera), let n = lens(.builtInWideAngleCamera),
              let a = bestFormat(w), let b = bestFormat(n) else { return false }
        return min(a.1.fps, 60) >= min(b.1.fps, 60) && a.1.width >= b.1.width
    }()
    /// The best tennis mode can do here at all.
    var canGoWide: Bool { TennisCamera.hasWide && !wide }

    private static func bestFormat(_ cam: AVCaptureDevice) -> (AVCaptureDevice.Format, CameraMode)? {
        let usable: [(AVCaptureDevice.Format, CameraMode)] = cam.formats.compactMap { f in
            let kind = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard kind == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || kind == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            // Anything that isn't a wide video shape is for stills.
            guard Double(d.width) / Double(max(1, d.height)) > 1.6 else { return nil }
            return (f, CameraMode(width: Int(d.width), height: Int(d.height),
                                  fps: f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0,
                                  binned: f.isVideoBinned,
                                  fullRange: kind == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        }
        return CameraPick.best(usable.map(\.1)).map { usable[$0] }
    }

    // MARK: Starting and stopping

    func start(wide: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.wanted = true
            self.watchSession()
            self.attach(wide: wide)
            guard !self.session.inputs.isEmpty else { return }
            self.session.startRunning()
            self.finishStarting()
        }
    }

    private func finishStarting() {
        let on = session.isRunning
        DispatchQueue.main.async { self.live = on; if on { self.problem = nil } }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.adjustShutter() }
        t.resume()
        timer = t
    }

    /// Lets go of the camera and puts it back the way Apple hands it out, so
    /// whoever opens it next finds nothing of tennis left on it.
    func stop(then done: @escaping () -> Void = {}) {
        queue.async { [weak self] in
            guard let self else { DispatchQueue.main.async(execute: done); return }
            self.wanted = false
            self.timer?.cancel(); self.timer = nil
            self.turnWatch = nil; self.previewWatch = nil; self.coordinator = nil; self.pressure = nil
            self.observers.forEach(NotificationCenter.default.removeObserver); self.observers = []
            if self.session.isRunning { self.session.stopRunning() }
            self.release(self.device)
            self.session.beginConfiguration()
            self.session.inputs.forEach(self.session.removeInput)
            self.session.outputs.forEach(self.session.removeOutput)
            self.session.commitConfiguration()
            self.device = nil
            self.held = false
            DispatchQueue.main.async { self.live = false; self.wide = false; done() }
        }
    }

    private func release(_ cam: AVCaptureDevice?) {
        guard let cam, (try? cam.lockForConfiguration()) != nil else { return }
        cam.activeMaxExposureDuration = .invalid
        cam.activeVideoMinFrameDuration = .invalid
        cam.activeVideoMaxFrameDuration = .invalid
        if cam.isAutoFocusRangeRestrictionSupported { cam.autoFocusRangeRestriction = .none }
        if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
        if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
        cam.automaticallyAdjustsVideoHDREnabled = true
        cam.unlockForConfiguration()
    }

    /// Opens one lens and sets all of it: size, speed, focus and shutter.
    private func attach(wide wantWide: Bool) {
        let useWide = wantWide && TennisCamera.hasWide
        let cam = (useWide ? TennisCamera.lens(.builtInUltraWideCamera) : nil)
            ?? TennisCamera.lens(.builtInWideAngleCamera)
            ?? AVCaptureDevice.default(for: .video)
        guard let cam, let input = try? AVCaptureDeviceInput(device: cam) else {
            fail("No camera could be opened on this device.")
            return
        }
        let old = device
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.inputs.forEach(session.removeInput)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            fail("The camera is in use by another app. Close it and try again.")
            return
        }
        session.addInput(input)
        session.sessionPreset = .inputPriority
        if !session.outputs.contains(output) {
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.setSampleBufferDelegate(self, queue: frames)
            if session.canAddOutput(output) { session.addOutput(output) }
        }
        if old !== cam { release(old) }
        device = cam
        shutter = ShutterRule()

        var picked = Chosen()
        picked.lens = useWide ? "wide" : "1x"
        picked.device = UIDevice.current.model + " " + TennisCamera.modelCode
        do {
            try cam.lockForConfiguration()
            if let (format, mode) = TennisCamera.bestFormat(cam) {
                cam.activeFormat = format
                picked.width = mode.width; picked.height = mode.height
                picked.fps = min(60, mode.fps)
                setRate(picked.fps, on: cam)
            }
            if cam.activeFormat.isVideoHDRSupported {
                cam.automaticallyAdjustsVideoHDREnabled = false
                cam.isVideoHDREnabled = false          // two exposures a picture smears a ball
            }
            if cam.isSmoothAutoFocusSupported { cam.isSmoothAutoFocusEnabled = false }
            if cam.isAutoFocusRangeRestrictionSupported { cam.autoFocusRangeRestriction = .far }
            if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
            if cam.isLowLightBoostSupported { cam.automaticallyEnablesLowLightBoostWhenAvailable = false }
            cam.videoZoomFactor = cam.minAvailableVideoZoomFactor
            setShutter(on: cam)
            cam.unlockForConfiguration()
        } catch {
            EventLog.error(error, name: "tennis.camera.settings")
        }
        picked.shutter = shutter.speed
        session.commitConfiguration()
        if let c = output.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        lock.withLock { _settings = picked; _lastLook = -1 }
        pressure = cam.observe(\.systemPressureState, options: [.new]) { [weak self] cam, _ in
            let level = cam.systemPressureState.level
            self?.queue.async { self?.ease(level) }
        }
        watchRotation()
        publish()
        DispatchQueue.main.async { self.wide = useWide }
        EventLog.action("tennis.camera", ["size": "\(picked.width)x\(picked.height)", "fps": picked.fps, "lens": picked.lens,
                                          "shutter": picked.shutter, "focus": "far, continuous", "device": picked.device])
    }

    private func fail(_ words: String) {
        EventLog.action("tennis.camera.failed", ["why": words])
        DispatchQueue.main.async { self.problem = words; self.live = false }
    }

    /// Swap lenses. A short blink in the picture, so never while filming a clip.
    func useWide(_ on: Bool) {
        queue.async { [weak self] in
            guard let self, self.wanted, !self.held else { return }
            self.attach(wide: on)
        }
    }

    // MARK: Light, heat and focus

    private func setRate(_ fps: Double, on cam: AVCaptureDevice) {
        guard let range = cam.activeFormat.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= fps && $0.maxFrameRate >= fps - 0.01 }) else { return }
        // Some cameras' 60 is really 59.94, and asking for a hair more than that crashes.
        let d = CMTimeMaximum(CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded()))), range.minFrameDuration)
        cam.activeVideoMinFrameDuration = d
        cam.activeVideoMaxFrameDuration = d
    }

    private func setShutter(on cam: AVCaptureDevice) {
        let f = cam.activeFormat
        let d = CMTime(seconds: 1 / shutter.speed, preferredTimescale: 1_000_000)
        cam.activeMaxExposureDuration = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(d, f.maxExposureDuration))
        if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
    }

    private func adjustShutter() {
        guard let cam = device, session.isRunning else { return }
        let change = shutter.look(iso: Double(cam.iso), maxISO: Double(cam.activeFormat.maxISO), offset: Double(cam.exposureTargetOffset))
        lock.withLock { _dark = shutter.tooDark }
        guard change, (try? cam.lockForConfiguration()) != nil else { return }
        setShutter(on: cam)
        cam.unlockForConfiguration()
        lock.withLock { _settings.shutter = shutter.speed }
        publish()
        EventLog.action("tennis.shutter", ["speed": shutter.speed, "iso": cam.iso])
    }

    /// As slow as the shutter goes and still not enough light.
    var tooDark: Bool { lock.withLock { _dark } }

    /// A hot phone gets 30 pictures a second instead of stopping altogether.
    private func ease(_ level: AVCaptureDevice.SystemPressureState.Level) {
        guard let cam = device, session.isRunning else { return }
        let hot = level == .critical || level == .shutdown || (level == .serious && !held)
        let best = TennisCamera.bestFormat(cam).map { min(60, $0.1.fps) } ?? 30
        let fps = hot ? min(30, best) : best
        guard fps != chosen.fps, !(held && !hot), (try? cam.lockForConfiguration()) != nil else { return }
        setRate(fps, on: cam)
        cam.unlockForConfiguration()
        lock.withLock { _settings.fps = fps }
        publish()
        EventLog.action("tennis.heat", ["level": level.rawValue, "fps": fps])
    }

    /// While filming, the picture stays the same way up and the focus stays put,
    /// so a ball flying past the lens can't make it hunt.
    func hold(_ on: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.held = on
            if let cam = self.device, (try? cam.lockForConfiguration()) != nil {
                if on { if cam.isFocusModeSupported(.locked) { cam.focusMode = .locked } }
                else if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
                cam.unlockForConfiguration()
            }
            if !on, self.turnedWhileHeld { self.turnedWhileHeld = false; self.turn(self.angle) }
        }
    }

    private func publish() {
        let words = chosen.words
        DispatchQueue.main.async { self.summary = words }
    }

    // MARK: Which way up

    private func watchRotation() {
        guard let cam = device else { return }
        let c = AVCaptureDevice.RotationCoordinator(device: cam, previewLayer: previewLayer)
        coordinator = c
        turn(c.videoRotationAngleForHorizonLevelCapture)
        let first = c.videoRotationAngleForHorizonLevelPreview
        DispatchQueue.main.async { self.turnPreview(first) }
        turnWatch = c.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, v in
            guard let a = v.newValue else { return }
            self?.queue.async { self?.turn(a) }
        }
        previewWatch = c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, v in
            guard let a = v.newValue else { return }
            DispatchQueue.main.async { self?.turnPreview(a) }
        }
    }

    private func turn(_ a: CGFloat) {
        let same = a == angle
        angle = a
        if held {
            if !same { turnedWhileHeld = true; DispatchQueue.main.async { self.onTurned?() } }
            return
        }
        if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
    }

    private func turnPreview(_ a: CGFloat) {
        if let c = previewLayer?.connection, c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
    }

    // MARK: Being interrupted

    private func watchSession() {
        observers.forEach(NotificationCenter.default.removeObserver)
        let c = NotificationCenter.default
        observers = [
            c.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] n in
                let code = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
                EventLog.action("tennis.camera.interrupted", ["reason": code])
                self?.live = false
                self?.onInterrupted?(true, "Another app or a call took the camera.")
            },
            c.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in self?.comeBack() },
            c.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] n in
                if let e = n.userInfo?[AVCaptureSessionErrorKey] as? NSError { EventLog.error(e, name: "tennis.camera.error") }
                self?.live = false
                self?.onInterrupted?(true, "The camera stopped.")
                self?.comeBack()
            }
        ]
    }

    func comeBack() {
        queue.async { [weak self] in
            guard let self, self.wanted else { return }
            if !self.session.isRunning { self.session.startRunning() }
            let on = self.session.isRunning
            DispatchQueue.main.async { self.live = on; if on { self.onInterrupted?(false, nil) } }
        }
    }

    /// The clock the pictures are stamped with, for lining the sound up.
    var clock: CMClock? { session.synchronizationClock }

    static let modelCode: String = {
        var s = utsname(); uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()
}

extension TennisCamera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        onFrame?(sample)
        guard let look = onLook, let picture = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample), t = time.seconds
        let go: Bool = lock.withLock {
            guard !_busy, t - _lastLook >= _lookEvery || t < _lastLook else { return false }
            _busy = true; _lastLook = t
            return true
        }
        guard go else { return }
        brain.async { [weak self] in
            autoreleasepool { look(picture, time) }
            self?.lock.withLock { self?._busy = false }
        }
    }
}
