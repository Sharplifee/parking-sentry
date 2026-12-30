import Foundation

/// One ball on the map, turned so whoever hit it plays from the bottom upward.
struct MapBall: Identifiable {
    struct Reply { let after: Double; let at: Spot2?; let mph: Double?; let land: Spot2?; let aimed: Bool; let margin: Double; let path: [Spot2] }
    let id: UUID
    /// Counts every rally kept, so two sessions never share one.
    let rally: Int
    let near: Bool
    let date: Date
    let kind: BallShot.Kind
    let third: Bool
    let from: Spot2?, height: Double?
    let land: Spot2?, aimed: Bool, margin: Double, call: BallRules.Call?
    let mph: Double?, mphMargin: Double?
    let path: [Spot2], ghost: [Spot2]
    let reply: Reply?
}

/// The ball map: where every ball was hit from, where it came down, how fast, and
/// what came back. The same sums as Whose Point's Ball tab, for either sport.
/// Plain Foundation: scripts/ball-test runs this exact file.
struct BallMap {
    let rules: BallRules
    init(_ sport: CourtSport) { rules = .of(sport) }

    static func balls(_ rallies: [[BallShot]]) -> [MapBall] {
        rallies.enumerated().flatMap { n, R in R.enumerated().map { i, s in
            let g = s.near ? 1.0 : -1.0
            func turn(_ p: Spot2?) -> Spot2? { p.map { Spot2($0.x * g, $0.y * g) } }
            let next = i + 1 < R.count && R[i + 1].number == s.number + 1 && R[i + 1].near != s.near ? R[i + 1] : nil
            return MapBall(id: s.id, rally: n, near: s.near, date: s.date, kind: s.kind, third: s.number == 3,
                           from: turn(s.from), height: s.height, land: turn(s.land), aimed: s.aimed, margin: s.margin, call: s.call,
                           mph: s.mph, mphMargin: s.mphMargin, path: s.path.compactMap(turn), ghost: s.ghost.compactMap(turn),
                           reply: next.map { r in .init(after: r.t - s.t, at: turn(r.from), mph: r.mph, land: turn(r.land), aimed: r.aimed, margin: r.margin, path: r.path.compactMap(turn)) })
        } }
    }

    enum Spot: String, CaseIterable { case land, from, met, back }
    struct Point { let p: Spot2; let margin: Double; let mph: Double?; let ball: MapBall; var weight = 1.0 }
    static func points(_ B: [MapBall], _ w: Spot) -> [Point] {
        B.compactMap { b in
            switch w {
            case .land: return b.land.map { Point(p: $0, margin: b.margin, mph: b.mph, ball: b) }
            case .from: return b.from.map { Point(p: $0, margin: 0.5, mph: b.mph, ball: b) }
            case .met: return b.reply?.at.map { Point(p: $0, margin: 0.5, mph: b.reply?.mph, ball: b) }
            case .back: return b.reply?.land.map { Point(p: $0, margin: b.reply!.margin, mph: b.reply?.mph, ball: b) }
            }
        }
    }

    // MARK: Heat

    /// Squares over the court and a little around it, row by row from the near end.
    struct Field {
        let cols, rows: Int
        let x0, y0, step: Double
        var heat: [Double], mph: [Double]
        var top = 0.0
        func centre(_ i: Int, _ j: Int) -> Spot2 { Spot2(x0 + (Double(i) + 0.5) * step, y0 + (Double(j) + 0.5) * step) }
    }
    /// Every ball warms the squares around it, wider when its spot is less certain,
    /// so a loose reading never makes a sharp hot spot.
    func field(_ P: [Point], step: Double? = nil) -> Field {
        let tennis = rules.sport == .tennis, step = step ?? (tennis ? 1 : 0.5), blur = tennis ? 2.4 : 1.5
        let ex = rules.halfW + 4, ey = rules.halfL + (tennis ? 7 : 5)
        let w = Int((2 * ex / step).rounded()), h = Int((2 * ey / step).rounded())
        var F = Field(cols: w, rows: h, x0: -ex, y0: -ey, step: step, heat: .init(repeating: 0, count: w * h), mph: .init(repeating: 0, count: w * h))
        var of = [Double](repeating: 0, count: w * h)
        for q in P {
            let s2 = 2 * (blur * blur + q.margin * q.margin / 4), R = s2.squareRoot() * 2.6
            let i0 = max(0, Int(((q.p.x - R + ex) / step).rounded(.down))), i1 = min(w - 1, Int(((q.p.x + R + ex) / step).rounded(.up)))
            let j0 = max(0, Int(((q.p.y - R + ey) / step).rounded(.down))), j1 = min(h - 1, Int(((q.p.y + R + ey) / step).rounded(.up)))
            guard i0 <= i1, j0 <= j1 else { continue }
            for j in j0...j1 { for i in i0...i1 {
                let c = F.centre(i, j), d = c.distance(q.p), g = exp(-d * d / s2) * q.weight, o = j * w + i
                F.heat[o] += g / s2
                if let v = q.mph { F.mph[o] += g * v; of[o] += g }
            } }
        }
        for o in F.mph.indices { F.mph[o] = of[o] > 1e-6 ? F.mph[o] / of[o] : 0 }
        F.top = F.heat.max() ?? 0
        return F
    }

    // MARK: How tight

    struct Ring { let at: Spot2; let rx, ry, turn: Double; let n: Int }
    /// feet: two balls out of three came down within this of the middle of their group.
    struct Spread { let n: Int; let feet: Double; let rings: [Ring] }
    static func middle(_ a: [Double]) -> Double {
        let s = a.sorted(), k = s.count / 2
        return s.isEmpty ? .nan : (s.count % 2 == 1 ? s[k] : (s[k - 1] + s[k]) / 2)
    }
    private static func twoThirds(_ a: [Double]) -> Double { a.sorted()[max(0, min(a.count - 1, Int((2 * Double(a.count) / 3).rounded(.up)) - 1))] }
    /// Balls hit from the left and right half are measured apart, because they aim
    /// at different places.
    static func spread(_ P: [Point]) -> Spread? {
        var rings: [Ring] = [], off: [Double] = []
        for left in [true, false] {
            let Q = P.filter { q in (((q.ball.from ?? q.ball.path.first)?.x ?? 0) < 0) == left }
            guard Q.count >= 4 else { continue }
            let n = Double(Q.count), at = Spot2(middle(Q.map(\.p.x)), middle(Q.map(\.p.y)))
            let D = Q.map { (x: $0.p.x - at.x, y: $0.p.y - at.y) }
            off += D.map { hypot($0.x, $0.y) }
            var a = 0.05, b = 0.0, c = 0.05
            for d in D { a += d.x * d.x / n; b += d.x * d.y / n; c += d.y * d.y / n }
            let m = (a + c) / 2, q = hypot((a - c) / 2, b), l1 = m + q, l2 = max(0.05, m - q), turn = 0.5 * atan2(2 * b, a - c)
            let k = twoThirds(D.map { d -> Double in
                let u = d.x * cos(turn) + d.y * sin(turn), v = d.y * cos(turn) - d.x * sin(turn)
                return (u * u / l1 + v * v / l2).squareRoot()
            })   // stretched until it really holds two out of three
            rings.append(Ring(at: at, rx: k * l1.squareRoot(), ry: k * l2.squareRoot(), turn: turn, n: Q.count))
        }
        return rings.isEmpty ? nil : Spread(n: off.count, feet: twoThirds(off), rings: rings)
    }

    // MARK: What comes next

    enum Lane: Int, CaseIterable { case left, middle, right
        var title: String { self == .left ? "left" : self == .right ? "right" : "down the middle" } }
    func lane(_ x: Double) -> Lane { x < -rules.halfW / 3 ? .left : (x > rules.halfW / 3 ? .right : .middle) }
    /// What usually follows from one spot. Balls hit closer to it count more, and a
    /// pinch of the overall habit keeps thin evidence honest.
    struct Forecast { let points: [Point]; let lanes: [Double]; let best: Lane; let near: Double; let deep: Double; let mph: Double? }
    func forecast(_ B: [MapBall], from: Spot2) -> Forecast? {
        let U = B.filter { $0.land != nil && $0.from != nil }
        guard U.count >= 5 else { return nil }
        let reach = rules.sport == .tennis ? 6.0 : 3.5
        var P = U.map { b -> Point in
            let d = b.from!.distance(from)
            return Point(p: b.land!, margin: b.margin, mph: b.mph, ball: b, weight: exp(-d * d / (2 * reach * reach)))
        }
        let near = P.reduce(0) { $0 + $1.weight }, all = near + 2
        var lanes = [0.0, 0, 0], deep = 0.0, mw = 0.0, ms = 0.0
        for i in P.indices {
            P[i].weight = (P[i].weight + 2 / Double(U.count)) / all
            let w = P[i].weight
            lanes[lane(P[i].p.x).rawValue] += w
            if P[i].p.y > rules.front { deep += w }
            if let v = P[i].mph { mw += w; ms += w * v }
        }
        return Forecast(points: P, lanes: lanes, best: Lane(rawValue: lanes.indices.max { lanes[$0] < lanes[$1] }!)!, near: near, deep: deep, mph: mw > 0 ? ms / mw : nil)
    }
    /// The forecast tested on the balls themselves: each rally is called using only
    /// the others, and set against always naming the commonest third of the court.
    func proven(_ B: [MapBall]) -> (of: Int, hit: Int, plain: Int)? {
        let U = B.filter { $0.land != nil && $0.from != nil }
        var of = 0, hit = 0, plain = 0
        for (r, mine) in Dictionary(grouping: U, by: \.rally) {
            let rest = U.filter { $0.rally != r }
            var c = [0, 0, 0]
            for b in rest { c[lane(b.land!.x).rawValue] += 1 }
            let usual = c.indices.max { c[$0] < c[$1] }!
            for b in mine {
                guard let f = forecast(rest, from: b.from!) else { continue }
                let real = lane(b.land!.x)
                of += 1
                if f.best == real { hit += 1 }
                if usual == real.rawValue { plain += 1 }
            }
        }
        return of >= 10 ? (of, hit, plain) : nil
    }

    // MARK: In numbers

    struct Sum { let n: Int; let mph: Double?; let top: MapBall?; let out: Int; let met: Int; let gap: Double?; let back: Double? }
    static func sum(_ B: [MapBall]) -> Sum {
        func mean(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.reduce(0, +) / Double(a.count) }
        let R = B.compactMap(\.reply)
        return Sum(n: B.count, mph: mean(B.compactMap(\.mph)), top: B.filter { $0.mph != nil }.max { $0.mph! < $1.mph! },
                   out: B.filter { !$0.aimed && $0.call == .out }.count, met: B.filter { $0.aimed && $0.call == .out }.count,
                   gap: R.isEmpty ? nil : middle(R.map(\.after)), back: mean(R.compactMap(\.mph)))
    }
    /// In words, how a landing spot sits against the lines.
    func place(_ p: Spot2) -> String {
        func ft(_ v: Double) -> String { v < 10 ? String(format: "%.1f ft", v) : "\(Int(v.rounded())) ft" }
        let long = abs(p.y) - rules.halfL, wide = abs(p.x) - rules.halfW
        if long > 0 || wide > 0 { return long > wide ? "\(ft(long)) past the baseline" : "\(ft(wide)) outside the sideline" }
        if abs(p.y) <= rules.front { return rules.sport == .tennis ? "in the service box, \(ft(abs(p.y))) from the net" : "in the kitchen" }
        return "\(ft(-long)) inside the baseline"
    }
}
