// Runs the app's own ball code over made-up rallies whose answers are known, and
// over real footage when a folder from clip.py is given.
//   swiftc -O Sources/MotionSentry/{CourtFitter,BallFlight,BallPath,RallyReader,BallMap,BallArc}.swift scripts/ball-test/main.swift -o /tmp/bt && /tmp/bt [clip folder]
import Foundation

struct Dice { var s: UInt64
    mutating func u() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
    mutating func n() -> Double { (-2 * log(1 - u())).squareRoot() * cos(2 * .pi * u()) } }

/// A camera behind the near baseline, as the court finder would report it.
func camera(_ sport: CourtSport, back: Double, up: Double, focal: Double) -> CourtFit {
    let w = 960.0, h = 540.0, D = sport.depth, C = Vec(sport.width / 2 + 1.5, -back, up), look = Vec(sport.width / 2, D * 0.45, 0)
    let f = (look - C).unit, r = Vec(f.y, -f.x, 0).unit, d = Vec(f.y * r.z - f.z * r.y, f.z * r.x - f.x * r.z, f.x * r.y - f.y * r.x)
    func row(_ a: Vec, _ c: Double) -> [Double] { let k = a * focal + f * c; return [k.x, k.y, -k.dot(C)] }
    return CourtFit(sport: sport, h: row(r, w / 2) + row(d, h / 2) + [f.x, f.y, -f.dot(C)], coverage: 1, score: 1, camera: (C.x, C.y, C.z), focal: focal)
}

struct Truth { let t: Double; let near: Bool; let from: Vec; let v: Vec; let land: Spot2; let landT: Double; let until: Double; let bounced: Bool }

/// Flies a ball in tiny steps, apart from the app's own flight code.
func real(_ p: Vec, _ v: Vec, _ r: BallRules) -> (at: Spot2, T: Double, pos: (Double) -> Vec) {
    let h = 1.0 / 2400; var x = p, w = v, P: [Vec] = [], land: Spot2?, T = 0.0
    for k in 0..<9600 { P.append(x); let s = w.length; w = Vec(w.x - r.drag * s * w.x * h, w.y - r.drag * s * w.y * h, w.z - (32.17 + r.drag * s * w.z) * h); x += w * h
        if x.z < r.radius, w.z < 0 { if land == nil { land = Spot2(x.x, x.y); T = Double(k) * h }; w = Vec(w.x * r.along, w.y * r.along, -w.z * r.up); x.z = r.radius } }
    return (land!, T, { P[min(P.count - 1, max(0, Int(($0 / h).rounded())))] })
}

/// One made-up rally: a serve, a return, then a mix, with players who go to meet the ball.
func rally(_ sport: CourtSport, _ d: inout Dice, shots n: Int) -> [Truth] {
    let r = BallRules.of(sport); var out: [Truth] = [], t = 1.2, near = d.u() < 0.5
    var p = Vec((near ? 1 : -1) * r.halfW * 0.45, (near ? -1 : 1) * (r.halfL + 0.8), sport == .tennis ? 8 : 2.6)
    for i in 0..<n {
        let sd = near ? -1.0 : 1.0; var best: (Vec, Spot2, Double, (Double) -> Vec)?
        for _ in 0..<4000 {
            let far = i == 0 ? (sport == .tennis ? 12.0...20.5 : 10.0...21.0) : (sport == .tennis ? 14.0...37.0 : (i == 1 ? 12.0...21.0 : 2.5...20.0))
            let goal = Spot2((i == 0 ? -(p.x < 0 ? -1.0 : 1.0) : (d.u() < 0.5 ? -1 : 1)) * r.halfW * (0.15 + 0.7 * d.u()), -sd * (far.lowerBound + (far.upperBound - far.lowerBound) * d.u()))
            let air = sport == .tennis ? (i == 0 ? 0.45 + 0.25 * d.u() : 0.8 + 0.6 * d.u()) : 0.6 + 0.6 * d.u(), k = 1 + r.drag * p.length * 0.2
            let v = Vec((goal.x - p.x) / air * k, (goal.y - p.y) / air * k * (0.95 + 0.5 * d.u()), (0.1 - p.z) / air + 16.1 * air), R = real(p, v, r)
            if v.length > r.limit * 0.85 || abs(R.at.x) > r.halfW - 0.3 || abs(R.at.y) > r.halfL - 0.4 || R.at.y * sd > -1 { continue }
            if i == 0, abs(R.at.y) > (sport == .tennis ? 21 : 22) { continue }
            var clear = true; for k in 0..<60 { let a = R.pos(R.T * Double(k) / 60), b = R.pos(R.T * Double(k + 1) / 60); if a.y * b.y <= 0, a.z < r.netHeight(a.x) + 0.25 { clear = false } }
            if clear { best = (v, R.at, R.T, R.pos); break }
        }
        guard let (v, at, T, pos) = best else { break }
        let volley = i > r.mustBounce - 1 && d.u() < 0.4 && !(i < 2 && sport == .pickleball), U = volley ? T * (0.62 + 0.25 * d.u()) : T + 0.22 + 0.25 * d.u()
        let q = pos(U); if q.y * sd > -1.5 { break }
        out.append(Truth(t: t, near: near, from: p, v: v, land: at, landT: t + T, until: t + U, bounced: !volley)); t += U; p = q; near.toggle()
    }
    return out
}

/// Real footage prepared by clip.py: no answers known, so it only reports what it read.
func footage(_ dir: String) {
    let W = 960, H = 540, grey = [UInt8](try! Data(contentsOf: URL(fileURLWithPath: dir + "/grey.raw"))), sound = (try? Data(contentsOf: URL(fileURLWithPath: dir + "/sound.f32"))) ?? Data()
    var spots: [Int: [BallSpot]] = [:], people: [Int: [[Double]]] = [:], last = 0
    for l in try! String(contentsOfFile: dir + "/clip.txt", encoding: .utf8).split(separator: "\n") { let q = l.split(separator: " "), i = Int(q[1])!, v = q.dropFirst(2).map { Double($0)! }; last = max(last, i)
        if q[0] == "s" { spots[i] = stride(from: 0, to: v.count, by: 4).map { BallSpot(x: v[$0], y: v[$0 + 1], mass: v[$0 + 2], peak: v[$0 + 3]) } } else { people[i, default: []].append(v) } }
    let finder = CourtFitter(width: W, height: H); var fit: CourtFit?, candidate: CourtFit?, reader: RallyReader?, shots: [BallShot] = [], lost = 0, held = 0, said = 0
    for i in 0...last { let t = Double(i) / 30
        if i % 12 == 0, (i / 12 + 1) * W * H <= grey.count { let g = Array(grey[(i / 12 * W * H)..<((i / 12 + 1) * W * H)]); if let f = fit { if let m = finder.follow(f, in: g) { fit = m; lost = 0 } else { lost += 1; if lost > 6 { fit = nil } } }; if fit == nil, let f = finder.find(g).first { if let c = candidate, CourtFitter.agree(f, c, W, H) { fit = f } else { candidate = f } }; if fit != nil { held += 1 } }   // two looks agree, as in the app
        guard let f = fit else { continue }
        if reader == nil || reader!.rules.sport != f.sport { reader = RallyReader(sport: f.sport, aspect: Double(W) / Double(H)); reader!.onRally = { shots += $0 }; if !sound.isEmpty { reader!.ears.push(sound.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, at: 0) } }
        let r = reader!, cam = CourtCamera(f, width: Double(W), height: Double(H)); r.see(t: t, spots: spots[i] ?? [], camera: cam)
        if let P = people[i], let c = cam { r.place(t: t, people: P.compactMap { v in let d = c.ray(v[0] * Double(W), v[1] * Double(H)); guard d.z < -1e-4 else { return nil }; let g = c.centre + d * (-c.centre.z / d.z); guard abs(g.x) < r.rules.halfW + 9, abs(g.y) < r.rules.halfL + 16 else { return nil }; return .init(x: g.x, y: g.y, hands: stride(from: 3, to: v.count - 1, by: 2).map { Spot2(v[$0], v[$0 + 1]) }, tall: v[2]) }) }
        r.think(); if r.heading() != nil { said += 1 }
    }
    reader?.think(last: true)
    print("\(dir): \(last + 1) pictures, court \(fit?.sport.title ?? "none") held \(held) of \(last / 12 + 1) looks, pops \(reader?.ears.pops.count ?? 0), \(shots.count) shots, \(shots.filter { $0.land != nil }.count) with a landing, heading said \(said) times")
    for s in shots { print(String(format: "  %6.2fs %@ %-12@ %@ from %@ to %@ %@", s.t, s.near ? "near" : "far ", s.kind.title as NSString, s.mph.map { String(format: "%3.0f mph ±%.0f", $0, s.mphMargin ?? 0) } ?? "      ?     ", s.from.map { String(format: "%5.1f,%5.1f h%.1f", $0.x, $0.y, s.height ?? 0) } ?? "     ?        ", s.land.map { String(format: "%5.1f,%5.1f ±%.1f", $0.x, $0.y, s.margin) } ?? "?", s.land == nil ? "" : (s.aimed ? "worked out, " : "seen, ") + s.call!.rawValue)) }
}
let folders = CommandLine.arguments.contains("-save") ? [] : CommandLine.arguments.dropFirst().filter { $0 != "-v" }
if !folders.isEmpty { folders.forEach(footage); exit(0) }
var failed = false
var kept: [CourtSport: [[BallShot]]] = [:]
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   " : "  FAIL ", what); if !ok { failed = true } }
func mid(_ a: [Double], _ q: Double = 0.5) -> Double { let s = a.sorted(); return s.isEmpty ? .nan : s[min(s.count - 1, Int(Double(s.count) * q))] }

for sport in CourtSport.allCases {
    for (noise, sound) in [(1.0, true), (1.8, false)] {
        var d = Dice(s: 42), found = 0, all = 0, extra = 0, offs: [Double] = [], aims: [Double] = [], mph: [Double] = [], inside = 0, landed = 0, wrong = 0, calls = 0, rallies = 0, seen = 0, head: [Double] = [], headWrong = 0, headCalls = 0, slow = 0.0, off3: [Double] = [], high: [Double] = [], net: [Double] = [], top: [Double] = []
        let fit = sport == .tennis ? camera(.tennis, back: 24, up: 14, focal: 900) : camera(.pickleball, back: 16, up: 10, focal: 850), cam = CourtCamera(fit, width: 960, height: 540)!, r = BallRules.of(sport)
        for _ in 0..<30 {
            let T = rally(sport, &d, shots: 5 + Int(d.u() * 6)); if T.count < 4 { continue }; rallies += 1
            let reader = RallyReader(sport: sport, aspect: 960.0 / 540); var got: [BallShot] = []; reader.onRally = { got += $0; if sound { kept[sport, default: []].append($0) } }
            let fly = T.map { real($0.from, $0.v, r) }, end = T.last!.t + 3.4
            if sound { var x = [Float](repeating: 0, count: Int(end * 16000)); for i in x.indices { x[i] = Float(0.004 * d.n()) }
                for h in T { let o = Int(h.t * 16000); for k in 0..<240 where o + k < x.count { x[o + k] += Float(0.5 * exp(-Double(k) / 45) * sin(2 * .pi * 1500 * Double(k) / 16000)) } }
                reader.ears.push(x, at: 0) }
            var f = 0
            while Double(f) / 30 < end {
                let t = Double(f) / 30; var spots: [BallSpot] = []
                if let k = T.lastIndex(where: { $0.t <= t }), t < T[k].until || (k == T.count - 1 && t < T[k].t + 1.6), d.u() > 0.12, let q = cam.pixel(fly[k].pos(t - T[k].t)) { spots.append(BallSpot(x: (q.x + noise * d.n()) / 960, y: (q.y + noise * d.n()) / 540, mass: 9 + 3 * d.u(), peak: 0.8)) }
                if d.u() < 0.15 { spots.append(BallSpot(x: d.u(), y: d.u(), mass: 2, peak: 0.45)) }
                reader.see(t: t, spots: spots, camera: cam)
                if f % 3 == 0 {
                    var P: [RallyReader.Person] = []
                    for near in [true, false] {   // walks to where it will next meet the ball
                        let mine = T.filter { $0.near == near }, a = mine.last { $0.t <= t } ?? mine.first!, b = mine.first { $0.t > t } ?? a, u = b.t > a.t ? min(1, max(0, (t - a.t) / (b.t - a.t))) : 0, sd = near ? -1.0 : 1.0
                        let x = a.from.x + (b.from.x - a.from.x) * u + 1.2 + 0.3 * d.n(), y = a.from.y + (b.from.y - a.from.y) * u + sd * 1.2 + 0.4 * d.n()
                        var hands: [Spot2] = []; if u < 0.03 || u > 0.97 { let h = cam.pixel(u < 0.5 ? a.from : b.from)!; hands = [Spot2(h.x / 960 + 0.004 * d.n(), h.y / 540)] }
                        P.append(.init(x: x, y: sd * max(1.5, abs(y)), hands: hands, tall: near ? 0.3 : 0.14))
                        if sport == .pickleball { P.append(.init(x: x > 0 ? x - 11 : x + 11, y: sd * 9, hands: [], tall: near ? 0.29 : 0.13)) }
                    }
                    reader.place(t: t, people: P)
                }
                let c0 = Date(); reader.think(); slow = max(slow, -c0.timeIntervalSinceNow)
                if f % 5 == 0, let h = reader.heading(), let k = T.lastIndex(where: { $0.t <= t }) { seen += 1; head.append(h.at.distance(T[k].land)); if h.call != .close { headCalls += 1; if h.call == .out { headWrong += 1 } } }
                f += 1
            }
            reader.think(last: true)
            all += T.count; var used = Set<Int>()
            for h in T {
                guard let k = got.indices.filter({ !used.contains($0) && got[$0].near == h.near && abs(got[$0].t - h.t) < 0.09 }).min(by: { abs(got[$0].t - h.t) < abs(got[$1].t - h.t) }) else { continue }
                used.insert(k); found += 1; let g = got[k]
                if let m = g.mph { mph.append(abs(m - h.v.length * 0.681818)) }
                let way = fly[T.firstIndex { $0.t == h.t }!], arc = g.flight   // the whole arc against the real one, moment by moment
                for (k, p) in arc.enumerated() where Double(k) / 30 + g.t < h.until { let q = way.pos(Double(k) / 30 + g.t - h.t); off3.append((p - q).length); high.append(abs(p.z - q.z)) }
                if arc.count > 3 { let n = Int((h.until - h.t) * 240), real = (0...n).map { way.pos(Double($0) / 240) }; top.append(abs(real.map(\.z).max()! - g.peak!))
                    if let gap = g.netGap(r), let c = zip(real, real.dropFirst()).first(where: { $0.y * $1.y <= 0 })?.0 { net.append(abs(gap - (c.z - r.radius - r.netHeight(c.x)))) } }
                if let l = g.land { let e = l.distance(h.land); landed += 1; if e <= g.margin { inside += 1 }; if g.aimed { aims.append(e) } else { offs.append(e) }; if g.call != .close { calls += 1; if g.call == .out { wrong += 1 } } }
            }
            extra += got.count - used.count
            if CommandLine.arguments.contains("-v") { for (k, g) in got.enumerated() where !used.contains(k) { let q = T.min { abs($0.t - g.t) < abs($1.t - g.t) }!; print("    extra: ", String(format: "%+.2f", g.t - T.last!.t), "from last; nearest hit", String(format: "%+.2f", g.t - q.t), "same end", q.near == g.near, "landing", String(format: "%+.2f", g.t - (T.last { $0.t <= g.t } ?? T[0]).landT), "n", g.number, "of", got.count, "truth", T.count) } }
        }
        print("\(sport.title), \(sound ? "with sound" : "no sound, shakier picture"): \(rallies) rallies, \(all) hits")
        print("    hits found \(found) of \(all), extra \(extra); seen landing within \(String(format: "%.1f", mid(offs))) ft (9 in 10: \(String(format: "%.1f", mid(offs, 0.9)))), targets \(String(format: "%.1f", mid(aims))) ft (\(String(format: "%.1f", mid(aims, 0.9)))), n \(offs.count)+\(aims.count); speed off by \(String(format: "%.1f", mid(mph))) mph (\(String(format: "%.1f", mid(mph, 0.9)))); inside margin \(inside)/\(landed); called \(calls), wrong \(wrong); live \(seen) said, \(String(format: "%.1f", mid(head))) ft, wrong \(headWrong)/\(headCalls); slowest think \(Int(slow * 1000)) ms")
        check(Double(found) > (sound ? 0.85 : 0.7) * Double(all), "finds the hits"); check(Double(extra) < (sound ? 0.1 : 0.4) * Double(all), "few made-up hits")   // a silent, shaky picture is much weaker, and these bars say how much
        print(String(format: "    in 3D: ball within %.1f ft of the truth (9 in 10: %.1f), height %.1f ft (%.1f), highest point %.1f ft (%.1f), over the net %.1f ft (%.1f)", mid(off3), mid(off3, 0.9), mid(high), mid(high, 0.9), mid(top), mid(top, 0.9), mid(net), mid(net, 0.9)))
        check(mid(off3) < 1.5 && mid(high) < 0.6, "the arc in 3D")
        check(mid(offs) < 1.6, "landings"); check(mid(aims) < 3, "targets"); check(mid(mph) < 4, "speed"); check(Double(inside) > (sound ? 0.8 : 0.7) * Double(landed), "margins are honest"); check(Double(wrong) < 0.04 * Double(max(1, calls)), "in or out")
    }
}
for (sport, R) in kept {   // the map built from those rallies
    let M = BallMap(sport), B = BallMap.balls(R), L = BallMap.points(B, .land), F = M.field(L)
    let peak = F.heat.indices.max { F.heat[$0] < F.heat[$1] }!, hot = F.centre(peak % F.cols, peak / F.cols)
    print("\(sport.title) map: \(B.count) balls, \(L.count) landings, \(B.filter { $0.reply != nil }.count) replies, hottest at \(hot.x), \(hot.y); spread \(BallMap.spread(L).map { String(format: "%.1f ft, %d rings", $0.feet, $0.rings.count) } ?? "none"); forecast \(M.proven(B).map { "\($0.hit) of \($0.of), plain guess \($0.plain)" } ?? "none")")
    check(L.allSatisfy { $0.p.y > 0 }, "every landing is across the net from the hitter")
    check(BallMap.points(B, .from).allSatisfy { $0.p.y < 1 }, "every hit is from the hitter's own end")
    check(BallMap.points(B, .met).allSatisfy { $0.p.y > -1 } && BallMap.points(B, .back).allSatisfy { $0.p.y < 0 }, "replies come from the other end and back")
    if let s = BallMap.spread(L) { let inside = L.filter { q in s.rings.contains { r in let x = q.p.x - r.at.x, y = q.p.y - r.at.y, u = x * cos(r.turn) + y * sin(r.turn), v = y * cos(r.turn) - x * sin(r.turn); return (u / r.rx) * (u / r.rx) + (v / r.ry) * (v / r.ry) <= 1.001 } }.count; check(Double(inside) >= 0.66 * Double(s.n), "rings hold two out of three") }
    check(abs(F.heat.reduce(0, +) * F.step * F.step / .pi / Double(L.count) - 1) < 0.12, "each ball adds the same heat, sharp or loose")
}
if let k = CommandLine.arguments.firstIndex(of: "-save") {   // for the picture check
    for (sport, R) in kept { try! JSONEncoder().encode(R).write(to: URL(fileURLWithPath: CommandLine.arguments[k + 1] + "/balls-\(sport.rawValue).json")) }
}
for (sport, R) in kept {   // the 3D replay
    var jump = 0.0, holes = 0, ticks = 0, stood = 0
    for rally in R { guard let p = RallyReplay(rally) else { continue }
        var last: Vec?, t = 0.0
        while t < p.length { let b = p.ball(at: t); ticks += 1; if let b { if let l = last { jump = max(jump, (b - l).length) } } else { holes += 1 }; if p.people(at: t).count == (sport == .tennis ? 2 : 4) { stood += 1 }; last = b; t += 1.0 / 60 } }
    print(String(format: "%@ replay: biggest jump between pictures %.1f ft, ball missing %d%% of the time, everyone placed %d%%", sport.title as NSString, jump, holes * 100 / max(1, ticks), stood * 100 / max(1, ticks)))
    check(jump < (sport == .tennis ? 6 : 4), "the ball never teleports"); check(holes * 10 < ticks, "few gaps")
}
let W = 64, H = 40; var heat = [Float](repeating: 0, count: W * H)   // the blob reader
for (cx, cy, a) in [(20.3, 11.6, 0.9), (50.0, 30.0, 0.5)] { for y in 0..<H { for x in 0..<W { heat[y * W + x] += Float(a * exp(-(pow(Double(x) - cx, 2) + pow(Double(y) - cy, 2)) / 4)) } } }
let S = BallSpot.find(in: heat, width: W, height: H)
check(S.count == 2 && abs(S[0].x * 64 - 20.8) < 0.1 && abs(S[0].y * 40 - 12.1) < 0.1, "reads the model's patches")
exit(failed ? 1 : 0)
