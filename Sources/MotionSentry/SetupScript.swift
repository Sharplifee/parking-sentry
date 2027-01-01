import Foundation

/// The guided first setup, step by step, with no camera or speaker in it: things
/// that happen go in, things to do come out. It's saved after every step, so an
/// interruption or a closed app picks up at the same clip.
struct SetupScript: Codable, Equatable {
    static let clipSeconds = 120.0
    static let stuckAfter = 20.0

    enum Stage: String, Codable { case height, place, check, count, record, done }

    /// What's true right now, as far as the camera and sensors can tell.
    struct Now {
        var fix: FramingFix?
        var still = 0.0
        var movedSinceAsked = false
        /// The last spoken line has finished.
        var quiet = true
        /// Seconds the current part has on disk so far.
        var partSeconds = 0.0
    }

    enum Event: Equatable { case begin, heightDone, tick, pause, resume, redo, skip, startAnyway, interrupted, partEnded(Int, Double) }

    enum Do: Equatable {
        case say(String)
        case startPart(SetupAngle, Int, limit: Double)
        case stopPart
        case throwAway(SetupAngle)
        case finish(SetupAngle)
        case forgetMove
        case finished
    }

    private(set) var stage = Stage.height
    private(set) var angle = SetupAngle.behind
    private(set) var paused = false
    /// It paused itself, so it can carry on by itself.
    private(set) var pausedByItself = false
    /// Seconds of the current clip already safely saved.
    private(set) var saved = 0.0
    private(set) var counted = 5
    private(set) var canStartAnyway = false
    private(set) var fix: FramingFix?
    private(set) var skipped: [SetupAngle] = []
    /// Clips that have something recorded.
    private(set) var filmed: [SetupAngle] = []

    private var began = 0.0, stageAt = 0.0, goodSince: Double?, spokenFix: FramingFix?, spokenAt = -100.0, fixSince = 0.0
    private var halfway = false, tenLeft = false, recording = false
    /// Parts still being written. A late one from a clip that was redone isn't in here, so it can't count.
    private var part = 0, open: Set<Int> = []

    enum CodingKeys: String, CodingKey { case stage, angle, saved, skipped, filmed }

    /// Seconds of this clip recorded, counting what's being written now.
    func elapsed(_ now: Now) -> Double { min(SetupScript.clipSeconds, saved + (recording ? now.partSeconds : 0)) }
    var isRecording: Bool { recording }

    static func placing(_ a: SetupAngle) -> String {
        a == .behind ? "Place the phone behind you, off to one side, so it sees you, the floor and the wall."
            : "Now move the phone near the wall, off to the side and out of the ball's path, facing you."
    }

    /// Back from a closed app. What was recorded before counts.
    mutating func restore(saved seconds: Double) {
        saved = min(SetupScript.clipSeconds, seconds)
        paused = false; recording = false
        if stage != .height, stage != .done { stage = .place }
        halfway = saved >= 60; tenLeft = saved >= 110
    }

    mutating func handle(_ e: Event, _ now: Now, at t: Double) -> [Do] {
        switch e {
        case .begin:
            if stage == .height { return [] }
            return enter(.place, t, ask: true)
        case .heightDone:
            return stage == .height ? enter(.place, t, ask: true) : []
        case .pause, .interrupted:
            guard !paused, stage != .done, stage != .height else { return [] }
            paused = true
            pausedByItself = e == .interrupted
            let was = recording
            recording = false
            return (was ? [.stopPart] : []) + (e == .pause ? [.say("Paused.")] : [])
        case .resume:
            guard paused else { return [] }
            paused = false; pausedByItself = false
            // The phone may have been picked up, so the picture is checked again.
            if stage == .place { return enter(.place, t, ask: true) }
            return [.say(saved > 0 ? "Picking up where we left off." : "Back to it.")] + enter(.check, t)
        case .redo:
            guard stage != .done, stage != .height else { return [] }
            paused = false
            let was = recording
            recording = false; saved = 0; halfway = false; tenLeft = false; open = []
            filmed.removeAll { $0 == angle }
            return (was ? [.stopPart] : []) + [.throwAway(angle)] + enter(.place, t, ask: true)
        case .skip:
            switch stage {
            case .height: return enter(.place, t, ask: true)
            case .done: return []
            // Skipping the placing or the check goes straight to filming, and
            // skipping the filming goes to the next clip.
            case .place: paused = false; return enter(.check, t)
            case .check, .count: paused = false; return record(t)
            case .record:
                paused = false
                let was = recording
                recording = false
                if !skipped.contains(angle) { skipped.append(angle) }
                return (was ? [.stopPart] : []) + next(t, kept: saved + (was ? now.partSeconds : 0) >= 1)
            }
        case .startAnyway:
            guard stage == .place || stage == .check, !paused else { return [] }
            return enter(.count, t)
        case .partEnded(let id, let s):
            guard open.remove(id) != nil else { return [] }
            saved = min(SetupScript.clipSeconds, saved + s)
            guard recording, id == part else { return [] }
            recording = false
            if saved >= SetupScript.clipSeconds - 0.25 { return next(t, kept: true) }
            // It stopped early by itself: carry on with the same clip.
            return [.say("Picking up where we left off.")] + enter(.check, t)
        case .tick:
            return paused ? [] : tick(now, t)
        }
    }

    private mutating func tick(_ now: Now, _ t: Double) -> [Do] {
        switch stage {
        case .height, .done: return []
        case .place:
            fix = nil
            if t - stageAt > SetupScript.stuckAfter { canStartAnyway = true }
            guard now.quiet, t - stageAt > 2, now.still >= 2 else { return [] }
            // The second clip needs the phone somewhere else first.
            if angle == .facing, saved == 0, !now.movedSinceAsked { return [] }
            return enter(.check, t)
        case .check:
            if now.fix != fix { fix = now.fix; fixSince = t }
            if t - stageAt > SetupScript.stuckAfter { canStartAnyway = true }
            guard open.isEmpty else { return [] }   // the last part is still being saved
            guard let f = fix else {
                if goodSince == nil { goodSince = t }
                return t - goodSince! >= 1.5 && now.quiet ? enter(.count, t) : []
            }
            goodSince = nil
            // Say a new problem once it has lasted a second, and repeat it now and then.
            let again = f == spokenFix ? t - spokenAt > 6 : t - fixSince >= 1 && t - spokenAt > 2
            guard again, now.quiet else { return [] }
            spokenFix = f; spokenAt = t
            return [.say(f.spoken)]
        case .count:
            // The first line takes a moment longer to say than a number.
            let left = 5 - max(0, Int(t - stageAt - 1.2))
            guard left < counted else { return [] }
            counted = left
            return left > 0 ? [.say("\(left)")] : record(t)
        case .record:
            guard recording else { return [] }
            let s = elapsed(now)
            if !halfway, s >= 60 { halfway = true; return [.say("Halfway.")] }
            if !tenLeft, s >= 110 { tenLeft = true; return [.say("10 seconds left.")] }
            return []
        }
    }

    private mutating func record(_ t: Double) -> [Do] {
        stage = .record; stageAt = t; recording = true; canStartAnyway = false; fix = nil
        part += 1; open.insert(part)
        return [.startPart(angle, part, limit: SetupScript.clipSeconds - saved)]
    }

    private mutating func enter(_ s: Stage, _ t: Double, ask: Bool = false) -> [Do] {
        stage = s; stageAt = t; canStartAnyway = false; goodSince = nil; spokenFix = nil; fixSince = t; spokenAt = -100; fix = nil
        switch s {
        case .place:
            return ask ? [.forgetMove, .say(SetupScript.placing(angle))] : []
        case .count:
            counted = 5
            return [.say("Good. Starting in 5.")]
        default: return []
        }
    }

    private mutating func next(_ t: Double, kept: Bool) -> [Do] {
        var out: [Do] = []
        if kept { if !filmed.contains(angle) { filmed.append(angle) }; out.append(.finish(angle)) } else { out.append(.throwAway(angle)) }
        saved = 0; halfway = false; tenLeft = false; open = []
        if let n = angle.next { angle = n; return out + enter(.place, t, ask: true) }
        stage = .done
        return out + [.say("Setup done."), .finished]
    }
}
