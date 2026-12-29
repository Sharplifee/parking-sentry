// SportLayers.swift — court movement, stroke form and ball speed, for whichever
// sport is on the court in front of the camera.
//
// Movement and ball speed are in feet and miles an hour, so they wait until
// SportCourt has found the court. Stroke form is angles, which are the same at
// any distance, so it works straight away.

import Foundation
import Vision
import CoreGraphics
import AVFoundation

// MARK: - Court movement

/// Where each player is, how fast, and how far they have run. In pickleball it
/// also says who has made it up to the kitchen line.
final class CourtMovementLayer: VideoAILayer {
    let id = "sport.movement"
    let title = "Court movement"
    let detail = "How fast each player is moving and how far they have run. In pickleball it also shows who is up at the kitchen line. Starts once the court is found."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false

    private struct Runner {
        var steps: [(at: Double, spot: CGPoint)] = []
        /// Last spot counted toward distance, so slow drift still adds up and
        /// jitter doesn't.
        var counted: CGPoint?
        var feet = 0.0
        var top = 0.0
    }

    private var runners: [Int: Runner] = [:]
    private var sessionFeet = 0.0
    private var sessionTop = 0.0
    private var sport: CourtSport?

    func cool() {
        runners = [:]
        sessionFeet = 0
        sessionTop = 0
        sport = nil
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let court = SportCourt.shared
        let players = try SportPlayers.shared.players(in: ctx)
        guard let now = court.sport else { return nil }
        if now != sport { cool(); sport = now }
        let t = ctx.timestamp.seconds
        guard t.isFinite else { return nil }

        var out = LayerOutput()
        var fastest: Double?
        var atKitchen = 0
        for p in players {
            guard let spot = court.courtPoint(p.feet), court.isInPlay(spot) else { continue }
            guard court.isMeasurable(spot) else {
                out.shapes.append(.label("too far to measure", at: CGPoint(x: p.box.midX, y: p.box.maxY), tint: .warn))
                continue
            }
            var r = runners[p.id] ?? Runner()
            // Seen again after a gap: carry on from here, don't count the jump.
            if let last = r.steps.last, t - last.at > 1 || t < last.at { r.steps = []; r.counted = nil }
            r.steps.append((t, spot))
            r.steps.removeAll { t - $0.at > 2 }

            if let from = r.counted {
                let moved = Double(hypot(spot.x - from.x, spot.y - from.y))
                if moved > 1 {
                    if moved < 15 { r.feet += moved; sessionFeet += moved }
                    r.counted = spot
                }
            } else { r.counted = spot }

            // Over about a third of a second: frame to frame is mostly noise.
            var mph = 0.0
            if let from = r.steps.last(where: { t - $0.at >= 0.3 }) {
                let speed = SportCourt.mph(feetPerSecond:
                    Double(hypot(spot.x - from.spot.x, spot.y - from.spot.y)) / (t - from.at))
                if speed < 25 {
                    mph = speed
                    r.top = max(r.top, speed)
                    sessionTop = max(sessionTop, speed)
                }
            }
            fastest = max(fastest ?? 0, mph)

            let trail = r.steps.compactMap { court.imagePoint($0.spot) }
            if trail.count > 2 { out.shapes.append(.polyline(trail, tint: .flow)) }

            var caption = String(format: "%.1f mph · %.0f ft run · best %.1f", mph, r.feet, r.top)
            // The kitchen line is 7 feet from the net; up at it means within a stride.
            if now == .pickleball, let feet = court.fromNet(spot), feet < 10 {
                atKitchen += 1
                caption = "At the kitchen · " + caption
            }
            out.shapes.append(.label(caption, at: CGPoint(x: p.box.midX, y: p.box.maxY), tint: .flow))
            runners[p.id] = r
        }

        if now == .pickleball, !players.isEmpty {
            out.badge = "\(atKitchen) of \(players.count) at the kitchen"
        } else if let fastest {
            out.badge = String(format: "%.1f mph", fastest)
        }
        if sessionFeet > 1 {
            out.total = String(format: "%.0f ft run · top %.1f mph", sessionFeet, sessionTop)
        }
        return out.isEmpty ? nil : out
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
    let id = "sport.form"
    let title = "Stroke form"
    let detail = "Knee bend, how far the shoulders have turned ahead of the hips, contact height and balance."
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
        guard let person = try SportPlayers.shared.players(in: ctx).first else { return nil }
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
/// The limit is height. Only the ground is measured, and a ball in the air maps
/// to a spot further off than it is, so a high one reads fast. The speed is given
/// as a range, wider when the ball is heading at the camera or away from it.
final class BallSpeedLayer: VideoAILayer {
    let id = "sport.ball"
    let title = "Ball speed"
    let detail = "Tracks the ball and reports how fast it is going, as a range. Closest to true with the camera at the side of the court. Starts once the court is found."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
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
        SportCourt.shared.update(ctx)
        guard let request, let sport = SportCourt.shared.sport else { return nil }
        try ctx.handler.perform([request])
        guard let paths = request.results, !paths.isEmpty else { return nil }

        let court = SportCourt.shared
        var out = LayerOutput()
        var best: Double?
        var tol = 0.25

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
            let mph = SportCourt.mph(feetPerSecond: feet / seconds)

            // Outside what each sport's ball does, it's a bird, a bug on the
            // lens, or a path fitted to noise.
            guard sport == .tennis ? (mph > 15 && mph < 170) : (mph > 8 && mph < 90) else { continue }

            out.shapes.append(.polyline(points, tint: .alert))
            out.shapes.append(.label(String(format: "%.0f mph", mph),
                                     at: last, tint: .alert))
            if best == nil || mph > best! { best = mph; tol = court.ballTolerance(from: first, to: last) }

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
            // A band, because the ball's height above the ground isn't known.
            out.badge = String(format: "%.0f–%.0f mph", best * (1 - tol), best * (1 + tol))
        }
        if shots > 0 {
            out.total = String(format: "%d shots · fastest about %.0f mph", shots, fastest)
        }
        return out.isEmpty ? nil : out
    }
}
