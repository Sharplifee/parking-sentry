import Foundation
// Checks everything tennis mode decides by itself, without a phone:
//   swiftc TennisRules.swift SetupScript.swift ../../scripts/tennis-test/main.swift -o /tmp/tt && /tmp/tt

var bad = 0, good = 0
func check(_ n: String, _ ok: Bool, _ extra: @autoclosure () -> String = "") {
    if ok { good += 1 } else { bad += 1; print("FAIL \(n) \(extra())") }
}

// MARK: Camera
func pick(_ m: [CameraMode]) -> CameraMode? { CameraPick.best(m).map { m[$0] } }
let m = { (w: Int, h: Int, f: Double) in CameraMode(width: w, height: h, fps: f) }
check("1080p60 over 4K and 240", pick([m(3840, 2160, 60), m(1280, 720, 60), m(1920, 1080, 30), m(1920, 1080, 60), m(1920, 1080, 240)]) == m(1920, 1080, 60))
check("a 240 mode will do", pick([m(1920, 1080, 30), m(1920, 1080, 240)]) == m(1920, 1080, 240))
check("old iPad stays at 1080p30", pick([m(1280, 720, 30), m(1920, 1080, 30)]) == m(1920, 1080, 30))
check("720p only", pick([m(640, 480, 60), m(1280, 720, 30)]) == m(1280, 720, 30))
check("4K only", pick([m(4032, 3024, 30), m(3840, 2160, 30)]) == m(3840, 2160, 30))
check("nothing", pick([]) == nil)

// MARK: Shutter, against a made-up camera that exposes like Apple's: lowest ISO
// it can, shutter as long as allowed.
func settle(light: Double, maxISO: Double = 3000) -> (speed: Double, changes: Int, dark: Bool) {
    var r = ShutterRule(); var changes = 0
    for _ in 0..<200 {
        let needed = 50 * r.speed / light           // ISO for a proper picture at the cap
        let iso = min(max(needed, 50), maxISO)
        if r.look(iso: iso, maxISO: maxISO, offset: min(0, log2(iso / needed))) { changes += 1 }
    }
    return (r.speed, changes, r.tooDark)
}
var last = 1e9
for l in [1000.0, 200, 60, 30, 15, 6, 3, 1, 0.3] {
    let s = settle(light: l)
    check("shutter slows as light goes (\(l))", s.speed <= last, "\(s)"); last = s.speed
    check("shutter settles (\(l))", s.changes <= 7, "\(s)")
}
check("daylight stays at 1/1000", settle(light: 1000).speed == 1000)
check("a dark room is called too dark", settle(light: 0.3).dark)
check("an indoor court isn't", !settle(light: 6).dark)
do { // clouds pass, and it speeds back up
    var r = ShutterRule()
    func run(_ light: Double) { for _ in 0..<100 { let n = 50 * r.speed / light, i = min(max(n, 50), 3000); _ = r.look(iso: i, maxISO: 3000, offset: min(0, log2(i / n))) } }
    run(4); let slow = r.speed; run(1000)
    check("shutter speeds back up", slow < 500 && r.speed == 1000, "\(slow) \(r.speed)")
}

// MARK: Framing
let person = BodyInView(left: 0.3, right: 0.42, bottom: 0.15, top: 0.65)
func fix(_ b: BodyInView?, _ p: PhonePose = PhonePose(), light: Double = 0.45, dark: Bool = false, _ a: SetupAngle = .behind) -> FramingFix? { Framing.check(b, phone: p, light: light, dark: dark, angle: a) }
func with(_ f: (inout BodyInView) -> Void) -> BodyInView { var b = person; f(&b); return b }
check("good picture", fix(person) == nil)
check("upright phone", fix(person, PhonePose(sideways: false)) == .sideways)
check("phone on its back", fix(person, PhonePose(flat: true)) == .standUp)
check("still being carried", fix(person, PhonePose(still: 0.2)) == .settle)
check("dark", fix(person, light: 0.05) == .dark)
check("nobody", fix(nil) == .nobody)
check("nobody, aimed at the sky", fix(nil, PhonePose(tilt: 50)) == .tiltDown)
check("nobody, aimed at the ground", fix(nil, PhonePose(tilt: -50)) == .tiltUp)
check("head cut", fix(with { $0.top = 0.99; $0.bottom = 0.5 }) == .tiltUp)
check("feet cut", fix(with { $0.bottom = 0; $0.feetSeen = false }) == .tiltDown)
check("fills the picture", fix(with { $0.bottom = 0.01; $0.top = 0.99 }) == .moveBack)
check("tiny", fix(with { $0.top = 0.25 }) == .moveCloser)
check("off the left", fix(with { $0.left = 0 }) == .turnLeft)
check("off the right", fix(with { $0.right = 1 }) == .turnRight)
check("leaning", fix(person, PhonePose(lean: 20)) == .straighten)
check("facing clip lets you stand taller", fix(with { $0.bottom = 0.08; $0.top = 0.87 }, PhonePose(), .facing) == nil)
check("every fix has words", FramingFix.allCases.allSatisfy { !$0.title.isEmpty && !$0.spoken.isEmpty && !$0.icon.isEmpty })

let up = PhonePose.from(x: 0, y: -1, z: 0, still: 5), side = PhonePose.from(x: -1, y: 0.02, z: 0, still: 5)
check("held upright", !up.sideways && !up.flat); check("held sideways", side.sideways && abs(side.tilt) < 1 && side.lean < 3)
check("flat on a table", PhonePose.from(x: 0, y: 0, z: -1, still: 5).flat)
check("aimed down", abs(PhonePose.from(x: 0.94, y: 0, z: -0.34, still: 5).tilt + 20) < 1)

// MARK: Phone moved and put down
do {
    var s = PhoneStillness(); var t = 0.0
    func run(_ secs: Double, shake: Double, turn: Double) { for _ in 0..<Int(secs * 20) { t += 0.05; s.feed(shake: shake, turn: turn, at: t) } }
    run(5, shake: 0.005, turn: 0.01); check("sitting still isn't moved", !s.moved && s.still(at: t) > 4)
    run(0.3, shake: 0.5, turn: 1); run(3, shake: 0.005, turn: 0.01); check("a knock isn't a move", !s.moved)
    run(4, shake: 0.2, turn: 0.8); check("carried", s.moved && s.still(at: t) == 0)
    run(2.5, shake: 0.01, turn: 0.02); check("put down", s.still(at: t) > 2)
    s.forgetMove(); check("forgotten", !s.moved)
}

// MARK: Lens
do {
    var l = LensRule(); var t = 0.0; var flips = 0
    func run(_ b: BodyInView?, _ secs: Double) { for _ in 0..<Int(secs * 5) { t += 0.2; if l.look(b, at: t) { flips += 1 } } }
    run(person, 10); check("normal lens stays", !l.wide)
    run(BodyInView(left: 0.3, right: 0.6, bottom: 0.0, top: 1.0), 3); check("too close goes wide", l.wide)
    run(BodyInView(left: 0.4, right: 0.5, bottom: 0.2, top: 0.7), 10); check("no flicking back", l.wide && flips == 1)
    run(BodyInView(left: 0.4, right: 0.5, bottom: 0.3, top: 0.5), 3); check("far away goes back", !l.wide)
}

// MARK: Before starting
check("all fine says nothing", Preflight.problem(freeBytes: 50_000_000_000, battery: 0.6, charging: false, hot: false, needed: Preflight.setupBytes) == nil)
check("battery unknown says nothing", Preflight.problem(freeBytes: 50_000_000_000, battery: -1, charging: false, hot: false, needed: Preflight.setupBytes) == nil)
check("low battery on charge is fine", Preflight.problem(freeBytes: 50_000_000_000, battery: 0.05, charging: true, hot: false, needed: 1) == nil)
check("low battery", Preflight.problem(freeBytes: 50_000_000_000, battery: 0.08, charging: false, hot: false, needed: 1)?.contains("8 percent") == true)
check("full phone", Preflight.problem(freeBytes: 400_000_000, battery: 1, charging: false, hot: false, needed: Preflight.setupBytes)?.contains("0.4 GB") == true)
check("height words", PlayerHeight.text(73) == "6 ft 1 in")

// MARK: Loudness
do {
    let rate = 22050.0
    // Speech-like: loud and quiet syllables with gaps.
    let x = (0..<Int(rate * 2)).map { i -> Float in let t = Double(i) / rate, e = [1.0, 0.25, 0, 0.4][Int(t * 6) % 4]; return Float(0.5 * e * (sin(2 * .pi * 180 * t) + 0.5 * sin(2 * .pi * 900 * t)) / 1.5) }
    let y = LoudSpeech.boost(x, rate: rate)
    func rms(_ v: [Float]) -> Double { (v.reduce(0) { $0 + Double($1) * Double($1) } / Double(v.count)).squareRoot() }
    let gained = 20 * log10(rms(y) / rms(x)), alone = 20 * log10(Double(0.98 / x.map(abs).max()!))
    print(String(format: "speech: %.1f dB louder, %.1f dB of it beyond simply turning it up", gained, gained - alone))
    check("louder", gained - alone > 3, "\(gained) \(alone)"); check("never clips", y.allSatisfy { abs($0) <= 0.98 }); check("same length", y.count == x.count)
    let w = LoudSpeech.wav(y, rate: 22050); check("sound file", w.count == 44 + y.count * 2)
    check("silence is safe", LoudSpeech.boost([0, 0, 0], rate: rate) == [0, 0, 0])
}

// MARK: The whole guided setup, played through
final class Player {
    var s: SetupScript, t = 0.0, now = SetupScript.Now(), said: [(Double, String)] = [], starts: [(SetupAngle, Int, Double)] = [], finished: [SetupAngle] = [], thrown: [SetupAngle] = [], done = false
    var partAt: Double?, partID = 0, limit = 0.0, quietAt = 0.0, disk: [SetupAngle: Double] = [:], late: [(Double, Int, Double)] = []
    init(_ s: SetupScript = SetupScript()) { self.s = s }
    func send(_ e: SetupScript.Event) {
        for d in s.handle(e, now, at: t) {
            switch d {
            case .say(let w): said.append((t, w)); quietAt = t + 0.4 + Double(w.count) / 15
            case .startPart(let a, let id, let l): starts.append((a, id, l)); partAt = t; partID = id; limit = l
            case .stopPart: close()
            case .throwAway(let a): thrown.append(a); disk[a] = 0; late = []
            case .finish(let a): finished.append(a)
            case .forgetMove: now.movedSinceAsked = false
            case .finished: done = true
            }
        }
    }
    func close() { guard let p = partAt else { return }; let l = min(limit, t - p); partAt = nil; disk[s.angle, default: 0] += l; late.append((t + 0.3, partID, l)) }
    func run(_ secs: Double, until: (() -> Bool)? = nil) {
        let end = t + secs
        while t < end {
            t += 0.1; now.quiet = t >= quietAt
            now.partSeconds = partAt.map { min(limit, t - $0) } ?? 0
            if let p = partAt, t - p >= limit { close() }
            for l in late where l.0 <= t { late.removeAll { $0.1 == l.1 }; send(.partEnded(l.1, l.2)) }
            send(.tick)
            if until?() == true { return }
        }
    }
    func put(down secs: Double = 3, moved: Bool = true) { now.movedSinceAsked = moved; now.still = secs; now.fix = nil }
    func lines(_ w: String) -> Int { said.filter { $0.1.contains(w) }.count }
}
do {
    let p = Player()
    p.send(.begin); check("asks height first", p.s.stage == .height && p.said.isEmpty)
    p.send(.heightDone)
    check("says where to put it", p.said.last?.1 == "Place the phone behind you, off to one side, so it sees you, the floor and the wall.")
    p.now.still = 0; p.run(10); check("waits for it to be put down", p.s.stage == .place)
    p.put(); p.now.fix = .tiltUp; p.run(4)
    check("talks through a fix", p.lines("Tilt the phone up") == 1, "\(p.said)")
    p.run(8); check("repeats it, not constantly", (2...3).contains(p.lines("Tilt the phone up")), "\(p.said)")
    check("no start anyway yet", !p.s.canStartAnyway); p.run(12); check("start anyway after 20 seconds", p.s.canStartAnyway && p.s.stage == .check)
    p.now.fix = nil; p.run(20) { p.s.isRecording }
    check("counts down out loud", ["4", "3", "2", "1"].allSatisfy { w in p.said.contains { $0.1 == w } } && p.lines("Starting in 5") == 1, "\(p.said)")
    let start = p.t
    p.run(140) { p.s.angle == .facing }
    check("two minutes exactly", abs((p.disk[.behind] ?? 0) - 120) < 0.01 && p.t - start < 121, "\(p.disk) \(p.t - start)")
    check("halfway at one minute", abs((p.said.first { $0.1 == "Halfway." }?.0 ?? 0) - start - 60) < 0.3)
    check("ten seconds left at 1:50", abs((p.said.first { $0.1 == "10 seconds left." }?.0 ?? 0) - start - 110) < 0.3)
    check("clip 1 kept", p.finished == [.behind])
    check("says where to put it next", p.said.last?.1.hasPrefix("Now move the phone near the wall") == true)
    p.now.still = 30; p.run(30); check("won't start clip 2 until it's moved", p.s.stage == .place)
    p.now.still = 0; p.run(5); p.put(); p.run(20) { p.s.isRecording }; check("clip 2 starts by itself", p.s.isRecording && p.s.angle == .facing)
    p.run(140) { p.done }
    check("says setup done", p.done && p.said.last?.1 == "Setup done." && p.finished == [.behind, .facing] && p.s.stage == .done)
}
func recording() -> Player { let p = Player(); p.send(.begin); p.send(.heightDone); p.put(); p.run(40) { p.s.isRecording }; return p }
do { // paused partway
    let p = recording(); p.run(70); p.send(.pause); p.run(30)
    check("pause keeps what's there", abs(p.s.saved - 70) < 0.3, "\(p.s.saved)")
    p.send(.resume); check("the picture is checked again", p.s.stage == .check)
    p.run(20) { p.s.isRecording }; check("only the rest is filmed", abs(p.starts.last!.2 - 50) < 0.3, "\(p.starts)")
    p.run(80) { p.s.angle == .facing }; check("parts add to two minutes", abs(p.disk[.behind]! - 120) < 0.01, "\(p.disk)")
    check("halfway said once", p.lines("Halfway") == 1)
}
do { // paused and resumed before the file has closed
    let p = recording(); p.run(30); p.send(.pause); p.send(.resume); p.run(20) { p.s.isRecording }
    check("a quick resume still counts the first part", abs(p.starts.last!.2 - 90) < 0.3, "\(p.starts)")
}
do { // a call comes in
    let p = recording(); p.run(40); p.send(.interrupted); p.run(5); check("interrupted", p.s.pausedByItself && abs(p.s.saved - 40) < 0.3)
    p.send(.resume); p.run(20) { p.s.isRecording }; check("same clip", p.s.angle == .behind && abs(p.starts.last!.2 - 80) < 0.3)
}
do { // the app is closed mid-clip, and opened again
    let p = recording(); p.run(140) { p.s.angle == .facing }; p.now.still = 0; p.run(5); p.put(); p.run(20) { p.s.isRecording }; p.run(25)
    var back = try! JSONDecoder().decode(SetupScript.self, from: JSONEncoder().encode(p.s)); back.restore(saved: 24)
    let q = Player(back); q.now.still = 9; q.send(.begin)
    check("back at clip 2", q.s.angle == .facing && q.s.saved == 24 && q.s.filmed == [.behind]); q.run(40) { q.s.isRecording }
    check("films the missing 96 seconds", abs((q.starts.last?.2 ?? 0) - 96) < 0.01, "\(q.starts)")
}
do { // redo
    let p = recording(); p.run(50); p.send(.redo); p.run(1); check("redo starts the clip over", p.s.saved == 0 && p.s.stage == .place && p.thrown == [.behind])
    p.run(40) { p.s.isRecording }; check("full two minutes again", p.starts.last!.2 == 120)
}
do { // skip everything
    let p = Player(); p.send(.begin); p.send(.skip); check("skip height", p.s.stage == .place)
    p.send(.skip); check("skip placing", p.s.stage == .check); p.send(.skip); check("skip check films now", p.s.isRecording)
    p.run(20); p.send(.skip); p.run(1); check("skip filming keeps what's there", p.finished == [.behind] && p.s.angle == .facing)
    p.send(.skip); p.send(.skip); p.send(.skip); p.run(1); check("skipping right away keeps nothing", p.done && p.finished == [.behind], "\(p.finished)")
}
do { // stopped early by itself, e.g. the phone ran hot
    let p = recording(); p.run(33); p.close(); p.run(1); check("carries on by itself", p.s.stage == .check && abs(p.s.saved - 33) < 0.3)
}
do { let p = Player(); p.send(.begin); p.send(.heightDone); p.now.still = 0; p.run(21); p.send(.startAnyway); p.run(8); check("start anyway works", p.s.isRecording) }

print("\(good) passed, \(bad) failed")
exit(bad == 0 ? 0 : 1)
