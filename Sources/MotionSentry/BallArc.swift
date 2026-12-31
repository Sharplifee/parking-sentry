import Foundation

/// A rally rebuilt in three dimensions: where the ball was, how high, and where
/// everyone stood, at any moment. Feet, middle of the net at 0,0, height up.
/// Plain Foundation: scripts/ball-test runs this exact file.
extension BallShot {
    /// Points along a saved arc are this far apart.
    static let arcStep = 1.0 / 30

    /// An arc as saved: x, y, height, over and over, to the nearest hundredth of a foot.
    static func pack(_ P: [Vec]) -> [Double] { P.flatMap { [$0.x, $0.y, $0.z] }.map { ($0 * 100).rounded() / 100 } }
    static func unpack(_ a: [Double]?) -> [Vec] {
        guard let a, a.count >= 6 else { return [] }
        return stride(from: 0, to: a.count - 2, by: 3).map { Vec(a[$0], a[$0 + 1], a[$0 + 2]) }
    }
    /// The flight that was seen, racket to racket or racket to rest.
    var flight: [Vec] { BallShot.unpack(arc) }
    /// The part nobody saw, for a ball met in the air.
    var unseen: [Vec] { BallShot.unpack(rest) }

    var peak: Double? { flight.map(\.z).max() }
    /// Feet between the ball and the top of the net as it crossed. Below zero is
    /// into the net.
    func netGap(_ rules: BallRules) -> Double? {
        let P = flight
        for (a, b) in zip(P, P.dropFirst()) where a.y * b.y <= 0 && a.y != b.y {
            let p = a + (b - a) * (a.y / (a.y - b.y))
            return abs(p.x) > rules.halfW + 1 ? nil : p.z - rules.radius - rules.netHeight(p.x)
        }
        return nil
    }
}

struct RallyReplay {
    struct Stander: Equatable { let seat: Seat; let x, y: Double }

    let shots: [BallShot]
    let arcs: [[Vec]]
    /// When each shot was hit, from the start of the rally.
    let starts: [Double]
    let length: Double

    init?(_ rally: [BallShot]) {
        guard let first = rally.first, rally.contains(where: { $0.arc != nil }) else { return nil }
        shots = rally
        arcs = rally.map(\.flight)
        starts = rally.map { $0.t - first.t }
        length = starts.last! + max(0.3, Double(arcs.last!.count - 1) * BallShot.arcStep)
    }

    /// The shot in the air at this moment.
    func shot(at t: Double) -> Int { max(0, (starts.lastIndex { $0 <= t + 1e-6 }) ?? 0) }

    /// How far along its arc a shot is, in points; past the end once it's over.
    func along(_ i: Int, at t: Double) -> Double { (t - starts[i]) / BallShot.arcStep }

    /// Where the ball is, or nil while it wasn't measured.
    func ball(at t: Double) -> Vec? {
        let i = shot(at: t), P = arcs[i]
        guard P.count > 1 else { return nil }
        let u = min(Double(P.count - 1), max(0, along(i, at: t))), k = min(P.count - 2, Int(u)), f = u - Double(k)
        return P[k] + (P[k + 1] - P[k]) * f
    }

    /// Everyone's feet, moving from where they stood at one hit to the next.
    func people(at t: Double) -> [Stander] {
        let i = shot(at: t), now = shots[i].standers, next = i + 1 < shots.count ? shots[i + 1].standers : []
        guard i + 1 < shots.count else { return now }
        let gap = max(0.05, starts[i + 1] - starts[i]), v = min(1, max(0, (t - starts[i]) / gap)), u = v * v * (3 - 2 * v)
        return Seat.allCases.compactMap { s in
            let a = now.first { $0.seat == s }, b = next.first { $0.seat == s }
            guard let a, let b else { return a ?? b }
            return Stander(seat: s, x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
        }
    }
}

extension BallShot {
    var standers: [RallyReplay.Stander] {
        guard let people else { return [] }
        return stride(from: 0, to: people.count - 2, by: 3).compactMap { i in
            Seat(rawValue: Int(people[i])).map { .init(seat: $0, x: people[i + 1], y: people[i + 2]) }
        }
    }
}
