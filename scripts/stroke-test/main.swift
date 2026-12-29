// Runs the app's StrokeReader over fourteen real swings (swings.csv: clip, frame
// at 30 fps, racket hand out, racket hand up) and checks every name.
//   swiftc Sources/MotionSentry/StrokeReader.swift scripts/stroke-test/main.swift -o /tmp/st && /tmp/st scripts/stroke-test/swings.csv
import Foundation

let rows = try! String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    .split(separator: "\n").map { $0.split(separator: ",").map { Double($0)! } }
let truth: [(Double, TennisStroke)] = [
    (58, .forehandGroundstroke), (143, .forehandGroundstroke),
    (217, .backhandVolley), (277, .backhandVolley), (338, .backhandVolley),
    (396, .forehandVolley), (522, .forehandVolley), (594, .forehandVolley),
    (650, .forehandVolley), (712, .forehandVolley),
    (778, .backhandGroundstroke), (852, .backhandGroundstroke),
    (928, .backhandGroundstroke), (1003, .backhandGroundstroke)]

var failed = false
for step in [1, 2, 3] {
    for start in 0..<step {
        var found: [(Double, TennisStroke)] = []
        var reader = StrokeReader(), clip = -1.0
        for row in rows where (Int(row[1]) - start) % step == 0 {
            if row[0] != clip { clip = row[0]; reader = StrokeReader() }
            if let s = reader.feed(t: row[1] / 30, own: row[2], height: row[3]) { found.append((row[1], s)) }
        }
        let right = truth.filter { t in found.contains { $0.1 == t.1 && $0.0 > t.0 - 5 && $0.0 < t.0 + 35 } }.count
        print("\(30 / step) fps, offset \(start): \(right) of \(truth.count) right, \(found.count) called")
        if step < 3, right != truth.count || found.count != truth.count { failed = true }
    }
}

// A made-up serve: racket hand from the ready position, up overhead, down across.
var reader = StrokeReader(), serve: [TennisStroke] = []
let path: [(Double, Double, Double)] = [(0, 0.3, -0.8), (0.6, 0.6, -0.5), (1.0, 0.7, 0.2), (1.2, 0.3, 1.0),
                                        (1.3, 0.1, 1.1), (1.45, -0.3, 0.1), (1.6, -0.6, -0.9), (2.4, 0.3, -0.8), (3.5, 0.3, -0.8)]
for f in 0..<105 {
    let t = Double(f) / 30
    let i = path.lastIndex { $0.0 <= t }!
    let a = path[i], b = path[min(i + 1, path.count - 1)]
    let k = b.0 > a.0 ? (t - a.0) / (b.0 - a.0) : 0
    if let s = reader.feed(t: t, own: a.1 + (b.1 - a.1) * k, height: a.2 + (b.2 - a.2) * k) { serve.append(s) }
}
print("made-up serve:", serve.map(\.rawValue))
if serve != [.overhead] { failed = true }
exit(failed ? 1 : 0)
