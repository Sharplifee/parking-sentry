import Foundation

// The decisions tennis mode makes on its own. Plain sums with no camera in them,
// so `scripts/tennis-test` can check every one without a phone.

/// Which side of the player a setup clip is filmed from.
enum SetupAngle: String, Codable, CaseIterable {
    case behind, facing
    var title: String { self == .behind ? "Behind me" : "Facing me" }
    var number: Int { self == .behind ? 1 : 2 }
    var next: SetupAngle? { self == .behind ? .facing : nil }
}

/// A person's height, kept in inches.
enum PlayerHeight {
    static let range = 36...90
    private static let key = "playerHeightInches"
    static var saved: Int? {
        get { (UserDefaults.standard.object(forKey: key) as? Int).flatMap { range.contains($0) ? $0 : nil } }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static func text(_ inches: Int?) -> String {
        inches.map { "\($0 / 12) ft \($0 % 12) in" } ?? "height not set"
    }
}

// MARK: - Camera

/// One thing a lens can do.
struct CameraMode: Equatable {
    var width: Int, height: Int
    var fps: Double
    /// Joins pixels together to go faster, which costs detail and light.
    var binned = false
    var fullRange = true
}

enum CameraPick {
    /// 1080p at 60 if it exists. Otherwise the size closest to 1080p without
    /// going over, then as fast as it goes up to 60.
    static func best(_ modes: [CameraMode]) -> Int? {
        func rank(_ m: CameraMode) -> [Double] {
            let long = Double(max(m.width, m.height))
            return [long <= 1920 ? long : 1919 - long / 1920,   // bigger than 1080p only if nothing else
                    min(m.fps, 60),
                    m.fullRange ? 1 : 0,
                    m.binned ? 0 : 1,
                    -m.fps]                                      // a 240 mode is no better at 60
        }
        return modes.indices.filter { modes[$0].fps >= 1 && modes[$0].width > 0 }
            .max { rank(modes[$0]).lexicographicallyPrecedes(rank(modes[$1])) }
    }
}

/// The fastest shutter the light allows: starts at 1/1000 and only slows down
/// when the picture is coming out dark or grainy.
struct ShutterRule {
    /// Longest time the shutter may stay open, as 1 over this.
    static let steps: [Double] = [1000, 750, 500, 350, 250, 180, 120, 60]
    private(set) var step = 0
    private var wait = 0
    var speed: Double { ShutterRule.steps[step] }
    /// As slow as it goes and still dark.
    private(set) var tooDark = false

    /// - iso: what the camera is using now; maxISO: the most it has.
    /// - offset: how far the picture is from properly lit, in stops. Negative is dark.
    /// Returns true when the shutter should be changed.
    mutating func look(iso: Double, maxISO: Double, offset: Double) -> Bool {
        guard iso > 0, maxISO > 0 else { return false }
        if wait > 0 { wait -= 1; return false }
        let limit = min(maxISO * 0.6, 2000)
        tooDark = step == ShutterRule.steps.count - 1 && offset < -0.9
        if (iso > limit || offset < -0.5), step < ShutterRule.steps.count - 1 {
            step += 1; wait = 2; return true
        }
        if step > 0, offset > -0.2 {
            // Only speed up if the faster shutter would still be comfortable, or
            // it would flick back and forth.
            let needed = iso * ShutterRule.steps[step - 1] / ShutterRule.steps[step]
            if needed < limit * 0.7 { step -= 1; wait = 4; return true }
        }
        return false
    }
}

/// Normal lens or wide one. Goes wide when the player doesn't fit, and back
/// only when they're small enough to fit the normal lens easily.
struct LensRule {
    private(set) var wide = false
    private var since: Double?
    mutating func look(_ body: BodyInView?, at t: Double) -> Bool {
        guard let b = body else { since = nil; return false }
        let change = wide ? (b.height < 0.26 && !b.cut) : (b.height > 0.72 || b.cutTop && b.cutBottom)
        guard change else { since = nil; return false }
        guard let s = since else { since = t; return false }
        guard t - s > 1.5 else { return false }
        wide.toggle(); since = nil
        return true
    }
    /// The phone has no wide lens, or the change failed.
    mutating func undo() { wide.toggle() }
}

// MARK: - Framing

/// A person in the picture, 0 to 1 across and up, with the origin bottom left.
struct BodyInView: Equatable {
    var left: Double, right: Double, bottom: Double, top: Double
    var feetSeen = true, headSeen = true
    var height: Double { top - bottom }
    var cutTop: Bool { !headSeen || top > 0.97 }
    var cutBottom: Bool { !feetSeen || bottom < 0.02 }
    var cutLeft: Bool { left < 0.02 }
    var cutRight: Bool { right > 0.98 }
    var cut: Bool { cutTop || cutBottom || cutLeft || cutRight }
}

/// How the phone is being held, from its motion sensors.
struct PhonePose: Equatable {
    /// On its side, the long way across.
    var sideways = true
    /// Lying on its back or its face.
    var flat = false
    /// Degrees the camera points above level; negative is at the ground.
    var tilt = 0.0
    /// Degrees the picture leans.
    var lean = 0.0
    /// Seconds since it last moved.
    var still = 10.0

    /// From the direction of gravity in the phone's own axes.
    static func from(x: Double, y: Double, z: Double, still: Double) -> PhonePose {
        let g = max(1e-6, (x * x + y * y + z * z).squareRoot())
        let a = abs(x), b = abs(y)
        return PhonePose(sideways: a >= b, flat: abs(z) / g > 0.85,
                         tilt: asin(max(-1, min(1, z / g))) * 180 / .pi,
                         lean: atan2(min(a, b), max(a, b)) * 180 / .pi, still: still)
    }
}

/// What to fix before filming, worst first. Each has words to show and words to say.
enum FramingFix: String, CaseIterable {
    case standUp, sideways, settle, dark, nobody, moveBack, tiltUp, tiltDown, moveCloser, turnLeft, turnRight, straighten

    var title: String {
        switch self {
        case .standUp: return "Stand the phone up"
        case .sideways: return "Turn sideways"
        case .settle: return "Set the phone down"
        case .dark: return "Too dark"
        case .nobody: return "Step into view"
        case .moveBack: return "Move back"
        case .moveCloser: return "Move closer"
        case .tiltUp: return "Tilt up"
        case .tiltDown: return "Tilt down"
        case .turnLeft: return "Aim left"
        case .turnRight: return "Aim right"
        case .straighten: return "Straighten the phone"
        }
    }
    var spoken: String {
        switch self {
        case .standUp: return "Stand the phone up."
        case .sideways: return "Turn the phone sideways."
        case .settle: return "Set the phone down and let go."
        case .dark: return "It's too dark. Turn on a light, or move to a brighter spot."
        case .nobody: return "I can't see you. Step into view."
        case .moveBack: return "Move the phone back."
        case .moveCloser: return "Move the phone closer."
        case .tiltUp: return "Tilt the phone up."
        case .tiltDown: return "Tilt the phone down."
        case .turnLeft: return "Aim the phone a little to its left."
        case .turnRight: return "Aim the phone a little to its right."
        case .straighten: return "Straighten the phone. The picture is leaning."
        }
    }
    var icon: String {
        switch self {
        case .standUp: return "iphone"
        case .sideways: return "rectangle.landscape.rotate"
        case .settle: return "hand.raised"
        case .dark: return "lightbulb"
        case .nobody: return "figure.walk"
        case .moveBack: return "arrow.down.backward.and.arrow.up.forward"
        case .moveCloser: return "arrow.up.right.and.arrow.down.left"
        case .tiltUp: return "arrow.up"
        case .tiltDown: return "arrow.down"
        case .turnLeft: return "arrow.left"
        case .turnRight: return "arrow.right"
        case .straighten: return "level"
        }
    }
}

enum Framing {
    /// The first thing wrong, or nil when it's good to film.
    /// - light: average brightness of the picture, 0 to 1.
    /// - dark: the slowest shutter still isn't enough.
    static func check(_ body: BodyInView?, phone: PhonePose, light: Double, dark: Bool, angle: SetupAngle) -> FramingFix? {
        if phone.flat { return .standUp }
        if !phone.sideways { return .sideways }
        if phone.still < 1 { return .settle }
        if dark || light < 0.10 { return .dark }
        guard let b = body else {
            // Nobody in a picture of the sky or the ground is the phone's fault.
            if phone.tilt > 35 { return .tiltDown }
            if phone.tilt < -35 { return .tiltUp }
            return .nobody
        }
        // From behind, the wall has to show above the player's head too.
        let room = angle == .behind ? 0.12 : 0.05
        let needsUp = b.cutTop || b.top > 1 - room, needsDown = b.cutBottom || b.bottom < 0.04
        if b.height > (angle == .behind ? 0.72 : 0.84) || needsUp && needsDown || b.cutLeft && b.cutRight { return .moveBack }
        if needsUp { return .tiltUp }
        if needsDown { return .tiltDown }
        if b.height < 0.16 { return .moveCloser }
        if b.cutLeft { return .turnLeft }
        if b.cutRight { return .turnRight }
        if phone.lean > 12 { return .straighten }
        return nil
    }
}

/// Knows when the phone has been picked up and put back down.
struct PhoneStillness {
    private(set) var stillSince: Double?
    private(set) var moved = false
    private var busy = 0.0, last: Double?

    /// - shake: movement beyond gravity, in g. - turn: radians a second.
    mutating func feed(shake: Double, turn: Double, at t: Double) {
        let gap = min(0.2, max(0, t - (last ?? t)))
        last = t
        if shake > 0.06 || turn > 0.15 { stillSince = nil } else if stillSince == nil { stillSince = t }
        // A knock or a ball hitting the tripod isn't a move; carrying it is.
        if shake > 0.08 || turn > 0.5 { busy += gap } else { busy = max(0, busy - gap / 3) }
        if busy > 0.8 { moved = true }
    }
    func still(at t: Double) -> Double { stillSince.map { max(0, t - $0) } ?? 0 }
    mutating func forgetMove() { moved = false; busy = 0 }
}

// MARK: - Before starting

enum Preflight {
    /// Only real problems. Nil means go.
    static func problem(freeBytes: Int64, battery: Double?, charging: Bool, hot: Bool, needed: Int64) -> String? {
        if freeBytes > 0, freeBytes < needed {
            let gb = Double(freeBytes) / 1e9
            return String(format: "Only %.1f GB is free on this device and this needs about %.1f GB. Recording stops by itself before it runs out.",
                          gb, Double(needed) / 1e9)
        }
        if let battery, battery >= 0, battery < 0.15, !charging {
            return "The battery is at \(Int((battery * 100).rounded())) percent. Plug in if you can."
        }
        if hot { return "The device is hot, so it may slow down. Move it into the shade if you can." }
        return nil
    }
    /// Two setup clips, a spare copy while they're put together, and the camera roll's copy.
    static let setupBytes: Int64 = 1_500_000_000
    static let liveBytes: Int64 = 3_000_000_000
    /// Live recording stops here so the phone never fills up.
    static let stopBytes: Int64 = 1_000_000_000
}

enum VideoBits {
    /// Bits a second. Setup clips get twice the detail because they're studied
    /// frame by frame afterwards.
    static func rate(width: Int, height: Int, fps: Double, best: Bool) -> Int {
        Int(Double(width * height) * fps * (best ? 0.19 : 0.09))
    }
}

// MARK: - Loud speech

enum LoudSpeech {
    /// Brings quiet parts of speech up to sit just under full volume, so it
    /// carries across a court. Same words, same length.
    static func boost(_ x: [Float], rate: Double) -> [Float] {
        let peak = x.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0.0001, rate > 0 else { return x }
        let attack = Float(exp(-1 / (0.003 * rate))), release = Float(exp(-1 / (0.09 * rate)))
        var level: Float = 0
        var out = [Float](repeating: 0, count: x.count)
        for i in x.indices {
            let v = x[i] / peak, a = abs(v)
            level = a > level ? attack * level + (1 - attack) * a : release * level + (1 - release) * a
            // Up to 12 dB on quiet sounds, none on loud ones or near-silence.
            let gain = level > 0.02 ? min(4, powf(max(level, 0.02) / 0.9, -0.7)) : 1
            out[i] = 0.98 * tanhf(1.25 * v * gain) / tanhf(1.25 * 1.4)
        }
        return out.map { max(-0.98, min(0.98, $0)) }
    }

    /// A playable sound file in memory.
    static func wav(_ x: [Float], rate: Int) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + x.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(UInt32(x.count * 2))
        for v in x { put(Int16(max(-1, min(1, v)) * 32767)) }
        return d
    }
}
