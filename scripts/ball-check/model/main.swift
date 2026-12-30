// Runs the ball model on a Mac exactly as the phone does: three pictures in, heat
// out, through the app's own reader. The scenes are made up, so the answers are known.
//   swiftc -O Sources/MotionSentry/{BallPath,BallHeat}.swift scripts/ball-check/model/main.swift -o /tmp/bm && /tmp/bm Sources/MotionSentry/ML/BallFinder.mlpackage
import CoreML
import CoreVideo
import Foundation

var s: UInt64 = 7
func u() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
func n() -> Double { (-2 * log(1 - u())).squareRoot() * cos(2 * .pi * u()) }
let W = BallHeat.width, H = BallHeat.height
let model = try MLModel(contentsOf: MLModel.compileModel(at: URL(fileURLWithPath: CommandLine.arguments[1])))
var found = 0, all = 0, worst = 0.0, slow = 0.0
for _ in 0..<12 {
    var plain = [Double](repeating: 0, count: W * H * 3)
    for i in 0..<W * H { for (c, v) in [60.0, 110, 140].enumerated() { plain[i * 3 + c] = v + 4 * n() } }
    let x = 60 + 340 * u(), y = 60 + 140 * u(), vx = 18 * u() - 9, vy = 12 * u() - 6
    var P: [CVPixelBuffer] = []
    for k in 0..<3 {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
        CVPixelBufferLockBaseAddress(b!, [])
        let p = CVPixelBufferGetBaseAddress(b!)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(b!)
        for j in 0..<H { for i in 0..<W {
            let dx = Double(i) - x - vx * Double(k), dy = Double(j) - y - vy * Double(k), g = exp(-(dx * dx + dy * dy) / 5.12)
            for (c, v) in [220.0, 240, 90].enumerated() { p[j * row + i * 4 + 2 - c] = UInt8(max(0, min(255, plain[(j * W + i) * 3 + c] * (1 - g) + v * g))) }
            p[j * row + i * 4 + 3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(b!, [])
        P.append(b!)
    }
    let t = Date()
    let heat = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["first": MLFeatureValue(pixelBuffer: P[0]), "second": MLFeatureValue(pixelBuffer: P[1]), "third": MLFeatureValue(pixelBuffer: P[2])])).featureValue(for: "heat")!.multiArrayValue!
    guard let S = BallHeat.spots(heat) else { print("unexpected output", heat.shape, heat.dataType.rawValue); exit(1) }
    slow = max(slow, -t.timeIntervalSinceNow)
    for k in 0..<3 {
        all += 1
        guard let q = S[k].first else { continue }
        let e = hypot(q.x * Double(W) - 0.5 - x - vx * Double(k), q.y * Double(H) - 0.5 - y - vy * Double(k))
        if e < 2 { found += 1; worst = max(worst, e) }
    }
}
print("ball found \(found) of \(all), furthest off \(String(format: "%.2f", worst)) pixels, slowest \(Int(slow * 1000)) ms")
exit(found >= all * 8 / 10 ? 0 : 1)
