import Foundation

/// A sport the camera can recognise from its court.
enum CourtSport: String, CaseIterable {
    case tennis, pickleball

    var title: String { self == .tennis ? "Tennis" : "Pickleball" }

    /// Outer lines, in feet. Both are fixed by the rules of the sport.
    var width: Double { self == .tennis ? 36 : 20 }
    var depth: Double { self == .tennis ? 78 : 44 }

    struct Line {
        let x0, y0, x1, y1: Double
        var alongX: Bool { y0 == y1 }
    }

    /// Every painted line. The net isn't one: it stands above the ground.
    var lines: [Line] {
        func across(_ y: Double, _ a: Double, _ b: Double) -> Line { Line(x0: a, y0: y, x1: b, y1: y) }
        func along(_ x: Double, _ a: Double, _ b: Double) -> Line { Line(x0: x, y0: a, x1: x, y1: b) }
        switch self {
        case .tennis:
            return [across(0, 0, 36), across(18, 4.5, 31.5), across(60, 4.5, 31.5), across(78, 0, 36),
                    along(0, 0, 78), along(4.5, 0, 78), along(18, 18, 60), along(31.5, 0, 78), along(36, 0, 78)]
        case .pickleball:
            return [across(0, 0, 20), across(15, 0, 20), across(29, 0, 20), across(44, 0, 20),
                    along(0, 0, 44), along(20, 0, 44), along(10, 0, 15), along(10, 29, 44)]
        }
    }
}

/// A court found in a picture: the sport, and how court feet map to pixels.
struct CourtFit {
    let sport: CourtSport
    /// Row-major 3x3, court feet to picture pixels (origin top-left).
    var h: [Double]
    /// Share of the visible painted lines that are really there in the picture.
    var coverage: Double
    /// Coverage with credit for explaining the other lines on the ground.
    var score: Double
    /// The camera, in court feet, third number is its height above the ground.
    var camera: (x: Double, y: Double, z: Double)
    var focal: Double

    /// The same court with its two ends swapped. Both are equally true.
    func turned() -> CourtFit {
        let w = sport.width, d = sport.depth, m = h
        var out = self
        out.h = [-m[0], -m[1], m[0] * w + m[1] * d + m[2], -m[3], -m[4], m[3] * w + m[4] * d + m[5],
                 -m[6], -m[7], m[6] * w + m[7] * d + m[8]]
        out.camera = (w - camera.x, d - camera.y, camera.z)
        return out
    }

    func project(_ x: Double, _ y: Double) -> (x: Double, y: Double)? {
        let w = h[6] * x + h[7] * y + h[8]
        guard w > 1e-9 else { return nil }
        return ((h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w)
    }
}

/// Finds a tennis or pickleball court in a grey picture with nothing marked by hand.
///
/// Painted lines are picked out, the strongest are paired into four-sided shapes,
/// and each shape is tried as every rectangle on both courts. What decides it is
/// geometry: a real camera can only see a rectangle of given proportions in
/// certain ways, and the two courts have different proportions, so the wrong
/// sport needs an impossible camera or puts lines where there is no paint.
///
/// Foundation only, so scripts/court-test can run this exact file on real footage.
final class CourtFitter {
    let width: Int, height: Int
    private var mask: [Bool] = []
    /// Distance in pixels to the nearest line pixel, capped.
    private var near: [UInt8] = []
    private static let cap = 6

    private struct Segment { let a, b, c: Double; let votes: Int }   // ax+by=c, unit normal
    private struct Rect { let x0, x1, y0, y1: Double; let sport: CourtSport }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    // MARK: Entry points

    /// Looks for a court from nothing. Two answers come back when both sports
    /// are painted on the same ground, best first; who is standing where then
    /// says which is being played.
    func find(_ gray: [UInt8]) -> [CourtFit] {
        guard gray.count == width * height else { return [] }
        for dark in [false, true] {
            findPaint(gray, dark: dark)
            let fits = search()
            if !fits.isEmpty { return fits }
        }
        return []
    }

    /// Follows a court already found, for a camera that has shifted a little.
    func follow(_ fit: CourtFit, in gray: [UInt8]) -> CourtFit? {
        guard gray.count == width * height else { return nil }
        for dark in [false, true] {
            findPaint(gray, dark: dark)
            if let f = polish(fit), f.coverage > 0.6 { return f }
        }
        return nil
    }

    // MARK: Paint

    /// Marks pixels brighter than the ground on both sides, which is what a
    /// painted line looks like whatever colour the court is.
    private func findPaint(_ gray: [UInt8], dark: Bool) {
        let w = width, h = height
        mask = [Bool](repeating: false, count: w * h)
        let sign = dark ? -1 : 1
        let reach = [max(3, w / 160), max(5, w / 80)]
        let edge = reach[1] + 1
        gray.withUnsafeBufferPointer { g in
            for y in edge..<(h - edge) {
                for x in edge..<(w - edge) {
                    let i = y * w + x, v = Int(g[i]) * sign
                    var hit = false
                    for d in reach where !hit {
                        for step in [d, d * w] {
                            let p = Int(g[i - step]) * sign, q = Int(g[i + step]) * sign
                            // The two sides should look alike, or it's an edge.
                            if v - p > 14, v - q > 14, abs(p - q) < max(24, (2 * v - p - q) / 2) { hit = true; break }
                        }
                    }
                    mask[i] = hit
                }
            }
        }
        // A crowd, a hedge or a fence is specks everywhere; paint is a thin line
        // with clear ground beside it. Anything too busy is dropped.
        let box = max(8, w / 64)
        var sum = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row: Int32 = 0
            for x in 0..<w {
                row += mask[y * w + x] ? 1 : 0
                sum[(y + 1) * (w + 1) + x + 1] = sum[y * (w + 1) + x + 1] + row
            }
        }
        let busy = Int32(Double((2 * box + 1) * (2 * box + 1)) * 0.34)
        for y in 0..<h { for x in 0..<w where mask[y * w + x] {
            let x0 = max(0, x - box), x1 = min(w, x + box + 1), y0 = max(0, y - box), y1 = min(h, y + box + 1)
            let n = sum[y1 * (w + 1) + x1] - sum[y0 * (w + 1) + x1] - sum[y1 * (w + 1) + x0] + sum[y0 * (w + 1) + x0]
            if n > busy { mask[y * w + x] = false }
        } }
        // Two-pass chamfer distance, capped.
        let cap = UInt8(CourtFitter.cap)
        near = mask.map { $0 ? 0 : cap }
        for y in 1..<h { for x in 1..<(w - 1) {
            let i = y * w + x
            near[i] = min(near[i], min(near[i - 1], near[i - w], near[i - w - 1], near[i - w + 1]) + 1)
        } }
        for y in stride(from: h - 2, through: 0, by: -1) { for x in stride(from: w - 2, through: 1, by: -1) {
            let i = y * w + x
            near[i] = min(near[i], min(near[i + 1], near[i + w], near[i + w + 1], near[i + w - 1]) + 1)
        } }
    }

    /// The strongest straight lines, each one's pixels removed before the next.
    private func strongLines(_ limit: Int) -> [Segment] {
        let angles = 180
        var cosT = [Double](), sinT = [Double]()
        for a in 0..<angles { let t = Double(a) * .pi / 180; cosT.append(cos(t)); sinT.append(sin(t)) }
        let maxR = Int(hypot(Double(width), Double(height))) + 2
        let bins = 2 * maxR
        var votes = [Int32](repeating: 0, count: angles * bins)
        var pts = [(Int, Int)]()
        for y in 0..<height { for x in 0..<width where mask[y * width + x] { pts.append((x, y)) } }
        // A crowd or a hedge is thousands of specks; thinning keeps the time down.
        let keep = max(1, pts.count / 14000)
        if keep > 1 { pts = pts.enumerated().filter { $0.offset % keep == 0 }.map(\.element) }
        func vote(_ p: (Int, Int), _ d: Int32) {
            votes.withUnsafeMutableBufferPointer { v in
                for a in 0..<angles {
                    let r = Int((Double(p.0) * cosT[a] + Double(p.1) * sinT[a]).rounded()) + maxR
                    v[a * bins + r] += d
                }
            }
        }
        for p in pts { vote(p, 1) }
        var out: [Segment] = []
        let floor = Int32(max(12, width / 16 / keep))
        while out.count < limit {
            var best = 0, bv: Int32 = 0
            votes.withUnsafeBufferPointer { v in for i in 0..<v.count where v[i] > bv { bv = v[i]; best = i } }
            guard bv >= floor else { break }
            let a = best / bins, r = Double(best % bins - maxR)
            // Least-squares through the pixels it stands for.
            var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0
            var rest: [(Int, Int)] = []
            rest.reserveCapacity(pts.count)
            for p in pts {
                let x = Double(p.0), y = Double(p.1)
                if abs(x * cosT[a] + y * sinT[a] - r) <= 2 {
                    n += 1; sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y
                    vote(p, -1)
                } else { rest.append(p) }
            }
            pts = rest
            guard n > 1 else { break }
            let mx = sx / n, my = sy / n
            let t = 0.5 * atan2(2 * (sxy / n - mx * my), (sxx / n - mx * mx) - (syy / n - my * my)) + .pi / 2
            out.append(Segment(a: cos(t), b: sin(t), c: mx * cos(t) + my * sin(t), votes: Int(bv)))
        }
        return out
    }

    // MARK: Search

    private func search() -> [CourtFit] {
        let lines = strongLines(26)
        guard lines.count >= 4 else { return [] }
        let rects = CourtFitter.rectangles
        let w = Double(width), h = Double(height)

        func cross(_ p: Segment, _ q: Segment) -> (Double, Double)? {
            let d = p.a * q.b - p.b * q.a
            guard abs(d) > 0.02 else { return nil }
            return ((p.c * q.b - p.b * q.c) / d, (p.a * q.c - p.c * q.a) / d)
        }
        var pairs: [(Int, Int)] = []
        for i in 0..<lines.count { for j in (i + 1)..<lines.count {
            // Two sides that cross in the middle of the picture aren't opposite sides.
            if let c = cross(lines[i], lines[j]), c.0 > w * 0.1, c.0 < w * 0.9, c.1 > h * 0.6, c.1 < h * 0.95 { continue }
            pairs.append((i, j))
        } }

        var top: [CourtFit] = []
        for a in 0..<pairs.count {
            for b in (a + 1)..<pairs.count {
                let (i, j) = pairs[a], (k, l) = pairs[b]
                if i == k || i == l || j == k || j == l { continue }
                guard let p0 = cross(lines[i], lines[k]), let p1 = cross(lines[i], lines[l]),
                      let p2 = cross(lines[j], lines[l]), let p3 = cross(lines[j], lines[k]) else { continue }
                let quad = [p0, p1, p2, p3]
                // Corners may be out of shot, but not absurdly far.
                guard quad.allSatisfy({ $0.0 > -2 * w && $0.0 < 3 * w && $0.1 > -h && $0.1 < 4 * h }),
                      quad.filter({ $0.0 > 0 && $0.0 < w && $0.1 > 0 && $0.1 < h }).count >= 2,
                      CourtFitter.convex(quad), CourtFitter.area(quad) > w * h * 0.01,
                      let s = CourtFitter.squareTo(quad) else { continue }
                for turned in [false, true] {
                    for r in rects {
                        guard let fit = place(s, r, turned: turned) else { continue }
                        if top.count < 500 || fit.coverage > top.last!.coverage {
                            // The same court found through other lines: keep the better.
                            if let twin = top.firstIndex(where: { CourtFitter.twins($0, fit) }) {
                                if top[twin].coverage >= fit.coverage { continue }
                                top.remove(at: twin)
                            }
                            let at = top.firstIndex { $0.coverage < fit.coverage } ?? top.count
                            top.insert(fit, at: at)
                            if top.count > 500 { top.removeLast() }
                        }
                    }
                }
            }
        }
        var fits = top.compactMap { polish($0) }
        for i in fits.indices { fits[i].score = score(fits[i]) }
        fits = fits.filter { $0.score > 0.6 }
        guard var best = fits.max(by: { $0.score < $1.score }) else { return [] }
        // Two different answers that fit about as well is no answer, unless they
        // are two courts side by side. Then it's the one filling the picture.
        for other in fits where other.sport == best.sport && other.score > best.score - 0.03
            && !CourtFitter.agree(other, best, width, height) {
            guard other.score > 0.7, best.score > 0.7, CourtFitter.apart(other, best) else { return [] }
            if inShot(other) > inShot(best) { best = other }
        }
        guard let rival = fits.filter({ $0.sport != best.sport }).max(by: { $0.score < $1.score }) else { return [best] }
        // Both sports painted on one court: each fits well, seen by one camera.
        let both = rival.coverage > 0.85 && best.coverage > 0.85 && abs(rival.focal / best.focal - 1) < 0.12
            && abs(rival.camera.z / best.camera.z - 1) < 0.15
        if both { return [best, rival] }
        return best.score - rival.score > 0.03 ? [best] : []
    }

    /// Near enough the same camera to be one answer found twice.
    private static func twins(_ a: CourtFit, _ b: CourtFit) -> Bool {
        guard a.sport == b.sport, abs(a.focal - b.focal) < 0.04 * a.focal else { return false }
        let r = 0.04 * hypot(hypot(a.camera.x - a.sport.width / 2, a.camera.y - a.sport.depth / 2), a.camera.z)
        return abs(a.camera.x - b.camera.x) < r && abs(a.camera.y - b.camera.y) < r && abs(a.camera.z - b.camera.z) < r
    }

    /// Whether two fits are neighbouring courts and not two readings of one.
    private static func apart(_ a: CourtFit, _ b: CourtFit) -> Bool {
        guard let inv = invert(a.h), let p = b.project(b.sport.width / 2, b.sport.depth / 4) else { return false }
        let w = inv[6] * p.x + inv[7] * p.y + inv[8]
        let X = (inv[0] * p.x + inv[1] * p.y + inv[2]) / w, Y = (inv[3] * p.x + inv[4] * p.y + inv[5]) / w
        return X < 0 || X > a.sport.width || Y < 0 || Y > a.sport.depth
    }

    /// Roughly how much of the picture a court covers, weighted to the middle.
    private func inShot(_ f: CourtFit) -> Double {
        let q = [(0.0, 0.0), (f.sport.width, 0), (f.sport.width, f.sport.depth), (0, f.sport.depth)]
            .compactMap { f.project($0.0, $0.1) }
            .map { (min(max($0.x, 0), Double(width)), min(max($0.y, 0), Double(height))) }
        return q.count == 4 ? CourtFitter.area(q) : 0
    }

    private static let rectangles: [Rect] = CourtSport.allCases.flatMap { sport -> [Rect] in
        let xs = sport == .tennis ? [0, 4.5, 18, 31.5, 36] : [0.0, 10, 20]
        let ys = sport == .tennis ? [0.0, 18, 60, 78] : [0.0, 15, 29, 44]
        var out: [Rect] = []
        for a in 0..<xs.count { for b in (a + 1)..<xs.count {
            for c in 0..<ys.count { for d in (c + 1)..<ys.count {
                out.append(Rect(x0: xs[a], x1: xs[b], y0: ys[c], y1: ys[d], sport: sport))
            } }
        } }
        return out
    }

    /// Tries one four-sided shape as one court rectangle. Nil when no real camera
    /// could see it that way, which is nearly always, and is what makes trying
    /// every combination affordable.
    private func place(_ s: [Double], _ r: Rect, turned: Bool) -> CourtFit? {
        // s maps the unit square. Column 1 is one side's direction, column 2 the other's.
        var u = (s[0], s[3], s[6]), v = (s[1], s[4], s[7])
        if turned { swap(&u, &v) }
        let sx = 1 / (r.x1 - r.x0), sy = 1 / (r.y1 - r.y0)
        // Either way round along each axis; the camera test keeps the real one.
        for fx in [1.0, -1.0] {
            let c1 = (u.0 * sx * fx, u.1 * sx * fx, u.2 * sx * fx)
            let c2 = (v.0 * sy, v.1 * sy, v.2 * sy)
            let ax = fx > 0 ? r.x0 : r.x1, ay = r.y0
            let c3 = (s[2] - c1.0 * ax - c2.0 * ay, s[5] - c1.1 * ax - c2.1 * ay, s[8] - c1.2 * ax - c2.2 * ay)
            let h = [c1.0, c2.0, c3.0, c1.1, c2.1, c3.1, c1.2, c2.2, c3.2]
            guard let cam = CourtFitter.camera(h, width: width, height: height, sport: r.sport) else { continue }
            var fit = CourtFit(sport: r.sport, h: cam.h, coverage: 0, score: 0, camera: cam.at, focal: cam.f)
            guard let c = coverage(&fit, samples: 14, tolerance: 3), c.share > 0.5 else { continue }
            fit.coverage = c.share
            return fit
        }
        return nil
    }

    // MARK: The camera

    /// Recovers the lens and camera position from the mapping, and rejects the
    /// ones no phone or camera could produce.
    static func camera(_ h0: [Double], width: Int, height: Int, sport: CourtSport)
        -> (h: [Double], at: (x: Double, y: Double, z: Double), f: Double)? {
        let cx = Double(width) / 2, cy = Double(height) / 2, long = Double(max(width, height))
        var h = h0
        // In front of the lens at the middle of the court means a positive third row.
        if h[6] * sport.width / 2 + h[7] * sport.depth / 2 + h[8] < 0 { h = h.map { -$0 } }
        let a = (h[0] - cx * h[6], h[3] - cy * h[6], h[6])
        let b = (h[1] - cx * h[7], h[4] - cy * h[7], h[7])
        // Equal scale along and across the court gives the focal length.
        let num = (b.0 * b.0 + b.1 * b.1) - (a.0 * a.0 + a.1 * a.1)
        let den = a.2 * a.2 - b.2 * b.2
        guard abs(den) > 1e-18 else { return nil }
        let f2 = num / den
        guard f2 > 0 else { return nil }
        let f = f2.squareRoot()
        guard f > 0.42 * long, f < 6 * long else { return nil }
        let r1 = (a.0 / f, a.1 / f, a.2), r2 = (b.0 / f, b.1 / f, b.2)
        let n1 = (r1.0 * r1.0 + r1.1 * r1.1 + r1.2 * r1.2).squareRoot()
        let n2 = (r2.0 * r2.0 + r2.1 * r2.1 + r2.2 * r2.2).squareRoot()
        // Square corners on the court have to be square to this camera.
        let skew = (r1.0 * r2.0 + r1.1 * r2.1 + r1.2 * r2.2) / (n1 * n2)
        guard abs(skew) < 0.09 else { return nil }
        let x = (r1.0 / n1, r1.1 / n1, r1.2 / n1), y = (r2.0 / n2, r2.1 / n2, r2.2 / n2)
        let z = (x.1 * y.2 - x.2 * y.1, x.2 * y.0 - x.0 * y.2, x.0 * y.1 - x.1 * y.0)
        let t = ((h[2] - cx * h[8]) / f / n1, (h[5] - cy * h[8]) / f / n1, h[8] / n1)
        let at = (x: -(x.0 * t.0 + x.1 * t.1 + x.2 * t.2),
                  y: -(y.0 * t.0 + y.1 * t.1 + y.2 * t.2),
                  z: -(z.0 * t.0 + z.1 * t.1 + z.2 * t.2))
        // Nobody films from the middle of the court they're filming.
        let inside = at.x > 1 && at.x < sport.width - 1 && at.y > 1 && at.y < sport.depth - 1
        if inside && at.z < 25 { return nil }
        // Above the ground, not up a crane, not in the next town. Also right way
        // up: the court's up has to point toward the top of the picture.
        guard at.z > 0.7, at.z < 90, z.1 < 0.05,
              abs(at.x - sport.width / 2) < 160, abs(at.y - sport.depth / 2) < 260 else { return nil }
        return (h, at, f)
    }

    // MARK: Scoring

    /// True when the net stands between the camera and a point on the ground.
    private static func behindNet(_ fit: CourtFit, _ X: Double, _ Y: Double) -> Bool {
        let net = fit.sport.depth / 2, c = fit.camera
        guard (c.y - net) * (Y - net) < 0 else { return false }
        let t = (net - c.y) / (Y - c.y)
        let x = c.x + (X - c.x) * t
        return c.z * (1 - t) < 3.1 && x > -1 && x < fit.sport.width + 1
    }

    /// How well the tape along the top of the net shows up where this court says
    /// it should be. Nil when the net is out of shot.
    private func netTape(_ fit: CourtFit) -> Double? {
        let cx = Double(width) / 2, cy = Double(height) / 2, f = fit.focal, h = fit.h
        let a = ((h[0] - cx * h[6]) / f, (h[3] - cy * h[6]) / f, h[6])
        let b = ((h[1] - cx * h[7]) / f, (h[4] - cy * h[7]) / f, h[7])
        let n = (a.0 * a.0 + a.1 * a.1 + a.2 * a.2).squareRoot()
        let up = ((a.1 * b.2 - a.2 * b.1) / n, (a.2 * b.0 - a.0 * b.2) / n, (a.0 * b.1 - a.1 * b.0) / n)
        let col = (f * up.0 + cx * up.2, f * up.1 + cy * up.2, up.2)
        let Y = fit.sport.depth / 2
        var best: Double?
        for z in [2.7, 2.9, 3.1, 3.3, 3.5] {
            var seen = 0.0, hit = 0.0, stray = 0.0
            var last: (Double, Double)?
            for i in 0...60 {
                let X = fit.sport.width * Double(i) / 60
                let w = h[6] * X + h[7] * Y + h[8] + col.2 * z
                guard w > 1e-9 else { continue }
                let x = (h[0] * X + h[1] * Y + h[2] + col.0 * z) / w, y = (h[3] * X + h[4] * Y + h[5] + col.1 * z) / w
                defer { last = (x, y) }
                guard let q = last, x >= 8, y >= 8, x < Double(width - 8), y < Double(height - 8) else { continue }
                let l = max(1e-6, hypot(x - q.0, y - q.1))
                let ox = Int(x - (y - q.1) / l * 6), oy = Int(y + (x - q.0) / l * 6)
                let px = Int(x + (y - q.1) / l * 6), py = Int(y - (x - q.0) / l * 6)
                seen += 1
                if near[Int(y) * width + Int(x)] <= 1 { hit += 1 }
                // Paint on both sides is clutter; on one side it's a court line.
                if near[oy * width + ox] <= 1, near[py * width + px] <= 1 { stray += 1 }
            }
            guard seen > 15 else { continue }
            best = max(best ?? 0, max(0, hit - stray) / seen)
        }
        return best
    }

    /// How much of the court's paint that should be in shot really is.
    private func coverage(_ fit: inout CourtFit, samples: Int, tolerance: UInt8, strict: Bool = false, least: Int = 4)
        -> (share: Double, seen: Int)? {
        var total = 0.0, hit = 0.0, stray = 0.0, acrossSeen = 0, alongSeen = 0
        let w = Double(width), h = Double(height)
        for line in fit.sport.lines {
            var lt = 0.0, lh = 0.0
            var last: (x: Double, y: Double)?
            for i in 0...samples {
                let k = Double(i) / Double(samples)
                guard let p = fit.project(line.x0 + (line.x1 - line.x0) * k,
                                          line.y0 + (line.y1 - line.y0) * k) else { last = nil; continue }
                defer { last = p }
                guard p.x >= 8, p.y >= 8, p.x < w - 8, p.y < h - 8, let q = last else { continue }
                var weight = min(hypot(p.x - q.x, p.y - q.y), 60)
                // Lines behind the net may or may not show through it.
                if CourtFitter.behindNet(fit, line.x0 + (line.x1 - line.x0) * k,
                                         line.y0 + (line.y1 - line.y0) * k) { weight *= 0.25 }
                lt += weight
                if near[Int(p.y) * width + Int(p.x)] <= tolerance { lh += weight }
                // The same look just beside the line. Paint there too means this
                // is clutter, and a hit on it proves nothing.
                let l = hypot(p.x - q.x, p.y - q.y)
                guard strict, l > 0 else { continue }
                for side in [-7.0, 7.0] {
                    let sx = Int(p.x - (p.y - q.y) / l * side), sy = Int(p.y + (p.x - q.x) / l * side)
                    if near[sy * width + sx] <= tolerance { stray += weight / 2 }
                }
            }
            total += lt; hit += lh
            if lt > w * 0.03, lh > lt * 0.6 { if line.alongX { acrossSeen += 1 } else { alongSeen += 1 } }
        }
        guard total > w * 0.6, acrossSeen >= 2, alongSeen >= 2, acrossSeen + alongSeen >= least else { return nil }
        guard strict else { return (hit / total, acrossSeen + alongSeen) }
        let share = hit / total, chance = min(stray / total, 0.9)
        return (max(0, (share - chance) / (1 - chance)), acrossSeen + alongSeen)
    }

    /// Slides the mapping until its lines sit on the paint, then scores it strictly.
    private func polish(_ start: CourtFit) -> CourtFit? {
        guard var view = View(start, width: width, height: height) else { return nil }
        for reach in [7, 6, 5, 4, 3, 3] {
            guard let better = refit(view, start.sport, reach: reach) else { return nil }
            view = better
        }
        var fit = start
        fit.h = view.mapping(width, height)
        guard let cam = CourtFitter.camera(fit.h, width: width, height: height, sport: fit.sport) else { return nil }
        fit.h = cam.h; fit.camera = cam.at; fit.focal = cam.f
        // A court looks the same from either end, so the near end is always zero.
        if fit.camera.y > fit.sport.depth / 2 { fit = fit.turned() }
        let net = netTape(fit)
        guard let c = coverage(&fit, samples: 60, tolerance: 1, strict: true, least: (net ?? 0) > 0.5 ? 4 : 5) else { return nil }
        // If the net should be in shot, it has to be there.
        guard c.share > 0.7, (net ?? 1) > 0.3 else { return nil }
        fit.coverage = c.share
        return fit
    }

    private func score(_ fit: CourtFit) -> Double {
        fit.coverage * 0.55 + explained(fit) * 0.25 + (netTape(fit) ?? 0.4) * 0.2
    }

    /// A camera: lens, direction and position. Adjusting these seven numbers, and
    /// not the mapping itself, means the result is always one a camera could see.
    private struct View {
        var f: Double
        var r: [Double]          // row-major 3x3 rotation
        var t: [Double]

        init?(_ fit: CourtFit, width: Int, height: Int) {
            let cx = Double(width) / 2, cy = Double(height) / 2, h = fit.h
            f = fit.focal
            var a = [(h[0] - cx * h[6]) / f, (h[3] - cy * h[6]) / f, h[6]]
            var b = [(h[1] - cx * h[7]) / f, (h[4] - cy * h[7]) / f, h[7]]
            let na = View.length(a)
            guard na > 0, f > 0 else { return nil }
            t = [(h[2] - cx * h[8]) / f / na, (h[5] - cy * h[8]) / f / na, h[8] / na]
            a = a.map { $0 / na }
            let along = a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
            b = (0..<3).map { b[$0] - along * a[$0] }
            let nb = View.length(b)
            guard nb > 0 else { return nil }
            b = b.map { $0 / nb }
            let c = [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
            r = [a[0], b[0], c[0], a[1], b[1], c[1], a[2], b[2], c[2]]
        }

        private static func length(_ v: [Double]) -> Double { (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot() }

        func mapping(_ width: Int, _ height: Int) -> [Double] {
            let cx = Double(width) / 2, cy = Double(height) / 2
            let u = [r[0], r[1], t[0]], v = [r[3], r[4], t[1]], w = [r[6], r[7], t[2]]
            return (0..<3).map { f * u[$0] + cx * w[$0] } + (0..<3).map { f * v[$0] + cy * w[$0] } + w
        }

        /// Turned, moved and zoomed by small amounts.
        func moved(_ d: [Double]) -> View {
            var out = self
            let angle = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).squareRoot()
            if angle > 1e-12 {
                let k = [d[0] / angle, d[1] / angle, d[2] / angle], s = sin(angle), c = 1 - cos(angle)
                let q = [1 - c * (k[1] * k[1] + k[2] * k[2]), c * k[0] * k[1] - s * k[2], c * k[0] * k[2] + s * k[1],
                         c * k[0] * k[1] + s * k[2], 1 - c * (k[0] * k[0] + k[2] * k[2]), c * k[1] * k[2] - s * k[0],
                         c * k[0] * k[2] - s * k[1], c * k[1] * k[2] + s * k[0], 1 - c * (k[0] * k[0] + k[1] * k[1])]
                for i in 0..<3 {
                    for j in 0..<3 { out.r[i * 3 + j] = q[i * 3] * r[j] + q[i * 3 + 1] * r[3 + j] + q[i * 3 + 2] * r[6 + j] }
                    out.t[i] = q[i * 3] * t[0] + q[i * 3 + 1] * t[1] + q[i * 3 + 2] * t[2]
                }
            }
            for i in 0..<3 { out.t[i] += d[3 + i] }
            out.f *= exp(d[6])
            return out
        }
    }

    /// One least-squares step pulling each court line onto the paint beside it.
    private func refit(_ view: View, _ sport: CourtSport, reach: Int) -> View? {
        let far = max(1, abs(view.t[2]))
        let step = [1e-4, 1e-4, 1e-4, far * 1e-4, far * 1e-4, far * 1e-4, 1e-4]
        let h = view.mapping(width, height)
        let nudged = (0..<7).map { i -> [Double] in
            var d = [Double](repeating: 0, count: 7); d[i] = step[i]
            return view.moved(d).mapping(width, height)
        }
        func at(_ m: [Double], _ X: Double, _ Y: Double) -> (Double, Double)? {
            let w = m[6] * X + m[7] * Y + m[8]
            return w > 1e-9 ? ((m[0] * X + m[1] * Y + m[2]) / w, (m[3] * X + m[4] * Y + m[5]) / w) : nil
        }
        var ata = [Double](repeating: 0, count: 49), atb = [Double](repeating: 0, count: 7)
        var used = 0
        for line in sport.lines {
            for i in 0...50 {
                let k = Double(i) / 50
                let X = line.x0 + (line.x1 - line.x0) * k, Y = line.y0 + (line.y1 - line.y0) * k
                guard let p = at(h, X, Y), p.0 > 0, p.1 > 0, p.0 < Double(width), p.1 < Double(height),
                      let q = at(h, X + (line.alongX ? 0.01 : 0), Y + (line.alongX ? 0 : 0.01)) else { continue }
                let l = hypot(q.0 - p.0, q.1 - p.1)
                guard l > 1e-9 else { continue }
                let nx = -(q.1 - p.1) / l, ny = (q.0 - p.0) / l
                func paint(_ d: Int) -> Bool {
                    let sx = Int(p.0 + nx * Double(d)), sy = Int(p.1 + ny * Double(d))
                    return sx >= 0 && sy >= 0 && sx < width && sy < height && mask[sy * width + sx]
                }
                // The nearest paint square to the line, and the middle of it.
                guard let hit = (0...reach).lazy.flatMap({ [$0, -$0] }).first(where: paint) else { continue }
                var lo = hit, hi = hit
                while lo > hit - 8, paint(lo - 1) { lo -= 1 }
                while hi < hit + 8, paint(hi + 1) { hi += 1 }
                let r = Double(lo + hi) / 2
                let weight = 1 / (1 + r * r / 9)
                var j = [Double](repeating: 0, count: 7)
                for c in 0..<7 {
                    guard let m = at(nudged[c], X, Y) else { continue }
                    j[c] = (nx * (m.0 - p.0) + ny * (m.1 - p.1)) / step[c]
                }
                for a in 0..<7 { atb[a] += weight * j[a] * r; for b in 0..<7 { ata[a * 7 + b] += weight * j[a] * j[b] } }
                used += 1
            }
        }
        guard used > 40 else { return nil }
        for a in 0..<7 { ata[a * 7 + a] *= 1.002 }
        guard let d = CourtFitter.solve(ata, atb, 7) else { return nil }
        return view.moved(d)
    }

    /// Of the paint lying inside the court, the share this court accounts for.
    /// Stops a small court being read into part of a bigger one.
    private func explained(_ fit: CourtFit) -> Double {
        guard let inv = CourtFitter.invert(fit.h) else { return 0 }
        let sport = fit.sport
        var model = [Bool](repeating: false, count: width * height)
        for line in sport.lines {
            for i in 0...400 {
                let k = Double(i) / 400
                guard let p = fit.project(line.x0 + (line.x1 - line.x0) * k, line.y0 + (line.y1 - line.y0) * k),
                      p.x >= 3, p.y >= 3, p.x < Double(width - 3), p.y < Double(height - 3) else { continue }
                for dy in -3...3 { for dx in -3...3 { model[(Int(p.y) + dy) * width + Int(p.x) + dx] = true } }
            }
        }
        var all = 0, ok = 0
        let net = sport.depth / 2
        for y in stride(from: 0, to: height, by: 2) { for x in stride(from: 0, to: width, by: 2) where mask[y * width + x] {
            let w = inv[6] * Double(x) + inv[7] * Double(y) + inv[8]
            guard abs(w) > 1e-12 else { continue }
            let X = (inv[0] * Double(x) + inv[1] * Double(y) + inv[2]) / w
            let Y = (inv[3] * Double(x) + inv[4] * Double(y) + inv[5]) / w
            // The net hides the ground behind it, so only the nearer half counts.
            let nearHalf = fit.camera.y < net ? (Y > -8 && Y < net - 1) : (Y > net + 1 && Y < sport.depth + 8)
            guard nearHalf, X > -8, X < sport.width + 8 else { continue }
            all += 1
            if model[y * width + x] { ok += 1 }
        } }
        return all < 30 ? 0.5 : Double(ok) / Double(all)
    }

    /// Whether two fits put the court in the same place.
    static func agree(_ a: CourtFit, _ b: CourtFit, _ width: Int, _ height: Int) -> Bool {
        guard a.sport == b.sport else { return false }
        let w = a.sport.width, d = a.sport.depth, limit = Double(max(width, height)) * 0.05
        func same(_ flip: Bool) -> Bool {
            for (x, y) in [(0.0, 0.0), (w, 0), (0, d / 3), (w, d / 3), (w / 2, d / 2)] {
                guard let p = a.project(x, y) else { continue }
                guard let q = b.project(flip ? w - x : x, flip ? d - y : y) else { return false }
                let far = max(1, hypot(p.x - Double(width) / 2, p.y - Double(height) / 2) / Double(max(width, height)) * 2)
                if hypot(p.x - q.x, p.y - q.y) > limit * far { return false }
            }
            return true
        }
        return same(false) || same(true)
    }

    // MARK: Small maths

    private static func convex(_ q: [(Double, Double)]) -> Bool {
        var sign = 0.0
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4], c = q[(i + 2) % 4]
            let z = (b.0 - a.0) * (c.1 - b.1) - (b.1 - a.1) * (c.0 - b.0)
            if abs(z) < 1 || sign * z < 0 { return false }
            sign = z
        }
        return true
    }

    private static func area(_ q: [(Double, Double)]) -> Double {
        var s = 0.0
        for i in 0..<4 { let a = q[i], b = q[(i + 1) % 4]; s += a.0 * b.1 - b.0 * a.1 }
        return abs(s) / 2
    }

    /// The mapping from the unit square (0,0)(1,0)(1,1)(0,1) onto four points.
    private static func squareTo(_ q: [(Double, Double)]) -> [Double]? {
        let sx = q[0].0 - q[1].0 + q[2].0 - q[3].0, sy = q[0].1 - q[1].1 + q[2].1 - q[3].1
        let dx1 = q[1].0 - q[2].0, dx2 = q[3].0 - q[2].0, dy1 = q[1].1 - q[2].1, dy2 = q[3].1 - q[2].1
        let d = dx1 * dy2 - dx2 * dy1
        guard abs(d) > 1e-9 else { return nil }
        let g = (sx * dy2 - dx2 * sy) / d, k = (dx1 * sy - sx * dy1) / d
        return [q[1].0 - q[0].0 + g * q[1].0, q[3].0 - q[0].0 + k * q[3].0, q[0].0,
                q[1].1 - q[0].1 + g * q[1].1, q[3].1 - q[0].1 + k * q[3].1, q[0].1, g, k, 1]
    }

    static func invert(_ m: [Double]) -> [Double]? {
        let a = m[4] * m[8] - m[5] * m[7], b = m[5] * m[6] - m[3] * m[8], c = m[3] * m[7] - m[4] * m[6]
        let d = m[0] * a + m[1] * b + m[2] * c
        guard abs(d) > 1e-15 else { return nil }
        return [a, m[2] * m[7] - m[1] * m[8], m[1] * m[5] - m[2] * m[4],
                b, m[0] * m[8] - m[2] * m[6], m[2] * m[3] - m[0] * m[5],
                c, m[1] * m[6] - m[0] * m[7], m[0] * m[4] - m[1] * m[3]].map { $0 / d }
    }

    private static func solve(_ m: [Double], _ v: [Double], _ n: Int) -> [Double]? {
        var a = m, b = v
        for c in 0..<n {
            var p = c
            for r in c..<n where abs(a[r * n + c]) > abs(a[p * n + c]) { p = r }
            guard abs(a[p * n + c]) > 1e-14 else { return nil }
            if p != c { for k in 0..<n { a.swapAt(p * n + k, c * n + k) }; b.swapAt(p, c) }
            for r in 0..<n where r != c {
                let f = a[r * n + c] / a[c * n + c]
                if f == 0 { continue }
                for k in c..<n { a[r * n + k] -= f * a[c * n + k] }
                b[r] -= f * b[c]
            }
        }
        return (0..<n).map { b[$0] / a[$0 * n + $0] }
    }
}
