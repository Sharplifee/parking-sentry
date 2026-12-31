import Foundation

/// A place on the court for one player: which end, and which of the pair.
enum Seat: Int, CaseIterable, Codable {
    case near1, near2, far1, far2
    var isNear: Bool { self == .near1 || self == .near2 }
    /// -1 at the near end, 1 at the far end.
    var side: Double { isNear ? -1 : 1 }
}

/// One ball, from the racket that hit it to the racket or floor that ended it.
struct BallShot: Codable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case serve, `return`, drop, drive, dink, volley, overhead, lob, groundstroke, shot
        var title: String {
            switch self {
            case .groundstroke: return "Groundstroke"
            case .shot: return "Not named"
            default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
            }
        }
    }
    var id = UUID()
    let rally: Int
    let number: Int
    let date: Date
    let t: Double
    let near: Bool
    let kind: Kind
    /// Where it was hit; nil when the ball itself wasn't measured there.
    let from: Spot2?
    let height: Double?
    /// Where it came down, or would have. `aimed` is true for a ball met in the
    /// air, whose spot is worked out from its flight.
    let land: Spot2?
    let aimed: Bool
    let margin: Double
    let call: BallRules.Call?
    let mph: Double?
    let mphMargin: Double?
    let path: [Spot2]
    /// The part nobody saw: from the racket that met it on to the floor.
    let ghost: [Spot2]
    /// The same two in three dimensions, packed by `BallShot.pack`. Missing on
    /// balls saved before heights were kept.
    let arc: [Double]?
    let rest: [Double]?
    /// Where everyone stood at the hit: seat, x, y, over and over.
    let people: [Double]?
}

/// Turns the ball's path, the players and the sound into rallies.
///
/// Candidates for a hit come from sharp turns in the path, pops in the sound and
/// the ends of paths. Real ball flight has to connect one hit to the next, the
/// two ends have to take turns, and a serve has to bounce. The chain that explains
/// the most wins. Ported from Whose Point; the weights were found there by
/// searching against a hand-checked match.
///
/// Not thread safe: use from one queue. Plain Foundation so scripts/ball-test
/// runs this exact file.
final class RallyReader {
    struct Person { let x, y: Double; /// racket-hand spots, share of the picture, top-left origin
        let hands: [Spot2]; /// height of the body as a share of the picture's height
        let tall: Double }
    struct Hit { var t: Double; var who: Seat; let node: Node; let flight: Flight? }
    struct Node { let t, k, p: Double; let end: Bool; let reach, hand: [Seat: Double]
        func close(_ s: Seat) -> Double { let r = reach[s] ?? 9; return hand[s].map { 0.45 * r + 0.55 * min(6, $0) } ?? r } }

    static let fps = 30.0
    let rules: BallRules
    private let aspect: Double
    private let ball: BallLinker
    let ears = PopFinder()
    private var cameras: [Int: CourtCamera] = [:]
    private var seats: [Seat: [(t: Double, p: Person)]] = [:]
    private var from: Double?
    private var thought = 0.0
    private var now = 0.0
    private(set) var rallies = 0
    private var memo: [String: Flight?] = [:]
    var onRally: ([BallShot]) -> Void = { _ in }
    /// The last contact, for the live heading.
    private var lastHit: Hit?

    init(sport: CourtSport, aspect: Double) {
        rules = .of(sport); self.aspect = aspect; ball = BallLinker(aspect: aspect)
    }
    static func frame(_ t: Double) -> Int { Int((t * fps).rounded()) }

    // MARK: Feeding it

    /// One picture: what the ball model saw, and the camera at that moment. The
    /// camera has to be in a picture 960 wide.
    func see(t: Double, spots: [BallSpot], camera: CourtCamera?) {
        if from == nil { from = t; thought = t }
        now = max(now, t)
        let i = RallyReader.frame(t)
        ball.push(i, spots)
        if let camera { cameras[i] = camera }
    }

    /// Somebody followed from look to look, to tell a player from a line judge,
    /// an umpire or a spectator by the fence.
    private struct Follow { var p: Person; var seen: Double; var moved: Double }
    private var follows: [Follow] = []

    /// How much somebody looks like a player: near the court, and moving.
    private func plays(_ f: Follow) -> Double {
        let out = max(0, abs(f.p.x) - rules.halfW) + max(0, abs(f.p.y) - rules.halfL)
        return min(8, f.moved) - out
    }

    /// Everyone in view right now, in feet from the middle of the net.
    func place(t: Double, people everyone: [Person]) {
        follows.removeAll { t - $0.seen > 1.5 }
        var next: [Follow] = [], taken = Set<Int>()
        for p in everyone {
            let near = follows.indices.filter { !taken.contains($0) }
                .min { hypot(follows[$0].p.x - p.x, follows[$0].p.y - p.y) < hypot(follows[$1].p.x - p.x, follows[$1].p.y - p.y) }
            var f = Follow(p: p, seen: t, moved: 0)
            if let k = near {
                let d = hypot(follows[k].p.x - p.x, follows[k].p.y - p.y), dt = t - follows[k].seen
                if d < 3 + 25 * dt {
                    taken.insert(k)
                    // A wobble in the picture isn't a step, and old steps fade.
                    f.moved = follows[k].moved * exp(-dt / 4) + max(0, d - 0.35)
                }
            }
            next.append(f)
        }
        for k in follows.indices where !taken.contains(k) { next.append(follows[k]) }
        follows = next
        let ranked = follows.filter { $0.seen == t }.sorted { plays($0) > plays($1) }
        var people: [Person] = []
        for near in [true, false] {
            let end = ranked.filter { ($0.p.y < 0) == near }
            if let a = end.first { people.append(a.p) }
            if end.count > 1, plays(end[1]) > -6 { people.append(end[1].p) }
        }
        for near in [true, false] {
            let slots: [Seat] = near ? [.near1, .near2] : [.far1, .far2]
            let P = people.filter { ($0.y < 0) == near }.prefix(2)
            guard !P.isEmpty else { continue }
            func last(_ s: Seat) -> Person? { seats[s]?.last.flatMap { t - $0.t < 4 ? $0.p : nil } }
            func far(_ p: Person, _ s: Seat) -> Double { last(s).map { hypot($0.x - p.x, $0.y - p.y) } ?? 6 }
            var pairs: [(Person, Seat)]
            if P.count == 2 {
                let a = P[P.startIndex], b = P[P.startIndex + 1]
                pairs = far(a, slots[0]) + far(b, slots[1]) <= far(a, slots[1]) + far(b, slots[0])
                    ? [(a, slots[0]), (b, slots[1])] : [(a, slots[1]), (b, slots[0])]
            } else {
                let a = P[P.startIndex]
                pairs = [(a, last(slots[1]) != nil && far(a, slots[1]) < far(a, slots[0]) ? slots[1] : slots[0])]
            }
            for (p, s) in pairs { seats[s, default: []].append((t, p)) }
        }
    }

    // MARK: Where things were

    func at(_ s: Seat, _ t: Double, slack: Double = 0.5) -> (x: Double, y: Double)? {
        guard let M = seats[s], !M.isEmpty else { return nil }
        var lo = 0, hi = M.count
        while lo < hi { let m = (lo + hi) / 2; if M[m].t < t { lo = m + 1 } else { hi = m } }
        let a = lo > 0 ? M[lo - 1] : nil, b = lo < M.count ? M[lo] : nil
        if let a, let b, b.t - a.t < 2 * slack {
            let u = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
            return (a.p.x + (b.p.x - a.p.x) * u, a.p.y + (b.p.y - a.p.y) * u)
        }
        let c = [a, b].compactMap { $0 }.min { abs($0.t - t) < abs($1.t - t) }
        return c.flatMap { abs($0.t - t) <= slack ? ($0.p.x, $0.p.y) : nil }
    }

    /// Feet between the ball and the nearer hand, across the picture.
    private func handGap(_ s: Seat, _ t: Double, _ near: BallLinker.Dot?) -> Double? {
        guard let d = near, let M = seats[s]?.min(by: { abs($0.t - t) < abs($1.t - t) }), abs(M.t - t) < 0.12,
              !M.p.hands.isEmpty, M.p.tall > 0.02 else { return nil }
        let H = BallLinker.W / aspect
        let best = M.p.hands.map { hypot($0.x * BallLinker.W - d.x, $0.y * H - d.y) }.min()!
        return best / (M.p.tall * H) * 5.8
    }

    private func sights(_ a: Int, _ b: Int, _ path: [Int: BallLinker.Dot]) -> [Sight] {
        guard a <= b else { return [] }
        var out: [Sight] = [], cam: CourtCamera?
        for i in a...b {
            cam = cameras[i] ?? cam
            guard let cam else { continue }
            let p = path[i]
            let r = (ball.raw[i] ?? []).filter { q in p.map { hypot(q.x - $0.x, q.y - $0.y) > 3 } ?? true }.prefix(4)
            let all = (p.map { [$0] } ?? []) + r
            if !all.isEmpty {
                out.append(Sight(t: Double(i) / RallyReader.fps, centre: cam.centre, focal: cam.focal,
                                 rays: all.map { cam.ray($0.x, $0.y) }, lead: p == nil ? 0 : 1))
            }
        }
        return out
    }
    /// Sightings strictly between two times, counted from the first.
    private static func between(_ S: [Sight], _ a: Double, _ b: Double) -> [Sight] {
        S.compactMap { s in s.t > a + 0.012 && s.t < b - 0.012 ? { var q = s; q.t -= a; return q }() : nil }
    }

    /// Feet between a sight line and where this player could meet a ball.
    private func reach(_ s: Seat, _ t: Double, _ ray: Vec, _ c: Vec) -> Double? {
        guard let p = at(s, t) else { return nil }
        var best = 99.0, z = 0.4
        while z < (rules.sport == .tennis ? 9.8 : 8.2) {
            let v = Vec(p.x, p.y - s.side * 1.2, z) - c
            best = min(best, (v - ray * v.dot(ray)).length)
            z += 0.6
        }
        return best
    }
    private func anchor(_ s: Seat, _ t: Double) -> Reach? {
        at(s, t).map { Reach(p: Vec($0.x, $0.y - s.side * 1.4, 2.7), s: rules.sport == .tennis ? Vec(3.2, 2.4, 2.2) : Vec(2.6, 2.0, 1.6)) }
    }

    // MARK: Thinking

    /// Call often; it only works every half second. `last` settles what's open.
    func think(last: Bool = false) {
        guard let from, last || now - thought >= 0.5 else { return }
        thought = now
        guard last || now - from >= 1.5 else { return }
        let a = RallyReader.frame(from), b = RallyReader.frame(now), dots = ball.path(a, b)
        let path = Dictionary(dots.map { ($0.i, $0) }, uniquingKeysWith: { p, _ in p }), S = sights(a, b, path)
        let N = nodes(dots, path, S, from), chains = chain(N, S).filter {
            ($0.serve || $0.hits.count > 3 || $0.score > 5) && ($0.hits.count > 2 || $0.score > 2.2)   // two touches need strong proof
        }
        guard let c = chains.first else {
            lastHit = nil
            if now - from > 12 { self.from = now - 6; trim() }
            return
        }
        let end = c.hits.last!.t, more = chains.count > 1
        lastHit = c.hits.last
        guard now - end > 2.6 || more || last else { return }
        settle(c.hits, serve: c.serve, S)
        lastHit = nil
        self.from = end + 0.9
        trim()
        if more || last, now - end - 0.9 > 1.5 { think(last: last) }
    }

    private func trim() {
        guard let from else { return }
        let keep = from - 3
        ball.trim(RallyReader.frame(keep))
        cameras = cameras.filter { $0.key >= RallyReader.frame(keep) - 30 }
        for s in seats.keys { seats[s]!.removeAll { $0.t < keep } }
        ears.trim(before: keep)
        memo = [:]
    }

    private func nodes(_ dots: [BallLinker.Dot], _ path: [Int: BallLinker.Dot], _ S: [Sight], _ t0: Double) -> [Node] {
        var raw = BallLinker.corners(dots).map { (t: Double($0.i) / RallyReader.fps, k: $0.k, p: 0.0, end: false) }
        for q in ears.pops where q.t >= t0 && q.t <= now {
            if let m = raw.indices.filter({ abs(raw[$0].t - q.t) < 0.1 && raw[$0].p == 0 }).min(by: { abs(raw[$0].t - q.t) < abs(raw[$1].t - q.t) }) {
                raw[m].p = q.p; raw[m].t = (raw[m].t + q.t) / 2
            } else { raw.append((q.t, 0, q.p, false)) }
        }
        var ends: [Double] = []
        for i in dots.indices {
            let t = Double(dots[i].i) / RallyReader.fps
            if i == 0 || dots[i].i - dots[i - 1].i > 4 { ends.append(t) }
            if i == dots.count - 1 ? now - t > 0.3 : dots[i + 1].i - dots[i].i > 4 { ends.append(t) }
        }
        for e in ends {
            if let m = raw.firstIndex(where: { abs($0.t - e) < 0.12 }) { raw[m].end = true } else { raw.append((e, 0, 0, true)) }
        }
        raw.sort { $0.t < $1.t }
        var out: [Node] = []
        for r in raw {
            let near = S.filter { $0.lead > 0 && abs($0.t - r.t) < 0.11 }.min { abs($0.t - r.t) < abs($1.t - r.t) }
            let round = S.filter { abs($0.t - r.t) < 0.075 }
            let f = RallyReader.frame(r.t), dot = [0, -1, 1, -2, 2].compactMap { path[f + $0] }.first
            var reached: [Seat: Double] = [:], hand: [Seat: Double] = [:]
            for s in Seat.allCases where at(s, r.t) != nil {
                var v = near.flatMap { reach(s, $0.t, $0.rays[0], $0.centre) } ?? 99
                for g in round { for c in g.lead..<max(g.lead, g.rays.count) { v = min(v, (reach(s, g.t, g.rays[c], g.centre) ?? 99) + 0.8) } }
                if r.p > 2.5 { v = min(v, 3.4) }   // heard but not seen
                if v < 90 { reached[s] = v }
                if let h = handGap(s, r.t, dot) { hand[s] = h }
            }
            let least = reached.values.min() ?? 99
            if least > 5 || (r.k == 0 && r.p == 0 && least > 3.2) { continue }
            out.append(Node(t: r.t, k: r.k, p: r.p, end: r.end, reach: reached, hand: hand))
        }
        return out
    }

    private static let gain = 2.6, unseen = 4.54, outCost = 2.6, slow = 1.93, floor = 1.55, join = -2.36,
                       pop = 1.57, turn = 0.56, endW = 0.34, both = 0.01, base = 0.88, far = 0.37, nearW = 1.29,
                       handW = 0.06, costW = 1.05, quick = 0.56
    /// Without sound a turn in the path is all there is, so less is asked of it.
    private static let baseQuiet = 0.35, joinQuiet = -1.0
    /// With sound, a hit nobody heard has to be plain to see.
    private static let unheard = 0.8
    private static func evidence(_ n: Node) -> Double {
        var v = pop * min(n.p, 5) / 5
        v += turn * min(n.k, 7) / 7
        if n.end { v += endW }
        if n.p > 0, n.k > 0 { v += both }
        return v
    }
    private struct State { let v: Double; let from: (Int, Int)?; let flight: Flight? }

    private func chain(_ N: [Node], _ S: [Sight]) -> [(hits: [Hit], score: Double, serve: Bool)] {
        typealias R = RallyReader
        let L = rules.halfL, W = rules.halfW, must = rules.mustBounce
        // Who could have hit at each candidate.
        let who = N.map { q -> [Seat] in
            [[Seat.near1, .near2], [.far1, .far2]].flatMap { T -> [Seat] in
                let k = T.filter { q.reach[$0] != nil }.sorted { q.close($0) < q.close($1) }
                return k.enumerated().filter { q.close($1) < ($0 > 0 ? 3.6 : 4.6) && ($0 == 0 || q.close($1) - q.close(k[0]) < 1.6) }.map(\.element)
            }
        }
        let ask = ears.pops.isEmpty ? R.baseQuiet : R.base
        func pay(_ i: Int, _ s: Seat) -> Double {
            let n = N[i]
            var v = R.evidence(n) - ask
            if n.p == 0, !ears.pops.isEmpty { v -= R.unheard }
            v -= R.far * max(0, n.close(s) - R.nearW)
            if n.p > 1.6, (n.hand[s] ?? 9) < 1.4 { v += R.handW }
            return v
        }
        func link(_ i: Int, _ a: Seat, _ j: Int, _ b: Seat, _ bounce: Bool) -> Flight? {
            let T = N[j].t - N[i].t, Q = R.between(S, N[i].t, N[j].t)
            let key = "\(N[i].t)|\(a.rawValue)|\(N[j].t)|\(b.rawValue)|\(bounce)|\(Q.count)"
            if let f = memo[key] { return f }
            let fr = max(1, Int((T * R.fps).rounded()) - 1)
            var f: Flight?
            if let A = anchor(a, N[i].t), let B = anchor(b, N[j].t), Double(Q.reduce(0) { $0 + $1.lead }) >= max(3, 0.2 * Double(fr)) {
                let hints = N[min(i + 1, j)..<j].filter { $0.k > 1.2 }.map { $0.t - N[i].t }
                f = BallFlight.best(Q, T, A, B, frames: fr, hints: hints, mustBounce: bounce, rules)
            }
            memo[key] = .some(f)
            return f
        }
        /// A ball that was just struck to this player from the other end is being
        /// returned, however deep they stand. Nobody serves one.
        func struck(_ j: Int, _ b: Seat) -> Bool {
            let quick = rules.sport == .tennis ? 32.0 : 18.0
            for i in stride(from: j - 1, through: 0, by: -1) {
                let T = N[j].t - N[i].t
                if T < 0.6 { continue }
                if T > 1.8 { return false }
                for a in who[i] where a.isNear != b.isNear {
                    guard let f = link(i, a, j, b, false) else { continue }
                    if f.good > 0.8, f.seen > 0.75, f.mph > quick, f.rms < 3 { return true }
                }
            }
            return false
        }
        // Key: seat * 4 + phase. 1 serve, 2 return, 3 the rest.
        var best = [[Int: State]](repeating: [:], count: N.count)
        func put(_ j: Int, _ s: Seat, _ ph: Int, _ st: State) {
            let k = s.rawValue * 4 + ph
            if best[j][k].map({ st.v > $0.v }) ?? true { best[j][k] = st }
        }
        for j in N.indices { for b in who[j] {
            guard let p = at(b, N[j].t) else { continue }
            let deep = p.y * b.side
            if deep > L - 2.5 {   // could be a serve
                var v = deep > L - 0.8 ? 0.4 : -0.6
                var waiting = false
                for s in Seat.allCases where s.isNear != b.isNear {
                    if let q = at(s, N[j].t), abs(q.y) > L - 5, q.x * p.x < 6 { waiting = true }
                }
                v += waiting ? 1.4 : -0.4
                if struck(j, b) { v -= 3 }
                v += pay(j, b) * 0.6
                put(j, b, 1, State(v: v, from: nil, flight: nil))
            }
            put(j, b, 3, State(v: (ears.pops.isEmpty ? R.joinQuiet : R.join) + pay(j, b), from: nil, flight: nil))   // joined a rally whose start wasn't seen
            for i in stride(from: j - 1, through: 0, by: -1) {
                let T = N[j].t - N[i].t
                if T < 0.2 { continue }
                if T > 3 { break }
                for (ka, st) in best[i].sorted(by: { $0.value.v > $1.value.v }) {
                    let a = Seat(rawValue: ka / 4)!, ph = ka % 4
                    if a.isNear == b.isNear { continue }
                    let nx = min(3, ph + 1), room = st.v + R.gain + pay(j, b), bounce = ph <= must
                    if let cur = best[j][b.rawValue * 4 + nx], room <= cur.v { continue }
                    if bounce, T < (rules.sport == .tennis ? 0.45 : 0.55) { continue }
                    let f = link(i, a, j, b, bounce)
                    var c = R.unseen
                    if let f {
                        c = f.cost * R.costW
                        if bounce, let l = f.land {
                            let across = l.y * a.side, deepest = abs(l.y)
                            let missed: Bool
                            if rules.sport == .tennis { missed = across > -1 || deepest > rules.front + 1.5 }
                            else { missed = across > -5.5 || deepest > L + 1.5 }
                            if missed || abs(l.x) > W + 1.5 { c += 1.6 }
                            if ph == 1, let q = at(a, N[i].t), l.x * q.x > 4, abs(q.x) > 1.5 { c += 1.4 }   // a serve goes corner to corner
                        } else if bounce { c += 1.2 }
                        else if let l = f.land, abs(l.y) > L + 1.2 || abs(l.x) > W + 1.2 { c += R.outCost }
                        c = min(c, R.unseen)
                    }
                    if T < 0.32 { c += R.quick }
                    if T > 1.9, !((f?.netZ ?? 0) > 9) { c += R.slow * (T - 1.9) }
                    put(j, b, nx, State(v: st.v + R.gain - c + pay(j, b), from: (i, ka), flight: f))
                }
            }
        } }
        var all: [(v: Double, j: Int, k: Int)] = []
        for j in best.indices { for (k, s) in best[j] { all.append((s.v, j, k)) } }
        all.sort { $0.v == $1.v ? $0.j < $1.j : $0.v > $1.v }
        var out: [(hits: [Hit], score: Double, serve: Bool)] = [], used: [(Double, Double)] = []
        for e in all {
            if out.count >= 3 || e.v < R.floor { break }
            var H: [Hit] = [], j = e.j, k = e.k, bad = false
            while true {
                if used.contains(where: { N[j].t > $0.0 - 0.8 && N[j].t < $0.1 + 0.8 }) { bad = true; break }
                let s = best[j][k]!
                H.append(Hit(t: N[j].t, who: Seat(rawValue: k / 4)!, node: N[j], flight: s.flight))
                guard let f = s.from else { break }
                j = f.0; k = f.1
            }
            if bad || H.count < 2 { continue }
            H.reverse()
            used.append((H[0].t, H.last!.t))
            out.append((H, e.v, k % 4 == 1))
        }
        return out.sorted { $0.hits[0].t < $1.hits[0].t }
    }

    // MARK: The careful call

    /// A hit nobody heard is timed by where the two flights around it really meet.
    private func retimed(_ hits: [Hit], _ S: [Sight]) -> [Hit] {
        var H = hits
        for i in 1..<max(1, H.count - 1) where H[i].node.p == 0 {
            guard let a = H[i].flight, let b = H[i + 1].flight, a.rms < 6, b.rms < 6 else { continue }
            func gap(_ d: Double) -> Double {
                let p: Vec = a.beyond(a.seconds + d), q: Vec = b.beyond(d)
                return (p - q).length
            }
            let still = gap(0)
            var best = 0.0, least = still
            for k in -9...9 {
                let d = Double(k) / 36
                if a.seconds + d < 0.2 || b.seconds - d < 0.2 { continue }
                let g = gap(d)
                if g < least { least = g; best = d }
            }
            if abs(best) > 0.02, least < 0.7 * still { H[i].t += best }
        }
        for i in H.indices.dropFirst() where H[i].t != hits[i].t || H[i - 1].t != hits[i - 1].t {
            let T = H[i].t - H[i - 1].t
            guard let A = anchor(H[i - 1].who, H[i - 1].t), let B = anchor(H[i].who, H[i].t) else { continue }
            let Q = RallyReader.between(S, H[i - 1].t, H[i].t), frames = max(1, Int((T * 30).rounded()) - 1)
            let f = BallFlight.best(Q, T, A, B, frames: frames, hints: [], mustBounce: false, rules)
            if let f { H[i] = Hit(t: H[i].t, who: H[i].who, node: H[i].node, flight: f) }
        }
        return H
    }

    private func settle(_ hits: [Hit], serve: Bool, _ S: [Sight]) {
        typealias R = RallyReader
        rallies += 1
        var H = hits
        // The last ball's own bounce can pass for one more hit. A real one, heard
        // or not, sends the ball back the other way.
        while H.count > 2, H.last!.node.p < 1.6, ending(H.last!, S, at: nil) == nil { H.removeLast() }
        H = retimed(retimed(H, S), S)
        // Each contact is shared by the flight that ends there and the one that
        // starts there: pull both to one point, then fit again.
        let meet = H.indices.map { i -> Vec? in
            let a = H[i].flight, b = i + 1 < H.count ? H[i + 1].flight : nil
            guard let a, let b else { return a?.end ?? b?.start }
            let wa = a.good * a.seen / (0.5 + a.rms), wb = b.good * b.seen / (0.5 + b.rms)
            let sum: Vec = a.end * wa + b.start * wb
            return sum / max(1e-9, wa + wb)
        }
        var F = [Flight?](repeating: nil, count: H.count)
        for i in 0..<(H.count - 1) {
            guard let old = H[i + 1].flight, let a = meet[i], let b = meet[i + 1] else { continue }
            let T = H[i + 1].t - H[i].t, tight = Vec(1, 1, 0.9)
            let g = BallFlight.best(R.between(S, H[i].t, H[i + 1].t), T, Reach(p: a, s: tight), Reach(p: b, s: tight),
                                    frames: max(1, Int((T * R.fps).rounded()) - 1), hints: old.landT.map { [$0] } ?? [],
                                    mustBounce: serve && i < rules.mustBounce, rules)
            F[i] = g.map { $0.rms < old.rms + 1.2 ? $0 : old } ?? old
        }
        let lastAim = ending(H.last!, S, at: H.count > 1 ? F[H.count - 2]?.end : nil)
        let shots = H.indices.map { i -> BallShot in
            let h = H[i], f = i < H.count - 1 ? F[i] : lastAim?.flight, inn = i > 0 ? F[i - 1] : nil
            let ok = f.map { $0.rms < 5 && $0.good > 0.6 && $0.seen > 0.3 } ?? false
            let m = ok ? BallFlight.margins(f!) : nil
            var start = ok ? f!.start : (inn.map { $0.rms < 5 } ?? false ? inn!.end : nil)
            // Below the floor, out of reach or on the wrong side of the net was misread.
            if let s = start, s.z < 0.05 || s.z > 11 || abs(s.x) > rules.halfW + 9 || abs(s.y) > rules.halfL + 14 || s.y * h.who.side < -0.8 { start = nil }
            var land: Spot2?, margin = 0.0, aimed = false, ghost: [Spot2] = [], rest: [Vec] = []
            if ok, let f {
                if let l = f.land { land = l; margin = max(0.2, (m?.land ?? 0.8) * 2) }
                else if let a = BallFlight.aim(f), let e = a.err, e < 5 {
                    land = a.at; margin = max(0.3, e * 2); aimed = i < H.count - 1
                    let k = Double(a.path.count - 1)
                    let from = min(a.t, f.seconds), n = max(1, Int(((a.t - from) / BallShot.arcStep).rounded(.up)))
                    if a.t - from > 0.02 {
                        rest = (0...n).map { q in
                            let u = min(k, max(0, (from + (a.t - from) * Double(q) / Double(n)) / a.t * k)), i = min(a.path.count - 2, Int(u))
                            let p: Vec = a.path[i], q: Vec = a.path[i + 1]
                            return p + (q - p) * (u - Double(i))
                        }
                    }
                    ghost = [Spot2(f.end.x, f.end.y)] + a.path.enumerated().filter { Double($0.offset) * a.t / k > f.seconds }.map { Spot2($0.element.x, $0.element.y) }
                }
            }
            if let l = land, l.y * h.who.side > 0 || abs(l.x) > rules.halfW + 12 || abs(l.y) > rules.halfL + 16 { land = nil; ghost = []; rest = []; aimed = false }
            let steps = ok ? max(3, Int((f!.seconds * 15).rounded())) : 0
            let path = ok ? (0...steps).map { k -> Spot2 in let p = f!.at(f!.seconds * Double(k) / Double(steps)); return Spot2(p.x, p.y) } : []
            let arc = ok ? (0...max(1, Int((f!.seconds / BallShot.arcStep).rounded()))).map { f!.at(min(f!.seconds, Double($0) * BallShot.arcStep)) } : []
            let people = Seat.allCases.flatMap { s -> [Double] in
                at(s, h.t).map { [Double(s.rawValue), ($0.x * 10).rounded() / 10, ($0.y * 10).rounded() / 10] } ?? []
            }
            let mph = ok && (m?.mph ?? 99) < 25 ? f!.mph : nil
            let number = serve ? i + 1 : i + 2
            return BallShot(rally: rallies, number: number, date: Date(), t: h.t, near: h.who.isNear,
                            kind: name(number, at: start ?? at(h.who, h.t).map { Vec($0.x, $0.y, 2.6) }, mph: mph, flight: ok ? f : nil, incoming: inn, land: land),
                            from: start.map { Spot2($0.x, $0.y) }, height: start?.z, land: land, aimed: aimed, margin: margin,
                            call: land.map { rules.call($0, margin: margin) }, mph: mph, mphMargin: mph == nil ? nil : max(1, (m?.mph ?? 0) * 2),
                            path: path, ghost: ghost, arc: arc.isEmpty ? nil : BallShot.pack(arc), rest: rest.isEmpty ? nil : BallShot.pack(rest), people: people)
        }
        onRally(shots)
    }

    private func name(_ n: Int, at p: Vec?, mph: Double?, flight f: Flight?, incoming: Flight?, land: Spot2?) -> BallShot.Kind {
        let top = f.map { f in (0...12).map { f.at(f.seconds * Double($0) / 12).z }.max()! } ?? 0
        if n == 1 { return .serve }
        if n == 2 { return .return }
        guard let p else { return .shot }
        let air = incoming.map { $0.rms < 6 && $0.land == nil } ?? false, depth = abs(p.y)
        if rules.sport == .tennis {
            if p.z > 7 { return .overhead }
            if top > 14 { return .lob }
            return air ? .volley : (incoming == nil ? .shot : .groundstroke)
        }
        if p.z > 6.3 { return .overhead }
        if top > 11, land.map({ abs($0.y) > 12 }) ?? true { return .lob }
        guard let mph else { return .shot }
        let short = land.map { abs($0.y) <= 9 } ?? false
        if depth <= rules.front + 4 { return mph <= 22 && short ? .dink : (air ? .volley : (mph >= 28 ? .drive : .dink)) }
        return short ? .drop : (mph >= 24 ? .drive : (air ? .volley : .drop))
    }

    /// What became of the last ball, tried over a few lengths of flight.
    private func ending(_ h: Hit, _ S: [Sight], at p: Vec?) -> (flight: Flight, x: Double)? {
        guard let w = p ?? at(h.who, h.t).map({ Vec($0.x, $0.y - h.who.side * 1.4, 2.7) }) else { return nil }
        let A = Reach(p: w, s: p == nil ? Vec(2.6, 2, 1.6) : Vec(1, 1, 0.9))
        var best: (flight: Flight, x: Double)?
        for T in [0.3, 0.45, 0.65, 0.9, 1.2, 1.5] {
            let Q = RallyReader.between(S, h.t, h.t + T), B = Reach(p: Vec(w.x, -h.who.side * rules.halfL * 0.55, 1.5), s: Vec(30, 40, 9))
            for b in [nil, 0.4, 0.7, 0.9] as [Double?] {
                if b != nil, T < 0.45 { continue }
                guard let f = BallFlight.fit(Q, T, A, B, bounce: b.map { $0 * T }, frames: Int((T * 30).rounded()), rules), f.n >= 5 else { continue }
                let x = f.rms / 3 + 2.4 * (1 - f.good) + 1.2 * (1 - f.seen) - 0.9 * T + (f.velocity.y * h.who.side > 0 ? 3 : 0)
                if x < best?.x ?? 1e9 { best = (f, x) }
            }
        }
        guard let b = best, b.flight.rms <= 7, b.flight.good >= 0.45, b.flight.velocity.y * h.who.side < 0 else { return nil }
        return b
    }

    // MARK: Right now

    /// The ball's path over the last moments, as shares of the picture with a
    /// top-left origin.
    func trail(_ seconds: Double) -> [(t: Double, x: Double, y: Double)] {
        let H = BallLinker.W / aspect, b = RallyReader.frame(now)
        return ball.path(b - RallyReader.frame(seconds), b).map { (Double($0.i) / RallyReader.fps, $0.x / BallLinker.W, $0.y / H) }
    }

    /// Where the ball in the air is heading. Nothing is said while the margin is
    /// wide, which with one camera is most of the way there.
    struct Heading { let at: Spot2; let margin: Double; let call: BallRules.Call; let path: [Vec]; let mph: Double }
    func heading() -> Heading? {
        guard let h = lastHit else { return nil }
        let T = now - h.t
        guard T >= 0.15, T <= 1.6 else { return nil }
        let a = RallyReader.frame(h.t), b = RallyReader.frame(now)
        let path = Dictionary(ball.path(a, b).map { ($0.i, $0) }, uniquingKeysWith: { p, _ in p })
        let known = h.flight.flatMap { $0.rms < 5 ? $0.end : nil }
        guard let w = known ?? at(h.who, h.t).map({ Vec($0.x, $0.y - h.who.side * 1.4, 2.7) }) else { return nil }
        let A = Reach(p: w, s: known == nil ? Vec(2.6, 2, 1.6) : Vec(1, 1, 0.9))
        let B = Reach(p: Vec(w.x, -h.who.side * rules.halfL * 0.55, 3), s: Vec(30, 40, 12))
        guard let f = BallFlight.fit(RallyReader.between(sights(a, b, path), h.t, now), T, A, B, bounce: nil,
                                     frames: max(1, Int((T * 30).rounded())), rules),
              f.n >= 5, f.rms <= 5, f.good >= 0.6, f.velocity.y * h.who.side < 0,
              let g = BallFlight.aim(f), let e = g.err else { return nil }
        let margin = max(0.4, e * 2)
        guard g.t - T > 0.03, margin <= 8, g.at.y * h.who.side < 0 else { return nil }
        let k = Double(g.path.count - 1)
        return Heading(at: g.at, margin: margin, call: rules.call(g.at, margin: margin),
                       path: g.path.enumerated().filter { Double($0.offset) * g.t / k >= T - 0.05 }.map(\.element), mph: f.mph)
    }
}
