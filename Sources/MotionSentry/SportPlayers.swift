import CoreGraphics
import Foundation
import Vision

/// The players in the current frame, with a number that stays with each one.
/// Shared by the sport layers so they agree on who is who and the body-pose
/// request runs once a frame. Capture queue only.
final class SportPlayers {
    static let shared = SportPlayers()

    typealias Joint = VNHumanBodyPoseObservation.JointName

    struct Player {
        let id: Int
        /// Normalized picture coordinates, bottom-left origin.
        let joints: [Joint: CGPoint]
        let box: CGRect
        /// Picture width over height. Normalized x and y are different sizes, so
        /// anything measuring a length or an angle has to go through `square(_:)`.
        let aspect: CGFloat

        /// Where they're standing: between the ankles, or the foot of the box.
        var feet: CGPoint {
            let ankles = [joints[.leftAnkle], joints[.rightAnkle]].compactMap { $0 }
            guard !ankles.isEmpty else { return CGPoint(x: box.midX, y: box.minY) }
            return CGPoint(x: ankles.map(\.x).reduce(0, +) / CGFloat(ankles.count),
                           y: ankles.map(\.y).reduce(0, +) / CGFloat(ankles.count))
        }

        /// A joint in units where x and y are the same size.
        func square(_ j: Joint) -> CGPoint? {
            joints[j].map { CGPoint(x: $0.x * aspect, y: $0.y) }
        }
    }

    private var frame = -1
    private var current: [Player] = []
    private var known: [(id: Int, centre: CGPoint, height: CGFloat, seen: Double)] = []
    private var nextID = 1
    private static let maxPlayers = 4

    /// This picture's players if somebody has already asked for them.
    func already(_ ctx: FrameContext) -> [Player]? { ctx.frameIndex == frame ? current : nil }

    func players(in ctx: FrameContext) throws -> [Player] {
        if ctx.frameIndex == frame { return current }
        frame = ctx.frameIndex
        SportCourt.shared.update(ctx)
        let now = ctx.timestamp.seconds
        let aspect = CGFloat(ctx.width) / CGFloat(max(1, ctx.height))

        var bodies: [([Joint: CGPoint], CGRect)] = []
        for body in try ctx.shared.bodyPoses() {
            guard let points = try? body.recognizedPoints(.all) else { continue }
            let joints = points.filter { $0.value.confidence > 0.3 }.mapValues(\.location)
            // Enough of a body to be a player rather than a scrap of one.
            guard joints.count >= 8 else { continue }
            let xs = joints.values.map(\.x), ys = joints.values.map(\.y)
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(),
                  y1 - y0 > 0.06 else { continue }
            // Joints stop at the eyes and ankles; the body goes a little past them.
            let pad = (y1 - y0) * 0.07
            let box = CGRect(x: x0 - pad / aspect, y: y0 - pad,
                             width: x1 - x0 + 2 * pad / aspect, height: y1 - y0 + 2 * pad)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !box.isNull else { continue }
            bodies.append((joints, box))
        }
        // With the court known, leave out anyone who isn't on it. If that leaves
        // nobody, the court is likelier wrong than the players.
        let court = SportCourt.shared
        if court.isFound {
            let playing = bodies.filter { joints, box in
                let y = [joints[.leftAnkle], joints[.rightAnkle]].compactMap { $0?.y }.min() ?? box.minY
                return court.courtPoint(CGPoint(x: box.midX, y: y)).map(court.isInPlay) ?? false
            }
            if !playing.isEmpty { bodies = playing }
        }
        bodies.sort { $0.1.height > $1.1.height }

        known.removeAll { now - $0.seen > 2 || now < $0.seen }
        var taken = Set<Int>()
        current = bodies.prefix(SportPlayers.maxPlayers).map { joints, box in
            let centre = CGPoint(x: box.midX, y: box.midY)
            func gap(_ c: CGPoint) -> CGFloat { hypot((c.x - centre.x) * aspect, c.y - centre.y) }
            let match = known.filter { !taken.contains($0.id) && gap($0.centre) < max($0.height, box.height) * 0.6 }
                .min { gap($0.centre) < gap($1.centre) }
            let id: Int
            if let match { id = match.id } else { id = nextID; nextID += 1 }
            taken.insert(id)
            known.removeAll { $0.id == id }
            known.append((id, centre, box.height, now))
            return Player(id: id, joints: joints, box: box, aspect: aspect)
        }
        for p in current {
            if let c = SportCourt.shared.courtPoint(p.feet), let feet = SportCourt.shared.fromNet(c) {
                SportCourt.shared.noteFromNet(feet)
            }
        }
        return current
    }

    func reset() {
        frame = -1
        current = []
        known = []
        nextID = 1
    }
}
