import Foundation

/// Ball flight, worked out from what one camera sees.
///
/// Gravity, air drag and at most one bounce. Given two moments of contact it finds
/// the one real flight that explains every sighting of the ball between them, and
/// from that come the speed off the racket, where the ball landed, and where a
/// ball hit out of the air would have come down.
///
/// Carried over from Whose Point, where it was tuned on a checked match. Plain
/// Foundation on purpose: scripts/ball-test runs this exact file.
///
/// Places are in feet with the middle of the net at 0,0: x across, y along (the
/// near end is negative), z up.
typealias Vec = SIMD3<Double>

extension SIMD3 where Scalar == Double {
    var length: Double { (x * x + y * y + z * z).squareRoot() }
    func dot(_ o: Vec) -> Double { x * o.x + y * o.y + z * o.z }
    var unit: Vec { self / Swift.max(length, 1e-12) }
}

struct Spot2: Equatable, Codable {
    var x: Double, y: Double
    init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    func distance(_ o: Spot2) -> Double { ((x - o.x) * (x - o.x) + (y - o.y) * (y - o.y)).squareRoot() }
}

/// What differs between the two games: the court, the net and the ball itself.
struct BallRules {
    let sport: CourtSport
    let halfW, halfL: Double
    /// Feet from the net to the kitchen line, or to the service line in tennis.
    let front: Double
    let netMid, netPost: Double
    /// Speed lost to air, per foot. A pickleball is light and full of holes.
    let drag: Double
    let radius: Double
    /// How much speed is kept in a bounce, up and along, and how much that varies.
    let up, along: Double
    /// Feet a second nothing goes faster than.
    let limit: Double
    /// Shots at the start of a rally that have to bounce before they are played.
    let mustBounce: Int

    static func of(_ s: CourtSport) -> BallRules {
        s == .tennis
            ? BallRules(sport: s, halfW: 18, halfL: 39, front: 21, netMid: 3, netPost: 3.5, drag: 0.0060,
                        radius: 0.11, up: 0.75, along: 0.68, limit: 215, mustBounce: 1)
            : BallRules(sport: s, halfW: 10, halfL: 22, front: 7, netMid: 34.0 / 12, netPost: 3, drag: 0.0125,
                        radius: 0.121, up: 0.64, along: 0.75, limit: 130, mustBounce: 2)
    }
    func netHeight(_ x: Double) -> Double { netMid + (netPost - netMid) * min(1, abs(x) / halfW) }

    enum Call: String, Codable { case `in`, out, close }
    /// In, out, or too close to say given the margin. A ball on the line is in.
    func call(_ p: Spot2, margin: Double) -> Call {
        let over = max(abs(p.x) - halfW, abs(p.y) - halfL) - radius
        return over > margin ? .out : (over < -margin ? .in : .close)
    }
}

/// The camera a found court implies, in the picture size the court was found at.
struct CourtCamera {
    let width, height, focal: Double
    let centre: Vec
    private let right, down, forward: Vec

    init?(_ fit: CourtFit, width: Double, height: Double) {
        self.width = width; self.height = height; focal = fit.focal
        let h = fit.h, cx = width / 2, cy = height / 2, f = fit.focal
        guard h.count == 9, f > 1 else { return nil }
        var a = Vec((h[0] - cx * h[6]) / f, (h[3] - cy * h[6]) / f, h[6])
        var b = Vec((h[1] - cx * h[7]) / f, (h[4] - cy * h[7]) / f, h[7])
        a = a.unit
        b = (b - a.dot(b) * a).unit
        var c = Vec(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
        if c.y > 0 { c = -c }   // the court's up points to the top of the picture
        right = Vec(a.x, b.x, c.x); down = Vec(a.y, b.y, c.y); forward = Vec(a.z, b.z, c.z)
        centre = Vec(fit.camera.x - fit.sport.width / 2, fit.camera.y - fit.sport.depth / 2, fit.camera.z)
    }

    /// The direction a pixel looks in.
    func ray(_ u: Double, _ v: Double) -> Vec {
        (right * ((u - width / 2) / focal) + down * ((v - height / 2) / focal) + forward).unit
    }
    func pixel(_ p: Vec) -> (x: Double, y: Double)? {
        let d = p - centre, w = forward.dot(d)
        guard w > 0.1 else { return nil }
        return (width / 2 + focal * right.dot(d) / w, height / 2 + focal * down.dot(d) / w)
    }
}

/// One frame: seconds, where the camera is, and every spot that might be the ball
/// as a direction. The first `lead` of them belong to a joined-up path.
struct Sight {
    var t: Double
    let centre: Vec
    let focal: Double
    let rays: [Vec]
    let lead: Int
}

/// Where a hitter could have met the ball, and how loosely.
struct Reach { let p: Vec; let s: Vec }

struct Flight {
    /// Pixels between the fitted path and the sightings, typical.
    let rms: Double
    /// Share of the sightings that fit, and of the frames that had one.
    let good, seen: Double
    let n: Int
    let start, velocity: Vec
    let seconds: Double
    let land: Spot2?
    let landT: Double?
    /// Height when crossing the net and where; nil if it never crossed.
    let netZ, netX: Double?
    let end: Vec
    let cost: Double
    fileprivate let hessian: [Double]
    fileprivate let q: [Double]
    fileprivate let track: [Double]
    fileprivate let steps: Int
    let rules: BallRules

    func at(_ t: Double) -> Vec {
        let p = BallFlight.point(track, steps, t)
        return Vec(p.x, p.y, max(rules.radius, p.z))
    }
    /// The same flight run a little past either end.
    func beyond(_ t: Double) -> Vec {
        if t >= 0, t <= seconds { return at(t) }
        if t < 0 {
            let fall = BallFlight.g / 2 * t * t
            return Vec(start.x + velocity.x * t, start.y + velocity.y * t, start.z + velocity.z * t - fall)
        }
        let a = at(seconds - 0.05), b = at(seconds), u = t - seconds, k = u / 0.05
        let fall = BallFlight.g / 2 * u * (u + 0.05)
        return Vec(b.x + (b.x - a.x) * k, b.y + (b.y - a.y) * k, b.z + (b.z - a.z) * k - fall)
    }
    /// Launch speed in miles an hour, over the first sixth of a second.
    var mph: Double {
        let T = min(0.17, seconds)
        return (at(0) - at(T)).length / T * 0.681818
    }
}

/// Where a ball reaches the floor if nobody touches it. `err` is one spread in feet.
struct Aim { let at: Spot2; let t: Double; let err: Double?; let path: [Vec] }

enum BallFlight {
    static let g = 32.17
    private static let dt = 1.0 / 120
    private static let room = 520

    // MARK: Flying it forward

    /// Steps the ball forward. `tb` is when it touched the floor, or -1.
    private static func fly(_ q: [Double], _ T: Double, kick: Bool, _ r: BallRules,
                            _ out: inout [Double]) -> (n: Int, tb: Double, twice: Bool) {
        let n = min(room, Int((T / dt).rounded(.up)) + 2)
        var x = q[0], y = q[1], z = q[2], vx = q[3], vy = q[4], vz = q[5], tb = -1.0, twice = false
        let drag = r.drag, rad = r.radius
        out.withUnsafeMutableBufferPointer { o in
            for i in 0..<n {
                o[i * 3] = x; o[i * 3 + 1] = y; o[i * 3 + 2] = z
                let s = drag * (vx * vx + vy * vy + vz * vz).squareRoot()
                vx -= s * vx * dt; vy -= s * vy * dt; vz -= (s * vz + g) * dt
                x += vx * dt; y += vy * dt; z += vz * dt
                if z < rad, vz < 0 {
                    if !kick { continue }   // tried without a bounce: it may dip under and pay for it
                    if tb >= 0 { twice = true; z = rad; vz = -vz * 0.6; continue }
                    tb = Double(i + 1) * dt
                    z = 2 * rad - z; vz = -vz * q[6]; vx *= q[7]; vy *= q[8]
                }
            }
        }
        return (n, tb, twice)
    }

    fileprivate static func point(_ o: [Double], _ n: Int, _ t: Double) -> Vec {
        let u = min(Double(n) - 1.001, max(0, t / dt)), i = Int(u), a = u - Double(i)
        return o.withUnsafeBufferPointer { o in
            Vec(o[i * 3] * (1 - a) + o[i * 3 + 3] * a, o[i * 3 + 1] * (1 - a) + o[i * 3 + 4] * a,
                o[i * 3 + 2] * (1 - a) + o[i * 3 + 5] * a)
        }
    }
    private static var blank: [Double] { [Double](repeating: 0, count: 3 * room + 6) }

    // MARK: A first guess that can't get stuck

    /// Without air drag the whole flight is a set of straight-line equations once
    /// the landing time is given, so this solves them and adds the drag back in.
    struct Guess { let q: [Double]; let after: Vec?; let score: Double; let tb: Double? }

    static func straight(_ S: [Sight], _ T: Double, _ a: Reach, _ b: Reach, tb: Double?, rounds: Int,
                         _ rules: BallRules) -> Guess? {
        let P = tb == nil ? 6 : 9
        var x: [Double]?, hold = [Double](repeating: 0, count: 6), score = 0.0
        func pos(_ v: [Double], _ t: Double, _ k: Int) -> Double {
            let gg = k == 2 ? -g / 2 : 0
            guard let tb, t > tb else { return v[k] + v[3 + k] * t + (gg - hold[k]) * t * t }
            let u = t - tb
            return v[k] + v[3 + k] * tb + (gg - hold[k]) * tb * tb + v[6 + k] * u + (gg - hold[3 + k]) * u * u
        }
        var A = [Double](repeating: 0, count: 81), G = [Double](repeating: 0, count: 9), row = [Double](repeating: 0, count: 9)
        func add(_ r: Double, _ w: Double) {
            let W = w * w
            for i in 0..<P where row[i] != 0 {
                G[i] += W * row[i] * r
                for j in 0..<P { A[i * P + j] += W * row[i] * row[j] }
            }
        }
        func clear() { for i in 0..<9 { row[i] = 0 } }
        let scales = [90.0, 40, 16, 8, 6, 5]
        for it in 0..<rounds {
            for i in 0..<81 { A[i] = 0 }
            for i in 0..<9 { G[i] = 0 }
            score = 0
            let sc = scales[min(it, 5)]
            for s in S {
                let t = s.t, m = t / T, late = tb.map { t > $0 } ?? false
                let p: Vec
                if let x { p = Vec(pos(x, t, 0), pos(x, t, 1), pos(x, t, 2)) }
                else {
                    p = Vec(a.p.x + (b.p.x - a.p.x) * m, a.p.y + (b.p.y - a.p.y) * m,
                            3 + (g / 2) * t * (T - t) * (tb == nil ? 1 : 0.4))
                }
                let d0 = p - s.centre
                var be = 1e9, k = 0, bu = 60.0
                if x == nil {
                    if s.lead == 0 { continue }
                    bu = max(4, d0.dot(s.rays[0])); be = 0
                } else {
                    for c in 0..<s.rays.count {
                        let u = d0.dot(s.rays[c])
                        let e = (d0 - s.rays[c] * u).length * s.focal / max(4, u) + (c < s.lead ? 0 : 2)
                        if e < be { be = e; k = c; bu = max(4, u) }
                    }
                }
                let d = s.rays[k], led = k < s.lead, q = (be / sc) * (be / sc), w = (led ? 1 : 0.5) / (1 + q)
                if led || q < 4 { score += log(1 + (be / 5) * (be / 5)) * (led ? 1 : 0.4) }
                if w < 0.02 { continue }
                let sw = s.focal / bu / 2 * w
                var h = (d.x * d.x + d.y * d.y).squareRoot(); if h == 0 { h = 1 }
                let U = Vec(-d.y / h, d.x / h, 0), V = Vec(-d.z * U.y, d.z * U.x, d.x * U.y - d.y * U.x)
                for N in [U, V] {
                    clear()
                    var r = N.dot(s.centre)
                    for c in 0..<3 {
                        let gg = c == 2 ? -g / 2 : 0
                        row[c] = N[c]
                        if !late { row[3 + c] = N[c] * t; r -= N[c] * (gg - hold[c]) * t * t }
                        else {
                            let tb = tb!, u = t - tb
                            row[3 + c] = N[c] * tb; row[6 + c] = N[c] * u
                            r -= N[c] * ((gg - hold[c]) * tb * tb + (gg - hold[3 + c]) * u * u)
                        }
                    }
                    add(r, sw)
                }
            }
            for c in 0..<3 {
                let gg = c == 2 ? -g / 2 : 0
                clear(); row[c] = 1; add(a.p[c], 1 / a.s[c])
                clear(); row[c] = 1
                var r = b.p[c]
                if let tb {
                    let u = T - tb
                    row[3 + c] = tb; row[6 + c] = u
                    r -= (gg - hold[c]) * tb * tb + (gg - hold[3 + c]) * u * u
                } else { row[3 + c] = T; r -= (gg - hold[c]) * T * T }
                add(r, 1 / b.s[c])
            }
            if let tb {
                clear(); row[2] = 1; row[5] = tb; add(rules.radius + (g / 2 + hold[2]) * tb * tb, 12)   // on the floor at the bounce
                clear(); row[8] = 1; row[5] = rules.up; add(rules.up * (g + 2 * hold[2]) * tb, 0.35)
                for c in 0..<2 {
                    clear(); row[6 + c] = 1; row[3 + c] = -rules.along
                    add(-rules.along * 2 * hold[c] * tb, 1 / max(4, 0.25 * abs(x?[3 + c] ?? 20)))
                }
            }
            for i in 0..<P { A[i * P + i] += 1e-9 }
            guard let sol = solve(Array(A[0..<(P * P)]), Array(G[0..<P]), P) else { return nil }
            x = sol
            func held(_ v: Vec) -> [Double] {
                let sp = v.length
                return [v.x, v.y, v.z].map { max(-60, min(60, rules.drag * sp * $0 / 2)) }
            }
            hold = held(Vec(sol[3], sol[4], sol[5] - (g / 2) * (tb ?? T)))
                + (tb == nil ? [0, 0, 0] : held(Vec(sol[6], sol[7], 0)))
        }
        guard let x else { return nil }
        for c in 0..<3 {
            let u = (x[c] - a.p[c]) / a.s[c], v = (pos(x, T, c) - b.p[c]) / b.s[c]
            score += 0.5 * u * u + 0.5 * v * v
        }
        // A real shot starts above the floor, clears the net and lands beyond it.
        score += 6 * max(0, 0.3 - x[2])
        let y0 = x[1], y1 = pos(x, tb ?? T, 1)
        if y0 * y1 > 0 { score += tb == nil ? 25 : 14 }
        else {
            var lo = 0.0, hi = tb ?? T
            for _ in 0..<12 { let m = (lo + hi) / 2; if pos(x, m, 1) * y0 > 0 { lo = m } else { hi = m } }
            score += 9 * max(0, rules.netMid + 0.07 - pos(x, lo, 2))
        }
        return Guess(q: Array(x[0..<6]), after: tb == nil ? nil : Vec(x[6], x[7], x[8]), score: score, tb: tb)
    }

    // MARK: The careful fit

    static func fit(_ S: [Sight], _ T: Double, _ a: Reach, _ b: Reach, bounce: Double?, frames: Int,
                    guess: Guess? = nil, _ rules: BallRules) -> Flight? {
        guard S.reduce(0, { $0 + $1.lead }) >= 3, T >= 0.12, T <= 4 else { return nil }
        let kick = bounce != nil, P = kick ? 9 : 6, N0 = S.count
        guard let g0 = guess ?? straight(S, T, a, b, tb: bounce, rounds: 5, rules) else { return nil }
        var q = g0.q
        if kick, let tb = bounce, let w = g0.after {
            let vz = q[5] - g * tb
            func share(_ n: Double, _ d: Double, _ m: Double, _ lo: Double, _ hi: Double) -> Double {
                abs(d) < 1.5 ? m : max(lo, min(hi, n / d))
            }
            let k = 1 / (1 + rules.drag * (q[3] * q[3] + q[4] * q[4]).squareRoot() * tb)
            q += [share(w.z, -vz, rules.up, 0.4, 0.8), share(w.x, q[3] * k, rules.along, 0.35, 1.15),
                  share(w.y, q[4] * k, rules.along, 0.35, 1.15)]
        }
        func fast(_ q: [Double]) -> Double { Vec(q[3], q[4], q[5]).length }
        guard fast(q) <= rules.limit else { return nil }
        let step = [0.02, 0.02, 0.02, 0.05, 0.05, 0.05, 0.01, 0.01, 0.01]
        let prior = [rules.up, rules.along, rules.along], loose = [0.1, 0.22, 0.22]
        let R = N0 * 3 + 6 + (kick ? 3 : 0) + 1
        var r = [Double](repeating: 0, count: R), r2 = r, J = [Double](repeating: 0, count: R * P)
        var w = [Double](repeating: 0, count: N0), use = [Int](repeating: 0, count: N0)
        var buf = blank, nud = blank

        /// Picks the spot nearest the current path in each frame; nothing close
        /// enough means the ball wasn't seen there.
        func choose(_ n: Int, _ gate: Double) {
            for i in 0..<N0 {
                let s = S[i], d0 = point(buf, n, s.t) - s.centre
                var be = 1e9, k = 0
                for c in 0..<s.rays.count {
                    let u = d0.dot(s.rays[c])
                    let e = (d0 - s.rays[c] * u).length * s.focal / max(4, u) - (c < s.lead ? 1.5 : 0)
                    if e < be { be = e; k = c }
                }
                use[i] = k
                let z = max(0, be) / 3.2
                w[i] = be > gate ? 0 : (k < s.lead ? 1 : 0.6) / (1 + z * z).squareRoot()
            }
        }
        func resid(_ p: [Double], _ o: inout [Double], _ res: inout [Double]) -> (n: Int, tb: Double, twice: Bool) {
            let m = fly(p, T, kick: kick, rules, &o)
            var k = 0
            for i in 0..<N0 {
                if w[i] == 0 { res[k] = 0; res[k + 1] = 0; res[k + 2] = 0; k += 3; continue }
                let s = S[i], d = s.rays[use[i]], v = point(o, m.n, s.t) - s.centre, u = v.dot(d)
                let e = (v - d * u) * (s.focal / max(4, u) / 2 * w[i])   // 2 pixels = one unit
                res[k] = e.x; res[k + 1] = e.y; res[k + 2] = e.z; k += 3
            }
            let last = point(o, m.n, T)
            for c in 0..<3 { res[k] = (p[c] - a.p[c]) / a.s[c]; k += 1 }
            for c in 0..<3 { res[k] = (last[c] - b.p[c]) / b.s[c]; k += 1 }
            if kick { for c in 0..<3 { res[k] = (p[6 + c] - prior[c]) / loose[c]; k += 1 } }
            res[k] = m.twice ? 3 : (kick && m.tb < 0 ? 4 : 0)
            return m
        }
        func total(_ x: [Double]) -> Double { x.reduce(0) { $0 + $1 * $1 } }

        var m = fly(q, T, kick: kick, rules, &buf), lam = 0.02, H: [Double] = []
        let gates = [30.0, 18, 11, 8, 8, 8]
        for it in 0..<gates.count {
            choose(m.n, gates[it])
            m = resid(q, &buf, &r)
            var best = total(r), moved = false
            for _ in 0..<(it > 2 ? 2 : 1) {
                for c in 0..<P {
                    var p = q; p[c] += step[c]
                    _ = resid(p, &nud, &r2)
                    for i in 0..<R { J[i * P + c] = (r2[i] - r[i]) / step[c] }
                }
                var M0 = [Double](repeating: 0, count: P * P), gr = [Double](repeating: 0, count: P)
                for i in 0..<R {
                    for c in 0..<P {
                        let j = J[i * P + c]
                        if j == 0 { continue }
                        gr[c] -= j * r[i]
                        for d in c..<P { M0[c * P + d] += j * J[i * P + d] }
                    }
                }
                for c in 0..<P { for d in 0..<c { M0[c * P + d] = M0[d * P + c] } }
                H = M0
                var ok = false, tries = 0
                while tries < 4, !ok {
                    tries += 1
                    var M = M0
                    for c in 0..<P { M[c * P + c] = M[c * P + c] * (1 + lam) + 1e-9 }
                    guard let d = solve(M, gr, P) else { lam *= 6; continue }
                    var p = zip(q, d).map { $0 + $1 }
                    if kick {
                        p[6] = min(0.85, max(0.35, p[6]))
                        p[7] = min(1.25, max(0.25, p[7])); p[8] = min(1.25, max(0.25, p[8]))
                    }
                    let m2 = resid(p, &nud, &r2), e = total(r2)
                    if e < best {
                        if best - e > 1e-3 * best { moved = true }
                        q = p; best = e; m = m2; swap(&r, &r2); swap(&buf, &nud)
                        lam = max(1e-4, lam / 4); ok = true
                    } else { lam *= 6 }
                }
                if !ok { break }
            }
            if !moved, it > 2 { break }
        }
        guard fast(q) <= rules.limit + 5 else { return nil }

        var se = 0.0, on = 0, off = 0, low = 0.0
        for i in 0..<N0 {
            if w[i] == 0 { if S[i].lead > 0 { off += 1 }; continue }
            let s = S[i], d = s.rays[use[i]], v = point(buf, m.n, s.t) - s.centre, u = v.dot(d)
            let e = (v - d * u).length * s.focal / max(4, u)
            se += e * e; on += 1
        }
        guard on >= 3 else { return nil }
        let rms = (se / Double(on)).squareRoot(), end = point(buf, m.n, T)
        func away(_ p: Vec, _ c: Reach) -> Double { ((p - c.p) / c.s).length }
        let e0 = away(Vec(q[0], q[1], q[2]), a), e1 = away(end, b)
        var netZ: Double?, netX: Double?
        for i in 0..<min(m.n - 1, Int((T / dt).rounded(.up))) {
            let y0 = buf[i * 3 + 1], y1 = buf[i * 3 + 4]
            low = min(low, buf[i * 3 + 2])
            if netZ == nil, y0 * y1 <= 0, y0 != y1 {
                let u = y0 / (y0 - y1)
                netZ = buf[i * 3 + 2] * (1 - u) + buf[i * 3 + 5] * u
                netX = buf[i * 3] * (1 - u) + buf[i * 3 + 3] * u
            }
        }
        var pen = max(0, -low - 0.25) * 4
        if let netZ, let netX { if abs(netX) < rules.halfW + 1 { pen += max(0, rules.netHeight(netX) + 0.05 - netZ) * 1.6 } }
        else { pen += 3 }
        if m.twice { pen += 3 }
        if kick, m.tb < 0 { pen += 1.5 }
        let fr = Double(max(1, frames)), landT = kick && m.tb >= 0 && m.tb <= T ? m.tb : nil
        let cost = rms / 3 + 0.2 * (min(6, e0) + min(6, e1)) + 3.2 * Double(off) / fr
            + max(0, 1 - Double(on + off) / fr) + pen + (kick ? 0.2 : 0)
        let land = landT.map { t -> Spot2 in let p = point(buf, m.n, t); return Spot2(p.x, p.y) }
        return Flight(rms: rms, good: Double(on) / Double(on + off), seen: min(1, Double(on) / fr), n: on,
                      start: Vec(q[0], q[1], q[2]), velocity: Vec(q[3], q[4], q[5]), seconds: T,
                      land: land, landT: landT, netZ: netZ, netX: netX, end: end, cost: cost,
                      hessian: H, q: q, track: buf, steps: m.n, rules: rules)
    }

    /// The best flight between two contacts: in the air first, then with a bounce
    /// at each likely moment.
    static func best(_ S: [Sight], _ T: Double, _ a: Reach, _ b: Reach, frames: Int, hints: [Double],
                     mustBounce: Bool, _ rules: BallRules) -> Flight? {
        guard S.reduce(0, { $0 + $1.lead }) >= 3, T >= 0.12, T <= 4 else { return nil }
        var o: [Flight] = []
        if !mustBounce, let air = straight(S, T, a, b, tb: nil, rounds: 5, rules),
           let f = fit(S, T, a, b, bounce: nil, frames: frames, guess: air, rules) {
            if f.cost < 0.75 { return f }
            o.append(f)
        }
        if T > 0.38 {
            var at = hints.filter { $0 > 0.12 && $0 < T - 0.02 }
            let gap = max(0.04, T / 26)
            var u = max(0.16, 0.28 * T)
            while u < T - 0.03 { if !at.contains(where: { abs($0 - u) < 0.02 }) { at.append(u) }; u += gap }
            let G = at.compactMap { straight(S, T, a, b, tb: $0, rounds: 4, rules) }.sorted { $0.score < $1.score }
            var top: [Guess] = []
            for g in G where top.count < 3 && top.allSatisfy({ abs($0.tb! - g.tb!) > 0.06 }) { top.append(g) }
            for g in top {
                if let f = fit(S, T, a, b, bounce: g.tb, frames: frames, guess: g, rules) {
                    o.append(f)
                    if f.cost < 0.8 { break }
                }
            }
        }
        return o.min { $0.cost < $1.cost }
    }

    // MARK: Margins and targets

    /// How the fitted numbers could wobble together, from how tightly the
    /// sightings pin the flight down.
    private static func wobble(_ f: Flight) -> (([Double]) -> Double)? {
        let P = f.q.count
        guard f.hessian.count == P * P else { return nil }
        var M = f.hessian
        for i in 0..<P { M[i * P + i] += 1e-9 }
        var V: [[Double]] = []
        for c in 0..<P {
            var e = [Double](repeating: 0, count: P); e[c] = 1
            guard let x = solve(M, e, P) else { return nil }
            V.append(x)
        }
        let s = max(1, f.rms / 2)
        return { a in
            var t = 0.0
            for i in 0..<a.count { for j in 0..<a.count { t += a[i] * a[j] * V[i][j] } }
            return max(0, t).squareRoot() * s
        }
    }

    /// One spread for the speed in mph and for the landing spot in feet.
    static func margins(_ f: Flight) -> (mph: Double, land: Double?) {
        guard let g = wobble(f) else { return (99, nil) }
        let v = f.velocity / max(f.velocity.length, 1e-6)
        return (g([0, 0, 0, v.x, v.y, v.z]) * 0.6818, f.land.flatMap { spill(f, g, $0, f.seconds + 0.3) })
    }

    private static func spill(_ f: Flight, _ g: ([Double]) -> Double, _ at: Spot2, _ T: Double) -> Double? {
        let kick = f.q.count > 6 ? Array(f.q[6...]) : [f.rules.up, f.rules.along, f.rules.along]
        var o = blank, X: [Double] = [], Y: [Double] = []
        for c in 0..<6 {
            var p = Array(f.q[0..<6]) + kick
            p[c] += 0.05
            let m = fly(p, T, kick: true, f.rules, &o)
            if m.tb < 0 { return nil }
            let e = point(o, m.n, m.tb)
            X.append((e.x - at.x) / 0.05); Y.append((e.y - at.y) / 0.05)
        }
        let x = g(X), y = g(Y)
        return (x * x + y * y).squareRoot()
    }

    static func drop(_ p: Vec, _ v: Vec, _ rules: BallRules) -> Aim? {
        var o = blank
        let T = 4.2, m = fly([p.x, p.y, p.z, v.x, v.y, v.z, rules.up, rules.along, rules.along], T, kick: true, rules, &o)
        guard m.tb >= 0, m.tb <= T else { return nil }
        let K = max(3, Int((m.tb * 15).rounded(.up)))
        let path = (0...K).map { k -> Vec in
            var q = point(o, m.n, m.tb * Double(k) / Double(K)); q.z = max(rules.radius, q.z); return q
        }
        let e = point(o, m.n, m.tb)
        return Aim(at: Spot2(e.x, e.y), t: m.tb, err: nil, path: path)
    }

    /// A fitted flight carried on to the floor, past the racket that cut it off.
    static func aim(_ f: Flight) -> Aim? {
        guard let d = drop(f.start, f.velocity, f.rules) else { return nil }
        return Aim(at: d.at, t: d.t, err: wobble(f).flatMap { spill(f, $0, d.at, min(4.2, d.t + 0.4)) }, path: d.path)
    }

    private static func solve(_ m: [Double], _ v: [Double], _ n: Int) -> [Double]? {
        var a = m, b = v
        for c in 0..<n {
            var p = c
            for r in (c + 1)..<max(n, c + 1) where abs(a[r * n + c]) > abs(a[p * n + c]) { p = r }
            if abs(a[p * n + c]) < 1e-14 { return nil }
            if p != c {
                for k in c..<n { a.swapAt(p * n + k, c * n + k) }
                b.swapAt(p, c)
            }
            for r in (c + 1)..<max(n, c + 1) {
                let f = a[r * n + c] / a[c * n + c]
                if f != 0 {
                    for k in c..<n { a[r * n + k] -= f * a[c * n + k] }
                    b[r] -= f * b[c]
                }
            }
        }
        for c in stride(from: n - 1, through: 0, by: -1) {
            for k in (c + 1)..<max(n, c + 1) { b[c] -= a[c * n + k] * b[k] }
            b[c] /= a[c * n + c]
        }
        return b
    }
}
