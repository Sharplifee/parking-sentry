// TennisCourt.swift — turning pixels into feet.
//
// Every number a tennis layer reports is a real-world measurement: miles per
// hour, feet covered, degrees of shoulder rotation. A camera gives none of
// those. It gives normalised picture coordinates, where the same ten pixels is
// two feet at the near baseline and six feet at the far one. Any attempt to
// report a speed without resolving that is a number with no meaning attached.
//
// A tennis court is the ideal answer to this, because it is one of the few
// things in the world whose dimensions are fixed by rule and painted on the
// ground in white. Mark its four corners once and the whole visible playing
// surface becomes a measured plane.
//
// What that gets you, and what it does not:
//   • Anything standing ON the court is measured properly — a player's feet,
//     and therefore position, distance covered and speed, at any depth.
//   • Anything in the air is not on that plane. A ball three feet up maps to a
//     point further from the camera than where it really is, so its speed reads
//     slightly high. BallSpeedLayer corrects for the typical contact height and
//     still reports a range rather than a single figure, because pretending to
//     a tenth of a mile an hour here would be a lie.

import Foundation
import CoreGraphics
import Combine

/// The court the camera is looking at, as marked by the operator.
final class TennisCourt: ObservableObject {

    static let shared = TennisCourt()

    /// How much of the court is in shot. A phone on a fence post usually sees
    /// one half; a camera up high behind the baseline can see all of it.
    enum Extent: String, Codable, CaseIterable, Identifiable {
        case fullSingles, fullDoubles, halfSingles, halfDoubles
        var id: String { rawValue }

        /// Court dimensions are fixed by the rules of tennis, in feet.
        /// A court is 78 ft baseline to baseline, so one half is 39 ft to the
        /// net. Singles is 27 ft wide, doubles 36 ft.
        var widthFeet: Double {
            switch self {
            case .fullSingles, .halfSingles: return 27
            case .fullDoubles, .halfDoubles: return 36
            }
        }
        var depthFeet: Double {
            switch self {
            case .fullSingles, .fullDoubles: return 78
            case .halfSingles, .halfDoubles: return 39
            }
        }
        var label: String {
            switch self {
            case .fullSingles: return "Whole court, singles lines"
            case .fullDoubles: return "Whole court, doubles lines"
            case .halfSingles: return "One half, singles lines"
            case .halfDoubles: return "One half, doubles lines"
            }
        }
        var hint: String {
            switch self {
            case .fullSingles, .fullDoubles:
                return "Both baselines in shot. Mark the four corners of the playing area."
            case .halfSingles, .halfDoubles:
                return "One baseline and the net in shot. Mark the two baseline corners, then the two net ends."
            }
        }
    }

    /// Where the iPad actually is. This is not a detail — it decides which
    /// measurements are worth reporting at all.
    ///
    /// Every broadcast tennis system is mounted high, looking down, and that is
    /// what makes the far half of the court measurable. An iPad standing on the
    /// ground has no such luxury: the far baseline sits a few pixels below the
    /// horizon, where a projective transform diverges and one pixel of noise is
    /// worth many feet. The honest response is not a cleverer solve, it is to
    /// know which parts of the picture are usable and refuse the rest.
    enum Placement: String, Codable, CaseIterable, Identifiable {
        /// On the ground in a corner, looking diagonally along the court.
        case corner
        /// On the ground at the side, level with the net, looking straight
        /// across one half.
        case sideOn
        var id: String { rawValue }

        var label: String {
            switch self {
            case .corner: return "Corner of the court, on the ground"
            case .sideOn: return "Side of the court, level with the net"
            }
        }

        var hint: String {
            switch self {
            case .corner:
                return "Good for movement and court coverage. The far half is heavily foreshortened from down there, so readings past the service line are marked unreliable rather than guessed at."
            case .sideOn:
                return "The best placement for ball speed and stroke form. The ball crosses the picture almost side-on, so its distance barely changes and the speed is close to true."
            }
        }

        /// How much of the reported ball speed to trust, as a plus-or-minus
        /// fraction. Side-on keeps the ball at a near-constant distance, so the
        /// ground-plane assumption costs little; from a corner the ball moves
        /// away from the camera through the shot and the same assumption costs a
        /// great deal more.
        var ballTolerance: Double {
            switch self {
            case .sideOn: return 0.10
            case .corner: return 0.22
            }
        }

        /// Beyond this fraction of the court's depth, nothing is reported.
        /// From the side the whole half is close and usable; from a corner on
        /// the ground the back of the court is past the point of meaning.
        var usableDepthFraction: Double {
            switch self {
            case .sideOn: return 1.0
            case .corner: return 0.62
            }
        }
    }

    struct Marking: Codable, Equatable {
        /// Normalised, bottom-left origin, in the order the operator tapped:
        /// near-left, near-right, far-right, far-left.
        var corners: [CGPoint]
        var extent: Extent
        var placement: Placement
        var markedAt: Date
    }

    @Published var marking: Marking? {
        didSet { persist(); rebuild() }
    }

    /// Row-major 3x3 image-to-court matrix, rebuilt whenever the marking
    /// changes. Nil until four usable corners exist.
    private(set) var homography: [Double]?
    /// A copy the capture queue may read; `homography` is rebuilt on the main
    /// actor when the operator re-marks.
    private let lock = NSLock()
    private var queueHomography: [Double]?
    /// The rest of what the capture queue needs. `marking` is @Published, and
    /// three layers read the court on every frame from the capture thread, so
    /// the parts they touch are mirrored here under the same lock as the matrix
    /// rather than reaching into observable state off the main actor.
    private var queueCorners: [CGPoint] = []
    private var queueExtent: Extent = .halfSingles
    private var queuePlacement: Placement = .sideOn

    var isCalibrated: Bool {
        lock.lock(); defer { lock.unlock() }
        return queueHomography != nil
    }

    var extent: Extent {
        lock.lock(); defer { lock.unlock() }
        return queueExtent
    }
    var placement: Placement {
        lock.lock(); defer { lock.unlock() }
        return queuePlacement
    }
    /// The marked corners, safe to read from any thread.
    var corners: [CGPoint] {
        lock.lock(); defer { lock.unlock() }
        return queueCorners
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: "tennisCourt"),
           let decoded = try? JSONDecoder().decode(Marking.self, from: data) {
            marking = decoded
        }
        // didSet does not run for an assignment in init, and a court restored
        // from storage with no matrix built is a court that silently measures
        // nothing — the same bug the zones had.
        rebuild()
    }

    private func persist() {
        guard let marking, let data = try? JSONEncoder().encode(marking) else {
            UserDefaults.standard.removeObject(forKey: "tennisCourt")
            return
        }
        UserDefaults.standard.set(data, forKey: "tennisCourt")
    }

    func clear() {
        marking = nil
        EventLog.action("tennis.court.cleared", [:])
    }

    func mark(corners: [CGPoint], extent: Extent, placement: Placement) {
        guard corners.count == 4 else { return }
        marking = Marking(corners: corners, extent: extent,
                          placement: placement, markedAt: Date())
        EventLog.action("tennis.court.marked", [
            "extent": extent.rawValue,
            "placement": placement.rawValue,
            "solved": homography != nil
        ])
    }

    // MARK: Building the transform

    private func rebuild() {
        var built: [Double]?
        if let marking {
            let w = marking.extent.widthFeet
            let d = marking.extent.depthFeet
            // The four corners in court feet, matching the tap order.
            let court = [CGPoint(x: 0, y: 0), CGPoint(x: w, y: 0),
                         CGPoint(x: w, y: d), CGPoint(x: 0, y: d)]
            built = TennisCourt.solveHomography(from: marking.corners, to: court)
        }
        homography = built
        lock.lock()
        queueHomography = built
        queueCorners = marking?.corners ?? []
        queueExtent = marking?.extent ?? .halfSingles
        queuePlacement = marking?.placement ?? .sideOn
        lock.unlock()
    }

    /// Where a picture point sits on the court, in feet.
    ///
    /// Returns nil when the court is not marked, or when the point maps behind
    /// the camera's horizon — which happens for anything above the far baseline,
    /// where the projection diverges and a "distance" would be meaningless.
    func courtPoint(_ p: CGPoint) -> CGPoint? {
        lock.lock(); let h = queueHomography; lock.unlock()
        guard let h else { return nil }
        let denom = h[6] * Double(p.x) + h[7] * Double(p.y) + h[8]
        guard abs(denom) > 1e-9 else { return nil }
        let x = (h[0] * Double(p.x) + h[1] * Double(p.y) + h[2]) / denom
        let y = (h[3] * Double(p.x) + h[4] * Double(p.y) + h[5]) / denom
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Straight-line distance in feet between two picture points, measured
    /// across the court surface.
    func feet(from a: CGPoint, to b: CGPoint) -> Double? {
        guard let ca = courtPoint(a), let cb = courtPoint(b) else { return nil }
        let dx = Double(cb.x - ca.x), dy = Double(cb.y - ca.y)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Whether a court position is inside the painted lines, with a margin.
    func isOnCourt(_ court: CGPoint, marginFeet: Double = 6) -> Bool {
        court.x > -marginFeet && court.x < extent.widthFeet + marginFeet
            && court.y > -marginFeet && court.y < extent.depthFeet + marginFeet
    }

    /// Whether a court position is close enough to the camera to mean anything.
    ///
    /// This is the check that keeps a court-level camera honest. The scale of a
    /// projective transform runs as one over the square of its denominator, and
    /// that denominator goes to zero at the horizon. From an iPad on the ground
    /// the far baseline is almost there, so a player's foot wobbling by a pixel
    /// back there swings their reported position by yards and their speed by
    /// tens of miles an hour. Rather than publish that, anything past the
    /// placement's usable depth is dropped.
    func isMeasurable(_ court: CGPoint) -> Bool {
        guard isOnCourt(court) else { return false }
        let limit = extent.depthFeet * placement.usableDepthFraction
        return court.y <= limit
    }

    /// Where the usable region ends, in feet from the near baseline. Shown to
    /// the operator so the limit is visible rather than mysterious.
    var usableDepthFeet: Double {
        extent.depthFeet * placement.usableDepthFraction
    }

    // MARK: The solve

    /// Fits the 3x3 projective transform that carries four picture points onto
    /// four known court points.
    ///
    /// Four correspondences give eight equations, and a homography has eight
    /// degrees of freedom once the bottom-right element is fixed at one, so this
    /// is an exact solve rather than a fit — no least squares, no iteration.
    /// Each correspondence contributes two rows:
    ///
    ///   h0·x + h1·y + h2 − h6·x·X − h7·y·X = X
    ///   h3·x + h4·y + h5 − h6·x·Y − h7·y·Y = Y
    ///
    /// Returns nil when the four points are degenerate — three in a line, or two
    /// on top of each other — which is exactly what a careless set of taps
    /// produces, and which would otherwise yield a matrix full of infinities
    /// that silently poisons every measurement downstream.
    static func solveHomography(from image: [CGPoint], to court: [CGPoint]) -> [Double]? {
        guard image.count == 4, court.count == 4 else { return nil }

        var a = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
        var b = [Double](repeating: 0, count: 8)

        for i in 0..<4 {
            let x = Double(image[i].x), y = Double(image[i].y)
            let X = Double(court[i].x), Y = Double(court[i].y)
            let r = i * 2
            a[r] = [x, y, 1, 0, 0, 0, -x * X, -y * X]
            b[r] = X
            a[r + 1] = [0, 0, 0, x, y, 1, -x * Y, -y * Y]
            b[r + 1] = Y
        }

        guard let h = gaussJordan(&a, &b) else { return nil }
        let full = h + [1.0]
        guard full.allSatisfy({ $0.isFinite }) else { return nil }

        // Prove it before trusting it: push the marked corners back through and
        // check they land on the court corners. A degenerate set of taps can
        // still produce a finite matrix that maps everything to nonsense, and a
        // silently wrong scale is worse than no scale at all.
        for i in 0..<4 {
            let x = Double(image[i].x), y = Double(image[i].y)
            let denom = full[6] * x + full[7] * y + full[8]
            guard abs(denom) > 1e-9 else { return nil }
            let mx = (full[0] * x + full[1] * y + full[2]) / denom
            let my = (full[3] * x + full[4] * y + full[5]) / denom
            guard abs(mx - Double(court[i].x)) < 0.25,
                  abs(my - Double(court[i].y)) < 0.25 else { return nil }
        }
        return full
    }

    /// Gauss-Jordan with partial pivoting. Eight by eight, once per marking.
    private static func gaussJordan(_ a: inout [[Double]], _ b: inout [Double]) -> [Double]? {
        let n = b.count
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<n where abs(a[r][col]) > abs(a[pivot][col]) { pivot = r }
            guard abs(a[pivot][col]) > 1e-10 else { return nil }
            if pivot != col {
                a.swapAt(pivot, col)
                b.swapAt(pivot, col)
            }
            let d = a[col][col]
            for r in 0..<n where r != col {
                let f = a[r][col] / d
                guard f != 0 else { continue }
                for c in col..<n { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        return (0..<n).map { b[$0] / a[$0][$0] }
    }

    // MARK: Units

    /// Feet per second to miles per hour. Tennis is reported in mph everywhere
    /// in the sport, and so is everything else in this app.
    static func mph(feetPerSecond: Double) -> Double { feetPerSecond * 0.681818 }
}
