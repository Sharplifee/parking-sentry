import AVFoundation
import Combine
import CoreMotion
import SwiftUI
import Vision

/// Runs tennis mode: borrows the camera from the security side, sets everything,
/// walks through the first setup, records, and hands it all back on the way out.
@MainActor
final class TennisSession: ObservableObject {
    enum Place: Equatable { case home, setup, live }

    @Published private(set) var place = Place.home
    @Published private(set) var kind = TennisClip.Kind.practice
    @Published private(set) var script = SetupScript()
    @Published private(set) var elapsed = 0.0
    @Published private(set) var recording = false
    /// Something worth knowing. Only ever a real problem.
    @Published var warning: String?
    @Published private(set) var saving = 0
    /// Security watching was on and is waiting for tennis to finish.
    @Published private(set) var watchingPaused = false
    @Published var tape = UserDefaults.standard.bool(forKey: "tennisTape") { didSet { UserDefaults.standard.set(tape, forKey: "tennisTape") } }

    let camera = TennisCamera()
    private let recorder = TennisRecorder()
    private let voice = CoachVoice()
    private let mic = AudioMonitor()
    private let motion = CMMotionManager()
    private var stillness = PhoneStillness()
    private var gravity = (x: -1.0, y: 0.0, z: 0.0)
    private let eye = SetupEye()
    private var lens = LensRule()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var trouble: AnyCancellable?
    private var open = false, onCall = false, inBackground = false
    private var lastSpace = Date.distantPast

    // The clip being filmed.
    private var openParts = 0
    private var whenClosed: [() -> Void] = []
    private var said: [TennisClip.Said] = []
    private var partStart = 0.0
    private var filmedWith = TennisCamera.Chosen()
    private var liveSince = Date.distantPast
    private var spaceRanOut = false

    static var setupDone: Bool {
        get { UserDefaults.standard.bool(forKey: "tennisSetupDone") }
        set { UserDefaults.standard.set(newValue, forKey: "tennisSetupDone") }
    }
    private static let scriptKey = "tennisSetupScript"
    private static var savedScript: SetupScript? {
        UserDefaults.standard.data(forKey: scriptKey).flatMap { try? JSONDecoder().decode(SetupScript.self, from: $0) }
    }
    /// Setup was started and not finished.
    static var setupHalfDone: Bool { savedScript.map { $0.stage != .height && $0.stage != .done } ?? false }

    init() {
        voice.onSpeak = { [weak self] w in
            guard let self, self.openParts > 0, self.recorder.seconds > 0 else { return }
            self.said.append(.init(at: self.partStart + self.recorder.seconds, words: w))
        }
        trouble = camera.$problem.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self] p in self?.warning = p }
        mic.onBuffer = { [recorder, camera] b, t in recorder.add(b, at: t, clock: camera.clock) }
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Coming and going

    /// Practice or Match was tapped. Everything from here is automatic.
    func choose(_ k: TennisClip.Kind, redoSetup: Bool = false) {
        EventLog.action("tennis.choose", ["mode": k.rawValue, "redoSetup": redoSetup])
        kind = k == .setup ? .practice : k
        let setup = k == .practice && (redoSetup || !TennisSession.setupDone)
        openUp {
            if setup { self.beginSetup(fresh: redoSetup) } else { self.beginLive() }
        }
    }

    private func openUp(_ then: @escaping () -> Void) {
        guard !open else { then(); return }
        open = true
        watchingPaused = DetectionEngine.shared?.isRunning ?? false
        UIApplication.shared.isIdleTimerDisabled = true
        PowerManager.shared.tennis = true
        LayerRegistry.shared.lend([])
        watchSystem()
        startMotion()
        let go = {
            UIApplication.shared.isIdleTimerDisabled = true   // parking may have switched it back
            self.mic.start()
            then()
        }
        if let e = DetectionEngine.shared { e.park(then: go) } else { go() }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Back to choosing Practice or Match, with the camera resting.
    func home() {
        finishLive()
        voice.hush()
        if place == .setup, script.stage != .done { handle(.interrupted) }
        camera.onFrame = nil; camera.onLook = nil
        camera.stop()
        LayerRegistry.shared.lend([])
        LoudVolume.shared.restore()
        place = .home
        warning = nil
    }

    /// Leaves tennis and puts the security side back exactly as it was.
    func leave(then done: @escaping () -> Void = {}) {
        guard open else { done(); return }
        home()
        open = false
        timer?.invalidate(); timer = nil
        motion.stopDeviceMotionUpdates()
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        mic.stop()
        LayerRegistry.shared.giveBack()
        PowerManager.shared.tennis = false
        UIApplication.shared.isIdleTimerDisabled = RemoteControl.shared.stealth
        EventLog.action("tennis.leave")
        camera.stop {
            DetectionEngine.shared?.unpark()
            self.watchingPaused = false
            done()
        }
    }

    private func preflight(_ needed: Int64) {
        let p = PowerManager.shared
        let free = ClipRecorder.storageReport().free
        warning = Preflight.problem(freeBytes: free, battery: Double(p.batteryLevel), charging: p.charging,
                                    hot: p.thermal == .serious || p.thermal == .critical, needed: needed)
        EventLog.action("tennis.preflight", ["freeGB": Double(free) / 1e9, "battery": Double(p.batteryLevel), "charging": p.charging,
                                             "heat": p.thermal.rawValue, "warning": warning ?? "none"])
    }

    // MARK: Guided setup

    private func beginSetup(fresh: Bool) {
        place = .setup
        said = []
        lens = LensRule()
        let old = fresh ? nil : TennisSession.savedScript
        camera.lookEvery = 0.2
        camera.onFrame = { [recorder] s in recorder.add(s) }
        camera.onLook = { [eye] picture, _ in eye.look(picture) }
        Task {
            // Every permission is asked for now, while the phone is in hand, not
            // from across the court.
            _ = await AVCaptureDevice.requestAccess(for: .video)
            _ = await AVAudioApplication.requestRecordPermission()
            _ = await TennisClips.askForCameraRoll()
            if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
                warning = "Camera access is off for MotionSentry. Turn it on in Settings, then MotionSentry."
            } else { preflight(Preflight.setupBytes) }
            guard place == .setup else { return }
            // A clip still being put away comes first.
            while openParts > 0 || saving > 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard place == .setup else { return }
            camera.start()
            if let old, old.stage != .done, old.stage != .height {
                var s = old
                let secs = await TennisClips.secondsInParts(old.angle)
                s.restore(saved: secs)
                script = s
                EventLog.action("tennis.setup.resume", ["clip": old.angle.rawValue, "seconds": secs])
            } else {
                SetupAngle.allCases.forEach(TennisClips.dropParts)
                script = SetupScript()
                EventLog.action("tennis.setup.begin")
            }
            LoudVolume.shared.raise()
            voice.prepare([SetupScript.placing(script.angle), "5", "4", "3", "2", "1", "Good. Starting in 5.", "Halfway.", "10 seconds left.", "Setup done.",
                           SetupScript.placing(.behind), SetupScript.placing(.facing)] + FramingFix.allCases.map(\.spoken))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if self.place == .setup, self.warning == nil, LoudVolume.shared.tooQuiet {
                    self.warning = "Turn the volume all the way up so you can hear me from the court."
                }
            }
            if script.stage == .height { if PlayerHeight.saved != nil { handle(.heightDone) } } else { handle(.begin) }
        }
    }

    func heightChosen(_ inches: Int) {
        PlayerHeight.saved = inches
        EventLog.action("tennis.height", ["inches": inches])
        if place == .setup { handle(.heightDone) }
    }

    /// The buttons: Pause, Resume, Redo This Clip, Skip, Start Anyway.
    func press(_ e: SetupScript.Event) {
        voice.hush()
        EventLog.action("tennis.setup.button", ["button": "\(e)", "step": script.stage.rawValue, "clip": script.angle.rawValue])
        handle(e)
    }

    private var facts: SetupScript.Now {
        let t = now
        let pose = PhonePose.from(x: gravity.x, y: gravity.y, z: gravity.z, still: motion.isDeviceMotionActive ? stillness.still(at: t) : 10)
        let seen = eye.latest
        var fix = seen.map { Framing.check($0.body, phone: pose, light: $0.light, dark: camera.tooDark, angle: script.angle) } ?? .settle
        if !camera.live { fix = .settle }
        // The wide lens is about to fix this one, so don't send anyone walking.
        let hold = fix == .moveBack && camera.canGoWide
        return .init(fix: fix, still: pose.still, movedSinceAsked: stillness.moved || !motion.isDeviceMotionActive,
                     quiet: voice.quiet && !hold, partSeconds: recorder.seconds)
    }

    private func handle(_ e: SetupScript.Event) {
        let before = script
        var s = script
        let todo = s.handle(e, facts, at: now)
        if s != script { script = s }
        if before.stage != s.stage || before.angle != s.angle || before.saved != s.saved || before.paused != s.paused {
            UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: TennisSession.scriptKey)
            EventLog.action("tennis.setup.step", ["step": s.stage.rawValue, "clip": s.angle.rawValue, "saved": s.saved, "paused": s.paused])
        }
        if before.fix != s.fix { EventLog.action("tennis.setup.framing", ["fix": s.fix?.rawValue ?? "good", "clip": s.angle.rawValue]) }
        todo.forEach(perform)
    }

    private func perform(_ d: SetupScript.Do) {
        switch d {
        case .say(let w):
            voice.say(w)
        case .forgetMove:
            stillness.forgetMove()
        case .startPart(let angle, let id, let limit):
            if limit >= SetupScript.clipSeconds { said = [] }
            partStart = SetupScript.clipSeconds - limit
            filmedWith = camera.chosen
            eye.resting = true
            camera.hold(true)
            openParts += 1
            recorder.start(.init(url: TennisClips.newPart(angle), limit: limit, fps: filmedWith.fps, best: true,
                                 title: angle.title, withSound: mic.isRunning && mic.alive) { [weak self] seconds in
                self?.partClosed { $0.handle(.partEnded(id, seconds)) }
            })
        case .stopPart:
            recorder.stop()
            camera.hold(false)
            eye.resting = false
        case .throwAway(let angle):
            said = []
            afterClosing { TennisClips.dropParts(angle) }
        case .finish(let angle):
            camera.hold(false)
            eye.resting = false
            var clip = TennisClip(kind: .setup, angle: angle, date: Date(), heightInches: PlayerHeight.saved, files: [], seconds: 0,
                                  camera: filmedWith, tape: tape, said: said)
            said = []
            saving += 1
            afterClosing {
                // Moved out of the way at once, so a redo can't mix with them.
                let parts = TennisClips.parts(angle)
                let task = UIApplication.shared.beginBackgroundTask()
                Task {
                    clip.seconds = await TennisClips.secondsInParts(angle)
                    await TennisClips.shared.finish(clip, parts: parts.filter { FileManager.default.fileExists(atPath: $0.path) })
                    self.saving -= 1
                    UIApplication.shared.endBackgroundTask(task)
                }
            }
        case .finished:
            TennisSession.setupDone = true
            UserDefaults.standard.removeObject(forKey: TennisSession.scriptKey)
            EventLog.action("tennis.setup.done", ["filmed": script.filmed.map(\.rawValue).joined(separator: ","), "skipped": script.skipped.map(\.rawValue).joined(separator: ",")])
        }
    }

    private func partClosed(_ tell: (TennisSession) -> Void) {
        openParts = max(0, openParts - 1)
        tell(self)
        guard openParts == 0 else { return }
        let jobs = whenClosed
        whenClosed = []
        jobs.forEach { $0() }
    }
    private func afterClosing(_ job: @escaping () -> Void) {
        if openParts == 0 { job() } else { whenClosed.append(job) }
    }

    /// Setup is done: straight to hitting.
    func startHitting() { home(); choose(.practice) }

    // MARK: Practice and match

    private func beginLive() {
        place = .live
        elapsed = 0; recording = false; spaceRanOut = false
        liveSince = Date()
        lens = LensRule()
        preflight(Preflight.liveBytes)
        let registry = LayerRegistry.shared
        SportPlayers.shared.reset()
        SportCourt.shared.reset()
        registry.lend(registry.sportIDs)
        EventLog.action("tennis.live.begin", ["mode": kind.rawValue, "layers": registry.sportIDs.joined(separator: ",")])
        camera.lookEvery = 0.030
        camera.onFrame = { [recorder] s in recorder.add(s) }
        camera.onLook = { [eye] picture, time in eye.play(picture, time) }
        camera.onTurned = { [weak self] in
            guard let self, self.place == .live, self.recording else { return }
            // Turned on its side partway: start a new file the right way up.
            self.finishLive()
        }
        camera.start()
    }

    private func startLiveFile() {
        recording = true
        filmedWith = camera.chosen
        said = []
        partStart = 0
        camera.hold(true)
        openParts += 1
        let started = Date(), k = kind, with = filmedWith
        let url = TennisClips.partsFolder.appendingPathComponent("live-\(k.rawValue)-\(Int(started.timeIntervalSince1970 * 1000)).mov")
        recorder.start(.init(url: url, limit: nil, fps: with.fps, best: false, title: k == .match ? "Match" : "Practice",
                             withSound: mic.isRunning && mic.alive) { [weak self] seconds in
            guard let self else { return }
            self.recording = false
            self.camera.hold(false)
            self.partClosed { _ in }
            guard seconds > 1 else { try? FileManager.default.removeItem(at: url); return }
            let clip = TennisClip(kind: k, angle: nil, date: started, heightInches: PlayerHeight.saved, files: [], seconds: seconds, camera: with)
            let task = UIApplication.shared.beginBackgroundTask()
            Task {
                await TennisClips.shared.finish(clip, parts: [url])
                UIApplication.shared.endBackgroundTask(task)
            }
        })
    }

    private func finishLive() {
        guard recording else { return }
        recorder.stop()
        recording = false
        camera.hold(false)
    }

    /// Recordings a closed app left behind are filed the next time tennis opens.
    static func recoverLive() {
        let left = ((try? FileManager.default.contentsOfDirectory(at: TennisClips.partsFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("live-") }
        for u in left {
            let bits = u.deletingPathExtension().lastPathComponent.split(separator: "-")
            guard bits.count == 3, let k = TennisClip.Kind(rawValue: String(bits[1])), let ms = Double(bits[2]) else { continue }
            TennisRecorder.measure(u) { s in
                Task { @MainActor in
                    guard s > 1 else { try? FileManager.default.removeItem(at: u); return }
                    EventLog.action("tennis.recovered", ["file": u.lastPathComponent, "seconds": s])
                    await TennisClips.shared.finish(TennisClip(kind: k, angle: nil, date: Date(timeIntervalSince1970: ms / 1000), heightInches: PlayerHeight.saved,
                                                               files: [], seconds: s, camera: .init()), parts: [u])
                }
            }
        }
    }

    // MARK: Ten times a second

    private func tick() {
        // The system stops the microphone when headphones connect or a call ends.
        if open, mic.isRunning, !mic.alive, !onCall, !inBackground { mic.stop(); mic.start() }
        switch place {
        case .home: break
        case .setup:
            if script.paused, script.pausedByItself, camera.live, !onCall, !inBackground { handle(.resume) }
            let searching = script.stage == .check && !script.paused
            if searching, TennisCamera.hasWide, lens.look(eye.latest?.body, at: now) { camera.useWide(lens.wide); eye.forget() }
            handle(.tick)
            show(script.elapsed(facts))
        case .live:
            guard camera.live, !inBackground else { return }
            let t = now, waited = Date().timeIntervalSince(liveSince)
            if !recording, !spaceRanOut, openParts == 0, stillness.still(at: t) > 1.5 || waited > 10 || !motion.isDeviceMotionActive { startLiveFile() }
            show(recording ? recorder.seconds : 0)
            // Only while settling in. Later on, someone filling the picture is
            // walking over to pick the phone up.
            if !recording, TennisCamera.hasWide, lens.look(eye.biggest, at: t) { camera.useWide(lens.wide) }
            if Date().timeIntervalSince(lastSpace) > 10 {
                lastSpace = Date()
                let free = ClipRecorder.storageReport().free
                if recording, free > 0, free < Preflight.stopBytes {
                    spaceRanOut = true
                    finishLive()
                    warning = "This device is nearly full, so recording stopped. Tracking is still going."
                    EventLog.action("tennis.space.stop", ["freeGB": Double(free) / 1e9])
                }
            }
        }
    }

    /// Whole seconds only, so the screen isn't redrawn ten times for nothing.
    private func show(_ s: Double) { if Int(s) != Int(elapsed) || (s == 0) != (elapsed == 0) { elapsed = s } }

    // MARK: Calls, other apps and motion

    private func interrupted(_ why: String) {
        EventLog.action("tennis.interrupted", ["why": why, "place": "\(place)"])
        if place == .setup { voice.hush(); handle(.interrupted) }
        if place == .live { finishLive() }
    }

    private func watchSystem() {
        camera.onInterrupted = { [weak self] gone, why in if gone { self?.interrupted(why ?? "camera") } }
        let c = NotificationCenter.default
        func on(_ n: Notification.Name, _ f: @escaping @MainActor (Notification) -> Void) {
            observers.append(c.addObserver(forName: n, object: nil, queue: .main) { note in MainActor.assumeIsolated { f(note) } })
        }
        on(AVAudioSession.interruptionNotification) { [weak self] n in
            guard let self, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            self.onCall = raw == AVAudioSession.InterruptionType.began.rawValue
            if self.onCall { self.interrupted("call or other sound") }
        }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            guard let self else { return }
            self.inBackground = true
            let task = UIApplication.shared.beginBackgroundTask()
            self.interrupted("left the app")
            LoudVolume.shared.restore()      // full volume is for the court, not the next app
            self.afterClosing { UIApplication.shared.endBackgroundTask(task) }
        }
        on(UIApplication.didBecomeActiveNotification) { [weak self] _ in
            guard let self else { return }
            self.inBackground = false
            self.onCall = false
            self.liveSince = Date()
            UIApplication.shared.isIdleTimerDisabled = true
            if self.place != .home { self.camera.comeBack() }
            if self.place == .setup, self.script.stage != .done { LoudVolume.shared.raise() }
        }
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.05
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let m else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let a = m.userAcceleration, r = m.rotationRate
                self.gravity = (m.gravity.x, m.gravity.y, m.gravity.z)
                self.stillness.feed(shake: (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot(),
                                    turn: (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot(), at: self.now)
            }
        }
    }
}

/// Looks at the pictures, on the camera's thinking queue.
private final class SetupEye: @unchecked Sendable {
    struct Seen { var body: BodyInView?, light: Double }
    private let lock = NSLock()
    private var _seen: Seen?, _at = Date.distantPast, _big: BodyInView?, _resting = false
    private var frame = 0   // thinking queue only

    /// Nil when nothing recent has been seen.
    var latest: Seen? { lock.withLock { Date().timeIntervalSince(_at) < 1.5 ? _seen : nil } }
    /// The nearest player while playing.
    var biggest: BodyInView? { lock.withLock { _big } }
    /// Filming a clip: nothing needs looking at, and the recording comes first.
    var resting: Bool { get { lock.withLock { _resting } } set { lock.withLock { _resting = newValue } } }
    func forget() { lock.withLock { _seen = nil; _at = .distantPast } }

    func look(_ picture: CVPixelBuffer) {
        guard !resting else { return }
        let request = VNDetectHumanBodyPoseRequest()
        try? VNImageRequestHandler(cvPixelBuffer: picture, orientation: .up).perform([request])
        let bodies = (request.results ?? []).compactMap(SetupEye.body)
        let s = Seen(body: bodies.max { $0.height < $1.height }, light: SetupEye.light(picture))
        lock.withLock { _seen = s; _at = Date() }
    }

    /// Everything sport mode does, on one picture.
    func play(_ picture: CVPixelBuffer, _ time: CMTime) {
        frame += 1
        let handler = VNImageRequestHandler(cvPixelBuffer: picture, orientation: .up)
        let ctx = FrameContext(pixelBuffer: picture, orientation: .up, handler: handler, shared: SharedFrameVision(handler: handler),
                               depth: nil, frameIndex: frame, timestamp: time,
                               width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture),
                               subjects: [], tracks: [], drawsSubjectOverlays: false)
        LayerRegistry.shared.runVideo(ctx)
        if let p = SportPlayers.shared.already(ctx) {
            let b = p.max { $0.box.height < $1.box.height }.map {
                BodyInView(left: $0.box.minX, right: $0.box.maxX, bottom: $0.box.minY, top: $0.box.maxY)
            }
            lock.withLock { _big = b }
        }
    }

    /// Joints to a box. Feet or a head that's out of the picture is worked out
    /// from the knees or the neck, so a body cut off reads as cut off.
    private static func body(_ o: VNHumanBodyPoseObservation) -> BodyInView? {
        guard let all = try? o.recognizedPoints(.all) else { return nil }
        let p = all.filter { $0.value.confidence > 0.3 }.mapValues(\.location)
        guard p.count >= 6 else { return nil }
        let xs = p.values.map(\.x), ys = p.values.map(\.y)
        var b = BodyInView(left: xs.min()!, right: xs.max()!, bottom: ys.min()!, top: ys.max()!)
        let h = b.height
        guard h > 0.03 else { return nil }
        let head: [VNHumanBodyPoseObservation.JointName] = [.nose, .leftEye, .rightEye, .leftEar, .rightEar]
        b.headSeen = head.contains { p[$0] != nil } || p[.neck] != nil
        b.feetSeen = p[.leftAnkle] != nil || p[.rightAnkle] != nil
        b.top += head.contains { p[$0] != nil } ? h * 0.07 : h * 0.18
        if b.feetSeen { b.bottom -= h * 0.04 }
        else if let k = [p[.leftKnee], p[.rightKnee]].compactMap({ $0?.y }).min() {
            b.bottom = k - h * 0.35
            b.feetSeen = b.bottom > 0.04
        }
        return b
    }

    /// Average brightness, 0 to 1, from a sprinkling of pixels.
    private static func light(_ pb: CVPixelBuffer) -> Double {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return 0.5 }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return 0.5 }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        var sum = 0, n = 0
        for y in stride(from: 0, to: h, by: 24) { for x in stride(from: 0, to: w, by: 24) { sum += Int(base[y * row + x]); n += 1 } }
        return n > 0 ? Double(sum) / Double(n) / 255 : 0.5
    }
}
