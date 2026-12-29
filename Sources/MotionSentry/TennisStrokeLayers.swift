import CoreGraphics
import Foundation
import Vision

/// Each player boxed and tagged, with a skeleton coloured by body part: head
/// green, arms blue, body pink, legs orange.
final class PlayerSkeletonLayer: VideoAILayer {
    let id = "tennis.skeleton"
    let title = "Player and skeleton"
    let detail = "Boxes each player and draws their skeleton, with the head, arms, body and legs in different colours. Works without marking the court."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false

    private typealias Joint = TennisPlayers.Joint
    private static let parts: [(LayerTint, [(Joint, Joint)])] = [
        (.person, [(.nose, .leftEye), (.nose, .rightEye), (.leftEye, .rightEye),
                   (.leftEye, .leftEar), (.rightEye, .rightEar),
                   (.leftEar, .leftShoulder), (.rightEar, .rightShoulder)]),
        (.vehicle, [(.leftShoulder, .rightShoulder),
                    (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
                    (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist)]),
        (.face, [(.leftShoulder, .leftHip), (.rightShoulder, .rightHip), (.leftHip, .rightHip)]),
        (.heat, [(.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
                 (.rightHip, .rightKnee), (.rightKnee, .rightAnkle)])
    ]

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let players = try TennisPlayers.shared.players(in: ctx)
        guard !players.isEmpty else { return nil }
        var out = LayerOutput()
        for p in players {
            let name = players.count == 1 ? "player" : "player \(p.id)"
            if ctx.drawsSubjectOverlays {
                // The preview already has a box round this person.
                out.shapes.append(.label(name, at: CGPoint(x: p.box.minX, y: p.box.maxY + 0.01), tint: .vehicle))
            } else {
                out.shapes.append(.box(p.box, label: name, tint: .vehicle))
            }
            for (tint, bones) in PlayerSkeletonLayer.parts {
                let lines = bones.compactMap { a, b -> (CGPoint, CGPoint)? in
                    guard let from = p.joints[a], let to = p.joints[b] else { return nil }
                    return (from, to)
                }
                if !lines.isEmpty { out.shapes.append(.bones(lines, tint: tint)) }
            }
        }
        out.badge = "\(players.count) player\(players.count == 1 ? "" : "s")"
        return out
    }
}

/// Names every stroke as it is hit, and keeps count.
final class StrokeNameLayer: VideoAILayer {
    let id = "tennis.strokes"
    let title = "Name each stroke"
    let detail = "Calls every shot as it's hit: forehand or backhand, groundstroke or volley, or an overhead, and keeps count. Pick the racket hand under The player and court. Marking the court helps it tell volleys from groundstrokes."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false

    private struct Watch {
        var reader = StrokeReader()
        var torso: CGFloat?
        /// Which way the player's racket side points in the picture. Averaged over
        /// a second or two, because the shoulders swing right round mid-stroke.
        var facing: CGFloat?
        var last: Double
        var stroke: TennisStroke?
        var strokeAt = -Double.infinity
    }

    private var watches: [Int: Watch] = [:]
    private var counts: [TennisStroke: Int] = [:]
    private var leftHanded = false
    private var gap = 0.0
    private var lastFrame: Double?

    func cool() {
        watches = [:]
        counts = [:]
        gap = 0
        lastFrame = nil
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let now = ctx.timestamp.seconds
        guard now.isFinite else { return nil }
        if let lastFrame, now > lastFrame, now - lastFrame < 1 {
            gap += (now - lastFrame - gap) * 0.1
        }
        lastFrame = now

        let left = Settings.shared.live.racketLeftHand
        if left != leftHanded { leftHanded = left; watches = [:] }

        let players = try TennisPlayers.shared.players(in: ctx)
        watches = watches.filter { now - $0.value.last < 2 && now >= $0.value.last }

        var out = LayerOutput()
        for p in players {
            var w = watches[p.id] ?? Watch(last: now)
            let dt = CGFloat(max(0, now - w.last))
            w.last = now
            if let (own, height) = racketHand(p, &w, dt: dt, left: left),
               var stroke = w.reader.feed(t: now, own: Double(own), height: Double(height)) {
                if let net = atNet(p) { stroke = stroke.at(net: net) }
                w.stroke = stroke
                w.strokeAt = now
                counts[stroke, default: 0] += 1
                let who = players.count == 1 ? "" : "Player \(p.id): "
                out.lines.append(who + stroke.rawValue)
                EventLog.action("tennis.stroke", ["stroke": stroke.rawValue, "player": p.id])
            }
            if let stroke = w.stroke, now - w.strokeAt < 2.5 {
                out.shapes.append(.label(stroke.rawValue,
                                         at: CGPoint(x: p.box.midX, y: max(0.02, p.box.minY - 0.02)),
                                         tint: .hand))
                out.badge = stroke.rawValue
            }
            watches[p.id] = w
        }

        // Below about eight looks a second a swing falls between frames.
        if gap > 0.12 { out.badge = "Too slow, turn some layers off" }
        if !counts.isEmpty {
            out.total = TennisStroke.allCases.compactMap { s in
                counts[s].map { "\($0) \(s.short)" }
            }.joined(separator: " · ")
        }
        return out.isEmpty ? nil : out
    }

    /// Where the racket hand is, in torso lengths: out toward the racket side,
    /// and up from the shoulders.
    private func racketHand(_ p: TennisPlayers.Player, _ w: inout Watch,
                            dt: CGFloat, left: Bool) -> (CGFloat, CGFloat)? {
        guard let ls = p.square(.leftShoulder), let rs = p.square(.rightShoulder),
              let lh = p.square(.leftHip), let rh = p.square(.rightHip),
              let wrist = p.square(left ? .leftWrist : .rightWrist) else { return nil }
        let shoulders = CGPoint(x: (ls.x + rs.x) / 2, y: (ls.y + rs.y) / 2)
        let hips = CGPoint(x: (lh.x + rh.x) / 2, y: (lh.y + rh.y) / 2)
        let length = hypot(shoulders.x - hips.x, shoulders.y - hips.y)
        guard length > 0.01 else { return nil }
        let torso = w.torso.map { $0 + (length - $0) * min(1, dt) } ?? length
        w.torso = torso

        let side = (rs.x - ls.x + rh.x - lh.x) / torso * (left ? -1 : 1)
        let facing = w.facing.map { $0 + (side - $0) * min(1, dt / 1.5) } ?? side
        w.facing = facing

        let own = (wrist.x - (shoulders.x + hips.x) / 2) / torso * (facing > 0 ? 1 : -1)
        return (own, (wrist.y - shoulders.y) / torso)
    }

    /// True near the net, false near the baseline, nil in between or unmarked.
    private func atNet(_ p: TennisPlayers.Player) -> Bool? {
        let court = TennisCourt.shared
        guard court.isCalibrated,
              let feet = court.courtPoint(CGPoint(x: p.box.midX, y: p.box.minY)),
              court.isMeasurable(feet) else { return nil }
        let toNet = abs(Double(feet.y) - 39)
        if toNet < 15 { return true }
        if toNet > 27 { return false }
        return nil
    }
}
