// TennisLayers.swift — court movement, stroke form and ball speed.
//
// Three layers, and they divide along a line worth knowing about: two of them
// need the court marked and one does not.
//
// Movement and ball speed report distances, so they are useless without a scale
// and say so rather than quietly reporting pixels dressed up as miles per hour.
// Stroke form reports angles — how deep the knees are, how far the shoulders
// have turned ahead of the hips — and an angle is the same angle at any
// distance, so that one works the moment it is switched on.

import Foundation
import Vision
import CoreGraphics
import AVFoundation

// MARK: - Court movement

/// Where the player is, how fast, and how far they have run.
///
/// Position is taken from the bottom edge of the player's box rather than its
/// centre, because feet are on the court and a torso is not. That one choice is
/// what makes this measure the ground plane the court marking describes; using
/// the centre would put the player a few feet behind themselves and make every
/// distance wrong by a bit more the further away they stood.
final class CourtMovementLayer: VideoAILayer {
    let id = "tennis.movement"
    let title = "Court movement"
    let detail = "How fast the player is moving, how far they have covered, and where they are on the court. Needs the court marked."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    var availability: LayerAvailability {
        TennisCourt.shared.isCalibrated
            ? .available
            : .needsSetup("Mark the court first — the draw button, then Tennis court")
    }
    let preferredInterval = 1
    let warmAtLaunch = false

    private struct Step {
        let court: CGPoint
        let at: Double
    }

    private var history: [Int: [Step]] = [:]
    private var distanceFeet: [Int: Double] = [:]
    private var topMPH: [Int: Double] = [:]
    private var sessionFeet = 0.0
    private var sessionTopMPH = 0.0

    func cool() {
        history.removeAll(); distanceFeet.removeAll(); topMPH.removeAll()
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let court = TennisCourt.shared
        guard court.isCalibrated else { return nil }

        let now = ctx.timestamp.seconds
        guard now.isFinite else { return nil }

        var out = LayerOutput()
        var liveSpeeds: [Double] = []

        // misses == 0 matters here: a hidden track is carried with a predicted
        // box so its identity survives, and measuring that prediction as real
        // movement would invent distance the player never covered.
        for track in ctx.tracks where track.label.lowercased() == "person"
            && track.misses == 0 {
            // Feet, not middle.
            let feetPoint = CGPoint(x: track.box.midX, y: track.box.minY)
            guard let here = court.courtPoint(feetPoint) else { continue }
            guard court.isMeasurable(here) else {
                // Past the usable depth the projection is diverging, so this is
                // reported as out of range rather than measured badly.
                out.shapes.append(.label("too far to measure",
                                         at: CGPoint(x: track.box.midX, y: track.box.maxY),
                                         tint: .warn))
                continue
            }

            var steps = history[track.id] ?? []
            if let last = steps.last {
                let dx = Double(here.x - last.court.x)
                let dy = Double(here.y - last.court.y)
                let moved = (dx * dx + dy * dy).squareRoot()
                // A foot of jitter per frame at thirty frames a second would
                // accumulate into a mile of imaginary running over a match, so
                // movement under three inches is treated as standing still.
                if moved > 0.25, moved < 15 {
                    distanceFeet[track.id, default: 0] += moved
                    sessionFeet += moved
                }
            }
            steps.append(Step(court: here, at: now))
            // About two seconds of history at full rate.
            if steps.count > 60 { steps.removeFirst(steps.count - 60) }
            history[track.id] = steps

            // Speed over a window rather than frame to frame: a single frame's
            // gap is a few hundredths of a second, and dividing position noise
            // by that produces speeds no human has ever run.
            if let window = steps.last(where: { now - $0.at >= 0.3 }) ?? steps.first,
               now - window.at > 0.08 {
                let dx = Double(here.x - window.court.x)
                let dy = Double(here.y - window.court.y)
                let fps = (dx * dx + dy * dy).squareRoot() / (now - window.at)
                let mph = TennisCourt.mph(feetPerSecond: fps)
                if mph.isFinite, mph < 30 {
                    liveSpeeds.append(mph)
                    if mph > (topMPH[track.id] ?? 0) { topMPH[track.id] = mph }
                    if mph > sessionTopMPH { sessionTopMPH = mph }
                }
            }

            // The path behind them, in picture space so it draws over the court.
            let trail = steps.suffix(45).compactMap { step -> CGPoint? in
                guard let p = imagePoint(for: step.court, court: court) else { return nil }
                return p
            }
            if trail.count > 2 { out.shapes.append(.polyline(trail, tint: .flow)) }

            let covered = distanceFeet[track.id] ?? 0
            let best = topMPH[track.id] ?? 0
            let speedNow = liveSpeeds.last ?? 0
            out.shapes.append(.label(
                String(format: "%.1f mph · %.0f ft covered · best %.1f", speedNow, covered, best),
                at: CGPoint(x: track.box.midX, y: track.box.maxY),
                tint: .flow))
        }

        if let fastest = liveSpeeds.max() {
            out.badge = String(format: "%.1f mph", fastest)
        }
        if sessionFeet > 1 {
            out.total = String(format: "%.0f ft covered · top %.1f mph", sessionFeet, sessionTopMPH)
        }
        return out.isEmpty ? nil : out
    }

    /// Court feet back to a picture point, for drawing the trail. The homography
    /// only runs one way, so this re-derives the picture position from the
    /// stored history's own source rather than inverting the matrix.
    private func imagePoint(for courtPoint: CGPoint, court: TennisCourt) -> CGPoint? {
        let corners = court.corners
        guard corners.count == 4 else { return nil }
        let w = court.extent.widthFeet, d = court.extent.depthFeet
        guard w > 0, d > 0 else { return nil }
        // Bilinear across the marked quad is not the projective inverse, but the
        // error over a trail that is only there to show the shape of the running
        // is far below a line's width, and it costs nothing.
        let u = min(max(Double(courtPoint.x) / w, 0), 1)
        let v = min(max(Double(courtPoint.y) / d, 0), 1)
        let nl = corners[0], nr = corners[1]
        let fr = corners[2], fl = corners[3]
        let near = CGPoint(x: nl.x + (nr.x - nl.x) * u, y: nl.y + (nr.y - nl.y) * u)
        let far  = CGPoint(x: fl.x + (fr.x - fl.x) * u, y: fl.y + (fr.y - fl.y) * u)
        return CGPoint(x: near.x + (far.x - near.x) * v,
                       y: near.y + (far.y - near.y) * v)
    }
}

// MARK: - Stroke form

/// Body position through the stroke, in degrees.
///
/// The four things measured here are the ones coaching and biomechanics research
/// actually key on, and all four are ratios or angles, so none of them need the
/// court marked:
///
///   • Knee bend — how low the player is loading. A straight-legged ready
///     position is the most common fault in club tennis.
///   • Shoulders ahead of hips — the separation between the shoulder line and
///     the hip line. This is the coil that stores energy before it unwinds into
///     the ball, and it is the single most studied number in the sport.
///   • Contact height — where the hitting wrist is relative to the shoulder,
///     scaled by the player's own torso so it holds at any distance.
///   • Balance — how far the head sits outside the base of the feet.
final class StrokeFormLayer: VideoAILayer {
    let id = "tennis.form"
    let title = "Stroke form"
    let detail = "Knee bend, how far the shoulders have turned ahead of the hips, contact height and balance. Works without marking the court."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let preferredInterval = 2
    let warmAtLaunch = false

    private var deepestKnee = 180.0
    private var mostSeparation = 0.0
    private var highestContact = -5.0

    func cool() {
        deepestKnee = 180; mostSeparation = 0; highestContact = -5
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        // The biggest player in the picture. Points come back with x and y in the
        // same units: measured on raw normalized points, a widescreen picture
        // squashes sideways distances and every angle comes out wrong.
        guard let person = try TennisPlayers.shared.players(in: ctx).first else { return nil }
        func point(_ j: VNHumanBodyPoseObservation.JointName) -> CGPoint? { person.square(j) }

        var readings: [String] = []
        var out = LayerOutput()

        // --- Knee bend: the angle at the knee, taking whichever leg is loaded.
        var knee: Double?
        typealias Joint = VNHumanBodyPoseObservation.JointName
        let legs: [(Joint, Joint, Joint)] = [
            (Joint.leftHip, Joint.leftKnee, Joint.leftAnkle),
            (Joint.rightHip, Joint.rightKnee, Joint.rightAnkle)
        ]
        for (h, k, a) in legs {
            guard let ph = point(h), let pk = point(k), let pa = point(a) else { continue }
            let angle = Self.angle(at: pk, from: ph, to: pa)
            if knee == nil || angle < knee! { knee = angle }
        }
        if let knee {
            if knee < deepestKnee { deepestKnee = knee }
            let verdict: String
            switch knee {
            case ..<110: verdict = "deep"
            case ..<140: verdict = "loaded"
            case ..<165: verdict = "shallow"
            default:     verdict = "straight"
            }
            readings.append(String(format: "knees %.0f° (%@)", knee, verdict))
        }

        // --- Shoulders ahead of hips: the coil.
        if let ls = point(.leftShoulder), let rs = point(.rightShoulder),
           let lh = point(.leftHip), let rh = point(.rightHip) {
            let shoulderLine = atan2(Double(rs.y - ls.y), Double(rs.x - ls.x))
            let hipLine = atan2(Double(rh.y - lh.y), Double(rh.x - lh.x))
            // Both lines are axes rather than directions, so a raw difference
            // can come back near 180° for two nearly-parallel lines. Folding
            // onto a half turn is what keeps "barely turned" from reading as
            // "fully coiled".
            var separation = abs(shoulderLine - hipLine) * 180 / .pi
            if separation > 90 { separation = 180 - separation }
            if separation > mostSeparation { mostSeparation = separation }
            readings.append(String(format: "shoulders %.0f° ahead of hips", separation))
        }

        // --- Contact height, scaled by the player's own torso.
        if let neck = point(.neck), let root = point(.root) {
            let torso = Double(neck.y - root.y)
            if torso > 0.02 {
                let wrists = [point(.rightWrist), point(.leftWrist)].compactMap { $0 }
                if let highest = wrists.max(by: { $0.y < $1.y }) {
                    let relative = (Double(highest.y - neck.y)) / torso
                    if relative > highestContact { highestContact = relative }
                    let where_: String
                    switch relative {
                    case 0.5...:     where_ = "overhead"
                    case 0.1..<0.5:  where_ = "above the shoulder"
                    case -0.4..<0.1: where_ = "shoulder height"
                    case -1.0..<(-0.4): where_ = "waist height"
                    default:         where_ = "low"
                    }
                    readings.append("contact \(where_)")
                }
            }
        }

        // --- Balance: head over the base of support.
        if let neck = point(.neck), let la = point(.leftAnkle), let ra = point(.rightAnkle) {
            let baseX = Double(la.x + ra.x) / 2
            let height = abs(Double(neck.y - (la.y + ra.y) / 2))
            if height > 0.05 {
                let lean = abs(Double(neck.x) - baseX) / height
                let verdict = lean < 0.12 ? "balanced" : (lean < 0.28 ? "leaning" : "off balance")
                readings.append(verdict)
            }
        }

        guard !readings.isEmpty else { return nil }
        out.lines = [readings.joined(separator: " · ")]
        if let knee { out.badge = String(format: "%.0f° knees", knee) }
        if deepestKnee < 180 {
            out.total = String(format: "deepest %.0f° · most coil %.0f°", deepestKnee, mostSeparation)
        }
        return out
    }

    /// The interior angle at `vertex`, in degrees.
    private static func angle(at vertex: CGPoint, from a: CGPoint, to b: CGPoint) -> Double {
        let v1 = CGPoint(x: a.x - vertex.x, y: a.y - vertex.y)
        let v2 = CGPoint(x: b.x - vertex.x, y: b.y - vertex.y)
        let dot = Double(v1.x * v2.x + v1.y * v2.y)
        let m1 = Double((v1.x * v1.x + v1.y * v1.y).squareRoot())
        let m2 = Double((v2.x * v2.x + v2.y * v2.y).squareRoot())
        guard m1 > 1e-6, m2 > 1e-6 else { return 180 }
        return acos(min(max(dot / (m1 * m2), -1), 1)) * 180 / .pi
    }
}

// MARK: - Ball speed

/// How fast the ball is travelling, in miles per hour.
///
/// Vision has a request built for exactly this: it looks for small objects
/// following a parabola across consecutive frames and hands back the fitted
/// path. That solves the hard half — finding a motion-blurred ball nobody could
/// reliably box with an object detector.
///
/// The honest limitation is height. The court marking measures the ground, and
/// a ball in the air projects onto that ground further from the camera than it
/// really is, so a ball struck at shoulder height reads fast. Rather than invent
/// a correction that would need the camera's own height and tilt to mean
/// anything, this reports a range and says which readings to trust: a ball
/// tracked low — just before or after the bounce — is close to the truth, and a
/// high serve is the worst case.
final class BallSpeedLayer: VideoAILayer {
    let id = "tennis.ball"
    let title = "Ball speed"
    let detail = "Tracks the ball and reports how fast it is going, as a range. Best with the iPad at the side of the court level with the net. Needs the court marked."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    var availability: LayerAvailability {
        TennisCourt.shared.isCalibrated
            ? .available
            : .needsSetup("Mark the court first — the draw button, then Tennis court")
    }
    let warmAtLaunch = false

    private var request: VNDetectTrajectoriesRequest?
    private var shots = 0
    private var fastest = 0.0
    private var lastShotAt = 0.0

    func warm() {
        guard request == nil else { return }
        // Five is the shortest path the request will report, and a tennis ball
        // crosses the frame in a handful of frames, so a longer window would
        // simply never fill. The radius bounds are a tennis ball's share of the
        // picture from behind a baseline: small, but not a compression artefact.
        let r = VNDetectTrajectoriesRequest(frameAnalysisSpacing: .zero, trajectoryLength: 5)
        r.objectMinimumNormalizedRadius = 0.002
        r.objectMaximumNormalizedRadius = 0.05
        request = r
    }

    func cool() {
        request = nil; shots = 0; fastest = 0; lastShotAt = 0
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        guard let request, TennisCourt.shared.isCalibrated else { return nil }
        try ctx.handler.perform([request])
        guard let paths = request.results, !paths.isEmpty else { return nil }

        let court = TennisCourt.shared
        var out = LayerOutput()
        var best: Double?

        for path in paths {
            let points = path.detectedPoints.map(\.location)
            guard points.count >= 3,
                  let first = points.first, let last = points.last else { continue }

            // Prefer Vision's own span for the path; fall back to the frame
            // clock if it comes back empty, because a zero here would divide
            // a real distance by nothing.
            var seconds = path.timeRange.duration.seconds
            if !(seconds > 0.001) { seconds = Double(points.count - 1) / 30.0 }

            // Both ends of the path have to be in the part of the court this
            // placement can actually measure, or the speed is noise.
            guard let a = court.courtPoint(first), let b = court.courtPoint(last),
                  court.isMeasurable(a), court.isMeasurable(b) else { continue }
            guard let feet = court.feet(from: first, to: last), feet > 0.5 else { continue }
            let mph = TennisCourt.mph(feetPerSecond: feet / seconds)

            // A tennis ball does not travel at four miles an hour, and the
            // fastest serve ever recorded is about 163. Anything outside that is
            // a bird, a bug on the lens, or a path fitted to noise.
            guard mph > 15, mph < 170 else { continue }

            out.shapes.append(.polyline(points, tint: .alert))
            out.shapes.append(.label(String(format: "%.0f mph", mph),
                                     at: last, tint: .alert))
            if best == nil || mph > best! { best = mph }

            // One strike can be reported over several consecutive frames as the
            // path grows, so a shot is only counted once per half second.
            let now = ctx.timestamp.seconds
            if now - lastShotAt > 0.5 {
                lastShotAt = now
                shots += 1
                if mph > fastest { fastest = mph }
            }
        }

        if let best {
            // Reported as a band, and how wide the band is depends on where the
            // iPad is standing. A single figure would imply a precision the
            // ground-plane assumption cannot support from any placement.
            let tol = court.placement.ballTolerance
            out.badge = String(format: "%.0f–%.0f mph", best * (1 - tol), best * (1 + tol))
        }
        if shots > 0 {
            out.total = String(format: "%d shots · fastest about %.0f mph", shots, fastest)
        }
        return out.isEmpty ? nil : out
    }
}
