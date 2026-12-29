import Foundation

/// The strokes the reader can name.
enum TennisStroke: String, CaseIterable {
    case forehandGroundstroke = "Forehand groundstroke"
    case backhandGroundstroke = "Backhand groundstroke"
    case forehandVolley = "Forehand volley"
    case backhandVolley = "Backhand volley"
    case overhead = "Overhead"

    var short: String {
        switch self {
        case .forehandGroundstroke: return "FH ground"
        case .backhandGroundstroke: return "BH ground"
        case .forehandVolley:       return "FH volley"
        case .backhandVolley:       return "BH volley"
        case .overhead:             return "overhead"
        }
    }

    /// The same side of the body, as a groundstroke or a volley.
    func at(net: Bool) -> TennisStroke {
        switch self {
        case .forehandGroundstroke, .forehandVolley: return net ? .forehandVolley : .forehandGroundstroke
        case .backhandGroundstroke, .backhandVolley: return net ? .backhandVolley : .backhandGroundstroke
        case .overhead: return .overhead
        }
    }
}

/// Names a stroke from where the racket hand goes.
///
/// Two numbers in, both measured in the player's own torso lengths so distance
/// from the camera doesn't matter: how far the racket hand is out toward the
/// player's racket side (negative once it crosses the body), and how high it is
/// above the shoulders.
///
///   Backhand   the hand goes across the body, then out the other way.
///   Forehand   the hand reaches out on its own side, then comes back in.
///   Groundstroke or volley   a groundstroke swings through, a volley stops short.
///
/// The thresholds were set on fourteen real swings, so expect them to need tuning
/// on other players. Plain Foundation on purpose: scripts/stroke-test runs this
/// exact file against those swings.
struct StrokeReader {
    private struct Sample { let t, own, height: Double }
    private struct Pending {
        let forehand: Bool
        let t: Double
        var speed, height, lowest: Double
    }

    private var log: [Sample] = []
    private var lastT: Double?
    private var acrossAt: Double?
    private var reachAt: Double?
    private var reachSpeed = 0.0
    private var highAt: Double?
    private var pending: Pending?
    private var quietUntil = -Double.infinity
    private var quietLimit = -Double.infinity

    mutating func feed(t: Double, own: Double, height: Double) -> TennisStroke? {
        if let lastT, t - lastT > 0.4 || t < lastT { self = StrokeReader() }
        lastT = t
        log.removeAll { t - $0.t > 1 }
        log.append(Sample(t: t, own: own, height: height))
        // Speed across a tenth of a second, so one jittery frame isn't a swing.
        var speed = 0.0
        if let ref = log.first(where: { t - $0.t <= 0.12 }), t > ref.t {
            speed = abs(own - ref.own) / (t - ref.t)
        }

        if var p = pending {
            p.speed = max(p.speed, speed)
            p.height = max(p.height, height)
            p.lowest = min(p.lowest, own)
            pending = p
            guard t - p.t >= 0.3 else { return nil }
            settle(from: t, for: 0.35)
            if p.forehand {
                return p.lowest < -0.2 ? .forehandGroundstroke : .forehandVolley
            }
            let through = p.speed > 8 || (p.speed > 6.5 && p.height > -0.1)
            return through ? .backhandGroundstroke : .backhandVolley
        }

        guard t >= quietUntil else {
            // Still following through: wait for the hand to come home, but never
            // for so long that a hand held out goes deaf to the next ball.
            if own > 0.72 || own < -0.25 { quietUntil = min(max(quietUntil, t + 0.1), quietLimit) }
            return nil
        }

        if height > 0.9 {
            highAt = t
            acrossAt = nil
            reachAt = nil
            return nil
        }
        if let high = highAt {
            if t - high > 0.5 {
                highAt = nil
            } else if height < 0.2 {
                settle(from: t, for: 0.6)
                return .overhead
            } else {
                return nil
            }
        }

        if own < -0.25 {
            acrossAt = t
            reachAt = nil
            return nil
        }
        if let across = acrossAt {
            if t - across > 0.5 {
                acrossAt = nil
            } else {
                if own > 0.5 {
                    pending = Pending(forehand: false, t: t, speed: speed, height: height, lowest: own)
                }
                return nil
            }
        }
        if own > 0.72 {
            if reachAt == nil { reachSpeed = 0 }
            reachAt = t
        }
        if let reach = reachAt {
            reachSpeed = max(reachSpeed, speed)
            if own < 0.45 {
                if t - reach < 0.4, reachSpeed > 2.5 {
                    pending = Pending(forehand: true, t: t, speed: speed, height: height, lowest: own)
                }
                reachAt = nil
            }
        }
        return nil
    }

    private mutating func settle(from t: Double, for wait: Double) {
        pending = nil
        acrossAt = nil
        reachAt = nil
        highAt = nil
        quietUntil = t + wait
        quietLimit = t + 1.3
    }
}
