import CoreML
import Foundation

/// Reads what `BallFinder` hands back: a heat map for each of the three pictures,
/// hot where a ball is.
enum BallHeat {
    static let width = 512, height = 288

    static func spots(_ heat: MLMultiArray) -> [[BallSpot]]? {
        let W = width, H = height, S = heat.strides.map(\.intValue)
        guard heat.shape.map(\.intValue) == [1, 3, H, W] else { return nil }
        var flat = [Float](repeating: 0, count: W * H)
        return (0..<3).map { k in
            heat.withUnsafeBytes { raw in
                for y in 0..<H { for x in 0..<W {
                    let o = k * S[1] + y * S[2] + x * S[3]
                    switch heat.dataType {
                    case .float32: flat[y * W + x] = raw.load(fromByteOffset: o * 4, as: Float.self)
                    case .float16: flat[y * W + x] = half(raw.load(fromByteOffset: o * 2, as: UInt16.self))
                    default: flat[y * W + x] = 0
                    }
                } }
            }
            return flat.withUnsafeBufferPointer { BallSpot.find(in: $0.baseAddress!, width: W, height: H) }
        }
    }
    /// A 16-bit float opened out. Heat runs from 0 to 1, so nothing special to handle.
    private static func half(_ v: UInt16) -> Float {
        let e = Int(v >> 10) & 31, m = Float(v & 1023)
        return e == 0 ? m * 5.9604645e-8 : Float(sign: .plus, exponent: e - 15, significand: 1 + m / 1024)
    }
}
