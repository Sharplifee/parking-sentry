import CoreGraphics
import Foundation
import Vision

/// Each player boxed and tagged, with a skeleton coloured by body part: head
/// green, arms blue, body pink, legs orange.
final class PlayerSkeletonLayer: VideoAILayer {
    let id = "sport.skeleton"
    let title = "Player and skeleton"
    let detail = "Boxes each player and draws their skeleton, with the head, arms, body and legs in different colours."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false
    let everyOther = true

    private typealias Joint = SportPlayers.Joint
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
        let players = try SportPlayers.shared.players(in: ctx)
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
    let id = "sport.strokes"
    let title = "Name each stroke"
    let detail = "Calls every shot as it's hit and keeps count, in the words of whichever sport is being played. Works out which hand each player uses."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false
    let everyOther = true

    /// One arm followed as if it held the racket or paddle.
    private struct Arm {
        var reader = StrokeReader()
        var path: [(t: Double, x: CGFloat, y: CGFloat)] = []
        /// How much hard swinging this hand has done.
        var work = 0.0
    }

    private struct Watch {
        var right = Arm(), left = Arm()
        var torso: CGFloat?
        /// Which way the player's right side points in the picture. Averaged over
        /// a second or two, because the shoulders swing right round mid-stroke.
        var facing: CGFloat?
        var last: Double
        var stroke: String?
        var strokeAt = -Double.infinity
        /// Most people are right-handed, so left has to show clearly more work.
        var leftHanded: Bool { left.work > 3 && left.work > right.work * 1.5 }
    }

    private var watches: [Int: Watch] = [:]
    private var counts: [String: Int] = [:]
    private var countedSport: CourtSport?
    private var gap = 0.0
    private var lastFrame: Double?

    func cool() {
        watches = [:]
        counts = [:]
        countedSport = nil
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

        let players = try SportPlayers.shared.players(in: ctx)
        let sport = SportCourt.shared.sport
        // A new sport is a new count; losing sight of the court isn't.
        if let sport, sport != countedSport {
            if countedSport != nil { counts = [:] }
            countedSport = sport
        }
        watches = watches.filter { now - $0.value.last < 2 && now >= $0.value.last }

        var out = LayerOutput()
        for p in players {
            var w = watches[p.id] ?? Watch(last: now)
            let dt = CGFloat(max(0, now - w.last))
            w.last = now
            if var stroke = read(p, &w, now: now, dt: dt) {
                if let net = atNet(p) { stroke = stroke.at(net: net) }
                let name = stroke.name(in: countedSport)
                w.stroke = name
                w.strokeAt = now
                counts[name, default: 0] += 1
                out.lines.append((players.count == 1 ? "" : "Player \(p.id): ") + name)
                EventLog.action("sport.stroke", ["stroke": name, "player": p.id,
                                                 "hand": w.leftHanded ? "left" : "right",
                                                 "sport": countedSport?.rawValue ?? "unknown"])
            }
            if let stroke = w.stroke, now - w.strokeAt < 2.5 {
                out.shapes.append(.label(stroke, at: CGPoint(x: p.box.midX, y: max(0.02, p.box.minY - 0.02)),
                                         tint: .hand))
                out.badge = stroke
            }
            watches[p.id] = w
        }

        // Below about eight looks a second a swing falls between frames.
        if gap > 0.12 { out.badge = "Too slow, turn some layers off" }
        if !counts.isEmpty {
            out.total = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .map { "\($0.value) \($0.key.lowercased())" }.joined(separator: " · ")
        }
        return out.isEmpty ? nil : out
    }

    /// Follows both hands and returns a stroke from the one that's hitting.
    /// Positions are in torso lengths, so distance from the camera doesn't matter.
    private func read(_ p: SportPlayers.Player, _ w: inout Watch, now: Double, dt: CGFloat) -> SportStroke? {
        guard let ls = p.square(.leftShoulder), let rs = p.square(.rightShoulder),
              let lh = p.square(.leftHip), let rh = p.square(.rightHip) else { return nil }
        let shoulders = CGPoint(x: (ls.x + rs.x) / 2, y: (ls.y + rs.y) / 2)
        let hips = CGPoint(x: (lh.x + rh.x) / 2, y: (lh.y + rh.y) / 2)
        let length = hypot(shoulders.x - hips.x, shoulders.y - hips.y)
        guard length > 0.01 else { return nil }
        let torso = w.torso.map { $0 + (length - $0) * min(1, dt) } ?? length
        w.torso = torso
        let side = (rs.x - ls.x + rh.x - lh.x) / torso
        let facing = w.facing.map { $0 + (side - $0) * min(1, dt / 1.5) } ?? side
        w.facing = facing

        func follow(_ arm: inout Arm, _ joint: SportPlayers.Joint, _ way: CGFloat) -> SportStroke? {
            guard let wrist = p.square(joint) else { return nil }
            let x = (wrist.x - (shoulders.x + hips.x) / 2) / torso
            let y = (wrist.y - (shoulders.y + hips.y) / 2) / torso
            arm.path.removeAll { now - $0.t > 0.12 || $0.t > now }
            if let from = arm.path.first, now - from.t > 0.05 {
                let speed = Double(hypot(x - from.x, y - from.y)) / (now - from.t)
                // Capped, so one misplaced wrist can't outvote a match of swings.
                arm.work += pow(min(max(0, speed - 2), 14), 2) * min(Double(dt), 0.12)
            }
            arm.path.append((now, x, y))
            return arm.reader.feed(t: now, own: Double(x * way), height: Double((wrist.y - shoulders.y) / torso))
        }
        let way: CGFloat = facing > 0 ? 1 : -1
        let r = follow(&w.right, .rightWrist, way), l = follow(&w.left, .leftWrist, -way)
        return w.leftHanded ? l : r
    }

    /// True for a shot that has to be a volley, false for one from the back of
    /// the court, nil when the swing itself should decide. At a pickleball net
    /// it could be a dink off the bounce, so position alone never says volley.
    private func atNet(_ p: SportPlayers.Player) -> Bool? {
        let court = SportCourt.shared
        guard let sport = court.sport, let c = court.courtPoint(p.feet),
              court.isMeasurable(c), let feet = court.fromNet(c) else { return nil }
        switch sport {
        case .tennis:     return feet < 15 ? true : (feet > 27 ? false : nil)
        case .pickleball: return feet > 18 ? false : nil
        }
    }
}

extension SportStroke {
    /// What players of that sport call it. The plain names suit both.
    func name(in sport: CourtSport?) -> String {
        guard sport == .pickleball else { return rawValue }
        switch self {
        case .forehandGroundstroke: return "Forehand drive"
        case .backhandGroundstroke: return "Backhand drive"
        case .forehandVolley:       return "Forehand dink or volley"
        case .backhandVolley:       return "Backhand dink or volley"
        case .overhead:             return "Overhead"
        }
    }
}

/// Finds the court and says which sport it is.
final class CourtFinderLayer: VideoAILayer {
    let id = "sport.court"
    let title = "Court and sport"
    let detail = "Finds the court by itself, works out whether it's tennis or pickleball, and follows it if the camera moves. Needs most of one half of the court in the picture."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    let availability = LayerAvailability.available
    let warmAtLaunch = false

    func cool() { SportCourt.shared.reset() }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let court = SportCourt.shared
        court.update(ctx)
        var out = LayerOutput()
        guard let sport = court.sport else {
            out.badge = "Looking for the court"
            return out
        }
        for line in sport.lines {
            // In pieces, so a line running out of the picture still draws.
            let points = (0...12).compactMap { i -> CGPoint? in
                let k = Double(i) / 12
                return court.imagePoint(CGPoint(x: line.x0 + (line.x1 - line.x0) * k,
                                                y: line.y0 + (line.y1 - line.y0) * k))
            }.filter { $0.x > -0.5 && $0.x < 1.5 && $0.y > -0.5 && $0.y < 1.5 }
            if points.count > 1 { out.shapes.append(.polyline(points, tint: .neutral)) }
        }
        out.badge = sport.title
        return out
    }
}
