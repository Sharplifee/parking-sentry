import Foundation

/// A bright spot the ball model saw: place as a share of the picture (top-left
/// origin), how much of it there was, and how sure.
struct BallSpot { let x, y, mass, peak: Double

    /// The bright patches in one of the model's heat maps, strongest first.
    static func find(in heat: UnsafePointer<Float>, width w: Int, height h: Int) -> [BallSpot] {
        var seen = Set<Int>(), out: [BallSpot] = []
        for o in 0..<w * h where heat[o] > 0.2 && !seen.contains(o) {
            var todo = [o], s = 0.0, sx = 0.0, sy = 0.0, peak = 0.0
            seen.insert(o)
            while let k = todo.popLast() {
                let v = Double(heat[k]), x = k % w, y = k / w
                s += v; sx += v * Double(x); sy += v * Double(y); peak = max(peak, v)
                for b in max(0, y - 1)...min(h - 1, y + 1) { for a in max(0, x - 1)...min(w - 1, x + 1) {
                    let q = b * w + a
                    if heat[q] > 0.2, seen.insert(q).inserted { todo.append(q) }
                } }
            }
            out.append(BallSpot(x: (sx / s + 0.5) / Double(w), y: (sy / s + 0.5) / Double(h), mass: s, peak: peak))
        }
        return Array(out.sorted { $0.mass > $1.mass }.prefix(6))
    }
}

/// Joins single sightings into paths, leaving out logos, loose balls and other
/// courts. Fed picture by picture; picture numbers count thirtieths of a second.
///
/// Carried over from Whose Point. Distances are in a 960-wide picture.
final class BallLinker {
    struct Dot { let i: Int; let x, y, m: Double }
    static let W = 960.0
    private static let U = 1.5
    private let H: Double

    private final class Track {
        var dots: [Dot]
        private var weighed: (n: Int, w: [Double])?
        init(_ d: Dot) { dots = [d] }

        /// Hands, shoes and logos sit still or flicker; a ball in play is strong
        /// and moving. Summed over the dots around each one.
        var weights: [Double] {
            if let weighed, weighed.n == dots.count { return weighed.w }
            let n = dots.count
            let v = (0..<n).map { j -> Double in
                let a = dots[max(0, j - 2)], b = dots[min(n - 1, j + 2)]
                let s = hypot(b.x - a.x, b.y - a.y) / Double(max(1, b.i - a.i))
                return min(1, 0.15 + dots[j].m / 12) * min(1, 0.08 + s / (4 * BallLinker.U))
            }
            let w = (0..<n).map { j in v[max(0, j - 5)...min(n - 1, j + 5)].reduce(0, +) }
            weighed = (n, w)
            return w
        }
        var isBall: Bool {
            guard dots.count >= 4 else { return false }
            let xs = dots.map(\.x), ys = dots.map(\.y)
            return hypot(xs.max()! - xs.min()!, ys.max()! - ys.min()!) > 18 * BallLinker.U
        }
    }

    private var done: [Track] = []
    private var live: [Track] = []
    /// Every spot that wasn't a fixture of the scene, by picture.
    private(set) var raw: [Int: [Dot]] = [:]
    private var grid: [Int: (i: Int, n: Double)] = [:]

    init(aspect: Double) { H = BallLinker.W / max(0.2, aspect) }

    private func cell(_ x: Double, _ y: Double) -> (Int, Int) {
        (Int(x / (4 * BallLinker.U)), Int(y / (4 * BallLinker.U)))
    }

    func push(_ i: Int, _ seen: [BallSpot]) {
        var pts: [(dot: Dot, peak: Double)] = []
        for s in seen {
            let x = s.x * BallLinker.W, y = s.y * H, (cx, cy) = cell(x, y)
            // The same spot lit for ages is paint or a lost ball.
            var n = 0.0
            for a in -1...1 { for b in -1...1 {
                if let g = grid[(cx + a) * 4096 + cy + b] { n += max(0, g.n - Double(i - g.i) / 12) }
            } }
            let k = cx * 4096 + cy, g = grid[k]
            grid[k] = (i, (g.map { max(0, $0.n - Double(i - $0.i) / 12) } ?? 0) + 1)
            if n < 26 { pts.append((Dot(i: i, x: x, y: y, m: s.mass), s.peak)) }
        }
        raw[i] = pts.prefix(5).map(\.dot)
        var used = Set<Int>()
        for t in live.sorted(by: { $0.dots.count > $1.dots.count }) {
            let l = t.dots.last!, g = Double(i - l.i)
            guard g > 0 else { continue }
            var vx = 0.0, vy = 0.0
            if t.dots.count > 1 {
                let q = t.dots[max(0, t.dots.count - 3)], d = Double(l.i - q.i)
                vx = (l.x - q.x) / d; vy = (l.y - q.y) / d
            }
            let px = l.x + vx * g, py = l.y + vy * g
            let rad = (t.dots.count > 1 ? 14.0 : 26) * BallLinker.U * (1 + 0.5 * (g - 1)) + 0.55 * hypot(vx, vy) * g
            var bi = -1, bd = 1e9
            for (k, p) in pts.enumerated() where !used.contains(k) {
                let d = hypot(p.dot.x - px, p.dot.y - py)
                if d < rad, d / (0.3 + p.peak) < bd { bd = d / (0.3 + p.peak); bi = k }
            }
            if bi >= 0 { used.insert(bi); t.dots.append(pts[bi].dot) }
        }
        for (k, p) in pts.enumerated() where !used.contains(k) && p.peak > 0.4 { live.append(Track(p.dot)) }
        for t in live where i - t.dots.last!.i > 6 && t.isBall { done.append(t) }
        live.removeAll { i - $0.dots.last!.i > 6 }
    }

    /// One position per picture. Where paths overlap, the one moving like a ball
    /// right then wins.
    func path(_ a: Int, _ b: Int) -> [Dot] {
        let T = (done + live.filter(\.isBall)).filter { $0.dots.last!.i >= a && $0.dots[0].i <= b }
        var at: [Int: [(d: Dot, t: Int, w: Double)]] = [:]
        for (k, t) in T.enumerated() {
            let w = t.weights
            for (j, d) in t.dots.enumerated() where d.i >= a && d.i <= b { at[d.i, default: []].append((d, k, w[j])) }
        }
        var was = -1, out: [Dot] = []
        for i in at.keys.sorted() {
            var best = at[i]![0], bw = -1.0
            for q in at[i]! { let w = q.w + (q.t == was ? 0.8 : 0); if w > bw { bw = w; best = q } }
            was = best.t
            if best.w > 0.9 { out.append(best.d) }
        }
        return out
    }

    func trim(_ i: Int) {
        raw = raw.filter { $0.key >= i }
        done.removeAll { $0.dots.last!.i < i }
        if grid.count > 20_000 { grid = grid.filter { i - $0.value.i < 300 } }
    }

    struct Corner { let i: Int; let k: Double }
    /// Sharp turns: each is a racket, the floor, the net, a body or noise.
    static func corners(_ P: [Dot]) -> [Corner] {
        func line(_ q: ArraySlice<Dot>, _ i0: Int) -> (vx: Double, vy: Double, x: Double, y: Double)? {
            var n = 0.0, s = 0.0, ss = 0.0, x = 0.0, y = 0.0, sx = 0.0, sy = 0.0
            for p in q { let d = Double(p.i - i0); n += 1; s += d; ss += d * d; x += p.x; y += p.y; sx += d * p.x; sy += d * p.y }
            let D = n * ss - s * s
            return D == 0 ? nil : ((n * sx - s * x) / D, (n * sy - s * y) / D, (ss * x - s * sx) / D, (ss * y - s * sy) / D)
        }
        var out: [Corner] = []
        for j in P.indices {
            let i = P[j].i
            let a = P[max(0, j - 5)...j].drop { i - $0.i > 5 }
            let b = P[j..<min(P.count, j + 6)].prefix { $0.i - i <= 5 }
            guard a.count >= 3, b.count >= 3, let A = line(a, i), let B = line(b, i) else { continue }
            let k = hypot(B.vx - A.vx, B.vy - A.vy) / U
            if k > 1.3, hypot(B.x - A.x, B.y - A.y) < 10 * U { out.append(Corner(i: i, k: k)) }
        }
        var keep: [Corner] = []
        for c in out.sorted(by: { $0.k > $1.k }) where keep.allSatisfy({ abs($0.i - c.i) > 4 }) { keep.append(c) }
        return keep.sorted { $0.i < $1.i }
    }
}

/// Finds the sharp pop of a racket or paddle in the sound. Fed 16,000 samples a
/// second in pieces of any size, with the clock time of each piece.
final class PopFinder {
    struct Pop { let t, p: Double }
    static let rate = 16000.0
    private static let N = 256, hop = 48   // 3 ms steps
    private static let window = (0..<N).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(N)) }
    private static let cosT = (0..<N / 2).map { cos(2 * .pi * Double($0) / Double(N)) }
    private static let sinT = (0..<N / 2).map { -sin(2 * .pi * Double($0) / Double(N)) }
    private static let rev = (0..<N).map { i in (0..<8).reduce(0) { $0 | ((i >> $1) & 1) << (7 - $1) } }

    private(set) var pops: [Pop] = []
    private var buf: [Float] = []
    /// Clock time of the first sample in `buf`.
    private var start = 0.0
    private var hist = [[Double]](repeating: [Double](repeating: -20, count: 61), count: 2)
    private var n = 0
    private var onset: [(t: Double, v: Double)] = []
    private var re = [Double](repeating: 0, count: N), im = [Double](repeating: 0, count: N)

    func push(_ x: [Float], at t: Double) {
        let expected = start + Double(buf.count) / PopFinder.rate
        if buf.isEmpty || abs(t - expected) > 0.05 { buf = []; start = t; onset = [] }   // a gap in the sound
        buf += x
        let N = PopFinder.N
        var o = 0
        while o + N <= buf.count {
            spectrum(o)
            let e = [band(900, 2500), band(2500, 6500)]
            var s = 0.0
            for (k, v) in e.enumerated() {
                let was = hist[k][(n + 57) % 61], usual = hist[k].sorted()[30]
                s += (v > usual + 0.8 ? max(0, v - was) : 0) * (k == 0 ? 1 : 0.7)
                hist[k][n % 61] = v
            }
            n += 1
            onset.append((start + (Double(o) + Double(N) / 2) / PopFinder.rate, s))
            let c = onset.count - 21   // look 60 ms ahead before believing a peak
            if c >= 20, onset[c].v > 1.6 {
                let v = onset[c].v
                if (c - 20...c + 20).allSatisfy({ onset[$0].v < v || $0 == c || (onset[$0].v == v && $0 > c) }) {
                    pops.append(Pop(t: onset[c].t, p: v))
                }
            }
            if onset.count > 400 { onset.removeFirst(200) }
            o += PopFinder.hop
        }
        buf.removeFirst(o)
        start += Double(o) / PopFinder.rate
    }
    func trim(before t: Double) { pops.removeAll { $0.t < t } }

    private func spectrum(_ o: Int) {
        let N = PopFinder.N
        for i in 0..<N { let r = PopFinder.rev[i]; re[r] = Double(buf[o + i]) * PopFinder.window[i]; im[r] = 0 }
        var s = 2
        while s <= N {
            let h = s >> 1, st = N / s
            for a in stride(from: 0, to: N, by: s) { for k in 0..<h {
                let c = PopFinder.cosT[k * st], d = PopFinder.sinT[k * st], u = a + k, v = u + h
                let r = re[v] * c - im[v] * d, q = re[v] * d + im[v] * c
                re[v] = re[u] - r; im[v] = im[u] - q; re[u] += r; im[u] += q
            } }
            s <<= 1
        }
    }
    private func band(_ a: Double, _ b: Double) -> Double {
        let N = Double(PopFinder.N)
        var s = 0.0
        for k in Int((a * N / PopFinder.rate).rounded())..<Int((b * N / PopFinder.rate).rounded()) { s += re[k] * re[k] + im[k] * im[k] }
        return log(s / N + 1e-9)
    }
}
