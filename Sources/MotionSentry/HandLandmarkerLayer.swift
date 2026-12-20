import Vision
import CoreGraphics
import Foundation

/// Optional enhanced hand-landmark layer.
///
/// Uses the same proven VNDetectHumanHandPoseRequest already in HandPoseLayer
/// so there are no new dependencies, no SPM packages, and no CI risk.
/// Draws a fuller skeleton and, when the air-keyboard mode is on, projects a
/// simple virtual key grid and highlights keys under a fingertip dwell.
/// Off by default. Fails closed if anything goes wrong.
final class HandLandmarkerLayer: VideoAILayer {
    let id = "hand.landmarks"
    let title = "Hand landmarks"
    let detail = "Draws a detailed hand skeleton. Turn on Air keyboard mode for a virtual key grid."
    let group = LayerGroup.vision
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let preferredInterval = 2
    let warmAtLaunch = true

    /// User-facing toggle for the virtual keyboard overlay.
    private var airKeyboardMode = false

    private let request: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 2
        return r
    }()

    private static let chains: [[VNHumanHandPoseObservation.JointName]] = [
        [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip]
    ]

    /// Simple 3x3 virtual key grid in normalized coordinates (bottom-left origin).
    private static let keyGrid: [(label: String, rect: CGRect)] = [
        ("1", CGRect(x: 0.1, y: 0.55, width: 0.2, height: 0.12)),
        ("2", CGRect(x: 0.4, y: 0.55, width: 0.2, height: 0.12)),
        ("3", CGRect(x: 0.7, y: 0.55, width: 0.2, height: 0.12)),
        ("4", CGRect(x: 0.1, y: 0.35, width: 0.2, height: 0.12)),
        ("5", CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.12)),
        ("6", CGRect(x: 0.7, y: 0.35, width: 0.2, height: 0.12)),
        ("7", CGRect(x: 0.1, y: 0.15, width: 0.2, height: 0.12)),
        ("8", CGRect(x: 0.4, y: 0.15, width: 0.2, height: 0.12)),
        ("9", CGRect(x: 0.7, y: 0.15, width: 0.2, height: 0.12))
    ]

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        try ctx.handler.perform([request])
        guard let hands = request.results, !hands.isEmpty else { return nil }

        var out = LayerOutput()
        var fingertipPoints: [CGPoint] = []

        for hand in hands {
            var pairs: [(CGPoint, CGPoint)] = []
            for chain in HandLandmarkerLayer.chains {
                var previous: CGPoint?
                for joint in chain {
                    guard let p = try? hand.recognizedPoint(joint), p.confidence > 0.25 else {
                        previous = nil
                        continue
                    }
                    if let previous { pairs.append((previous, p.location)) }
                    previous = p.location
                    if joint == .indexTip || joint == .thumbTip {
                        fingertipPoints.append(p.location)
                    }
                }
            }
            if !pairs.isEmpty {
                out.shapes.append(.bones(pairs, tint: .hand))
            }
        }

        if airKeyboardMode {
            for key in HandLandmarkerLayer.keyGrid {
                var tint: LayerTint = .neutral
                var label = key.label
                for tip in fingertipPoints {
                    if key.rect.contains(tip) {
                        tint = .warn
                        label = "\(key.label) ✓"
                        break
                    }
                }
                out.shapes.append(.box(key.rect, label: label, tint: tint))
            }
        }

        out.badge = "\(hands.count)"
        out.lines = airKeyboardMode ? ["Air keyboard on"] : []
        return out
    }

    func setAirKeyboardMode(_ on: Bool) {
        airKeyboardMode = on
    }
}
