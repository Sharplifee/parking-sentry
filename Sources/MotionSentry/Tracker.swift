import CoreGraphics
import Foundation

/// Stage 3: persistence. One good frame is never enough.
///
/// A track has to be re-seen on several frames in the same neighbourhood before it
/// can trigger anything. This is what kills single-frame Vision misfires from rain
/// streaks, insects near the lens, and headlight glare.
final class Track {
    let id: Int
    var box: CGRect
    var hits: Int = 1
    var misses: Int = 0
    var firstSeen: Date = Date()
    var lastSeen: Date = Date()
    var lastAlert: Date?
    /// (timestamp, range in metres, box centre) so speed is measured, not guessed.
    var samples: [(t: Date, range: Double?, centre: CGPoint)] = []
    var rangeHistory: [Double] = []
    var category: SubjectCategory = .unknown
    var label: String = "movement"
    var bestConfidence: Float = 0
    var heightSamples: [Double] = []
    var widthSamples: [Double] = []
    var maxJoints: Int = 0

    /// How long this track has gone unmatched, and when it was last nudged.
    ///
    /// A track that is not matched on a frame used to keep its box frozen exactly
    /// where the subject was last seen. Walk behind a parked car at normal pace
    /// and you are gone for a second or two; the frozen box stays at the bumper,
    /// and when you step out the far side nothing matches it, so you come back as
    /// a brand new person with a new number and no history. Everything built on
    /// identity — dwell time, loitering, same-person-again, distance covered —
    /// restarted at the moment you were briefly hidden.
    private(set) var coastedFor: TimeInterval = 0
    private var lastCoastAt: Date?

    /// True while the subject is not actually visible. Every consumer already
    /// filters on `misses`, which is what makes carrying a hidden track safe:
    /// counts, alerts and analytics ignore it, only identity survives.
    var isCoasting: Bool { misses > 0 }

    /// Normalised units per second, measured from the recent path.
    var velocityPerSecond: CGPoint? {
        guard samples.count >= 3, let first = samples.first, let last = samples.last
        else { return nil }
        let dt = last.t.timeIntervalSince(first.t)
        guard dt > 0.15 else { return nil }
        let vx = (last.centre.x - first.centre.x) / CGFloat(dt)
        let vy = (last.centre.y - first.centre.y) / CGFloat(dt)
        // Most of the frame per second is a tracker glitch, not a person.
        guard abs(vx) < 1.5, abs(vy) < 1.5 else { return nil }
        return CGPoint(x: vx, y: vy)
    }

    /// Moves the box to where the subject should be by now.
    ///
    /// Only ever called on an unmatched track, and samples are only recorded for
    /// matched ones, so the estimate can never feed on its own extrapolation.
    func coast(to now: Date) {
        let since = lastCoastAt ?? lastSeen
        let dt = now.timeIntervalSince(since)
        lastCoastAt = now
        coastedFor = now.timeIntervalSince(lastSeen)
        // The matching pass runs every 0.10-0.60s depending on the power budget,
        // so the gap between two passes is up to 0.6s on the lowest one. A tighter
        // guard here would have silently disabled coasting on exactly the budgets
        // where the gaps are longest and prediction matters most.
        guard dt > 0, dt < 1.0, coastedFor <= 2.5, let v = velocityPerSecond
        else { return }
        box = box.offsetBy(dx: v.x * CGFloat(dt), dy: v.y * CGFloat(dt))
    }

    func stopCoasting() {
        coastedFor = 0
        lastCoastAt = nil
    }

    /// How much further than usual a detection may sit from this track and still
    /// be called the same thing. Uncertainty about where someone is grows the
    /// longer they have been out of sight, so the search widens with it — but
    /// bounded, or a long occlusion would match anything on screen.
    var matchSlack: CGFloat { 1 + min(CGFloat(coastedFor) * 1.2, 2.0) }

    /// Where this track was first seen, and how far it has ever got from there.
    ///
    /// `samples` only holds the last three seconds, so anything asking "has this
    /// person covered any ground since they arrived" cannot be answered from it —
    /// the loitering test used to compare the first and last of those samples and
    /// so measured three seconds of movement while claiming to measure forty-five.
    /// Someone walking steadily across a car park moves very little in three
    /// seconds and was flagged as loitering for it.
    private(set) var origin: CGPoint?
    private(set) var maxExcursion: Double = 0

    func notePosition(_ p: CGPoint) {
        guard let origin else {
            origin = p
            return
        }
        let d = Double(hypot(p.x - origin.x, p.y - origin.y))
        maxExcursion = max(maxExcursion, d)
    }

    init(id: Int, box: CGRect) {
        self.id = id
        self.box = box
    }

    /// Median of recent height measurements — a single frame's box is noisy,
    /// the median across a second of them is not.
    var measuredHeight: Double? {
        guard heightSamples.count >= 3 else { return nil }
        let t = heightSamples.suffix(9).sorted()
        return t[t.count / 2]
    }

    var measuredWidth: Double? {
        guard widthSamples.count >= 3 else { return nil }
        let t = widthSamples.suffix(9).sorted()
        return t[t.count / 2]
    }

    var smoothedRange: Double? {
        guard !rangeHistory.isEmpty else { return nil }
        let tail = rangeHistory.suffix(5).sorted()
        return tail[tail.count / 2]
    }

    /// Negative = closing on the camera, in metres per second.
    /// Measured across the actual timestamps of the samples, not an assumed frame rate.
    /// The rate is the change between the two halves' *means*, so the time it is
    /// divided by has to be the gap between the two halves' mean timestamps — not
    /// the full first-to-last span, which is about twice as long. Dividing by the
    /// full span reported every approach speed at roughly half its true value, so a
    /// car closing at 20 mph was logged at 10 and anything thresholded on speed
    /// fired late or not at all.
    var closingRate: Double? {
        let ranged = samples.compactMap { s -> (Date, Double)? in s.range.map { (s.t, $0) } }
        guard ranged.count >= 4 else { return nil }
        let half = ranged.count / 2
        let earlyHalf = Array(ranged.prefix(half))
        let lateHalf = Array(ranged.suffix(half))
        guard !earlyHalf.isEmpty, !lateHalf.isEmpty else { return nil }

        let early = earlyHalf.map(\.1).reduce(0, +) / Double(earlyHalf.count)
        let late = lateHalf.map(\.1).reduce(0, +) / Double(lateHalf.count)
        let earlyT = earlyHalf.map(\.0.timeIntervalSince1970).reduce(0, +) / Double(earlyHalf.count)
        let lateT = lateHalf.map(\.0.timeIntervalSince1970).reduce(0, +) / Double(lateHalf.count)

        let dt = lateT - earlyT
        guard dt > 0.2 else { return nil }
        return (late - early) / dt
    }

    /// Sideways speed in m/s, from angular movement across the frame scaled by range.
    /// Without a range there is no way to turn pixels into metres, so it returns nil.
    ///
    /// `displayAspect` is width over height of the frame. Normalized vertical
    /// movement spans the vertical field of view, not the horizontal one, so
    /// scaling dy by the horizontal FOV — as this did — overstated vertical motion
    /// by the aspect ratio, about 1.8x in landscape.
    func lateralRate(horizontalFOVRadians: Double, displayAspect: Double = 16.0 / 9.0) -> Double? {
        guard let r = smoothedRange, samples.count >= 4,
              let first = samples.first, let last = samples.last else { return nil }
        let dt = last.t.timeIntervalSince(first.t)
        guard dt > 0.4 else { return nil }
        let verticalFOV = horizontalFOVRadians / max(0.1, displayAspect)
        let dx = Double(last.centre.x - first.centre.x) * horizontalFOVRadians
        let dy = Double(last.centre.y - first.centre.y) * verticalFOV
        // Small-angle: within a phone's field of view the tangent and the angle
        // agree to a few percent, which is well inside the error on `range`.
        let angular = sqrt(dx * dx + dy * dy)
        return (angular * r) / dt
    }

    /// Total speed in m/s combining closing and lateral components.
    func speed(horizontalFOVRadians: Double, displayAspect: Double = 16.0 / 9.0) -> Double? {
        let c = closingRate
        let l = lateralRate(horizontalFOVRadians: horizontalFOVRadians,
                            displayAspect: displayAspect)
        guard c != nil || l != nil else { return nil }
        let cv = c ?? 0, lv = l ?? 0
        return sqrt(cv * cv + lv * lv)
    }
}

final class Tracker {
    private var tracks: [Track] = []
    private var nextID = 1
    private let matchIoU: CGFloat = 0.18
    /// Consecutive unmatched passes before a track is dropped. This is the
    /// original rule and still the only one that applies to a flimsy track.
    private let maxMisses = 12
    /// An established track must ALSO have been hidden this long. The matching
    /// pass runs every 0.10-0.60s depending on the power budget, so 12 passes is
    /// anywhere from 1.2s to 7.2s of wall-clock time — a pure frame count meant a
    /// person walking behind a car survived the occlusion on a low budget and lost
    /// their identity on a high one. Two and a half seconds covers walking behind
    /// a car, a pillar or a hedge at any cadence.
    private let occlusionWindow: TimeInterval = 2.5
    /// Passes before a track counts as established. Reachable in well under a
    /// second on the normal budget; a rain streak or a glare flicker never gets
    /// there, which is what keeps the window above from making ghosts.
    private let confirmedHits = 5

    var active: [Track] { tracks }

    /// Associates this frame's detections with existing tracks.
    ///
    /// Three things changed here, and together they are most of why counts used to
    /// drift upward. Every unnecessary new track id is a new "arrival" to the trend
    /// layer, a new person to re-identification and a new face to enrol, so one
    /// person who loses their id four times becomes four people everywhere
    /// downstream — which is exactly how a room with one person in it reports three.
    ///
    ///   GLOBAL MATCHING   Every (track, detection) pair is scored and the best
    ///                     pairs are taken first. The old version walked tracks in
    ///                     creation order and let each take its own favourite, so
    ///                     two people passing each other reliably swapped ids —
    ///                     whoever was created first got first pick of a box that
    ///                     belonged to the other.
    ///   CENTRE FALLBACK   Vision does not run on every frame, so a detection can
    ///                     jump far enough between runs that two boxes of the same
    ///                     person no longer overlap at all. A box that does not
    ///                     overlap but whose centre barely moved, relative to its
    ///                     own size, is the same thing — and without this rule it
    ///                     became a new one.
    ///   CATEGORY GATING   A person track can no longer absorb a car detection just
    ///                     because the boxes happened to overlap, which used to
    ///                     relabel the track and hand a person's history to a
    ///                     vehicle.
    func update(with subjects: [DetectedSubject]) -> [Track] {
        var touched = Set<Int>()
        var claimed = Set<Int>()        // indices into `subjects`
        let now = Date()

        // Move hidden tracks to where they should be before trying to match, so a
        // subject who reappears somewhere else is matched against a prediction
        // rather than against the spot they vanished from.
        for track in tracks where track.misses > 0 { track.coast(to: now) }

        // Score every plausible pairing once.
        var pairs: [(track: Track, index: Int, score: CGFloat)] = []
        for track in tracks {
            for (i, s) in subjects.enumerated() {
                guard Tracker.compatible(track.category, s.category) else { continue }
                guard let score = Tracker.affinity(track.box, s.boundingBox,
                                                   floor: matchIoU,
                                                   slack: track.matchSlack) else { continue }
                pairs.append((track, i, score))
            }
        }
        pairs.sort { $0.score > $1.score }

        for pair in pairs {
            guard !touched.contains(pair.track.id), !claimed.contains(pair.index) else { continue }
            let s = subjects[pair.index]
            let track = pair.track
            track.box = s.boundingBox
            track.hits += 1
            track.misses = 0
            track.lastSeen = now
            track.stopCoasting()
            // A named class always beats a bare "something moved".
            if s.category != .unknown || track.category == .unknown {
                track.category = s.category
                track.label = s.label
            }
            track.bestConfidence = max(track.bestConfidence, s.confidence)
            track.maxJoints = max(track.maxJoints, s.jointCount)
            touched.insert(track.id)
            claimed.insert(pair.index)
        }

        for (i, s) in subjects.enumerated() where !claimed.contains(i) {
            let t = Track(id: nextID, box: s.boundingBox)
            t.category = s.category
            t.label = s.label
            t.bestConfidence = s.confidence
            t.maxJoints = s.jointCount
            nextID += 1
            tracks.append(t)
        }

        for track in tracks where !touched.contains(track.id) {
            track.misses += 1
        }

        tracks.removeAll { track in
            guard track.misses > maxMisses else { return false }
            // A coasted box pushed outside the picture is gone whatever the clock
            // says — otherwise someone who walks out of frame is carried along the
            // outside of it and matches whoever enters next.
            let frame = CGRect(x: -0.15, y: -0.15, width: 1.3, height: 1.3)
            if track.misses > 0, !track.box.intersects(frame) { return true }
            // Only an established track gets the extra wall-clock grace; a flimsy
            // one is dropped on the pass count alone, exactly as before.
            guard track.hits >= confirmedHits else { return true }
            return now.timeIntervalSince(track.lastSeen) > occlusionWindow
        }

        return tracks
    }

    /// Two named classes have to agree. Anything still unknown may become anything,
    /// because that is what an unnamed moving blob resolving into a car looks like.
    private static func compatible(_ a: SubjectCategory, _ b: SubjectCategory) -> Bool {
        a == .unknown || b == .unknown || a == b
    }

    /// How strongly a detection looks like the continuation of a track.
    ///
    /// Overlap when there is any, and otherwise proximity measured against the size
    /// of the boxes, which is the scale-free way to ask "did this barely move".
    /// Proximity scores strictly below any real overlap so it only ever decides a
    /// pairing that overlap could not.
    private static func affinity(_ a: CGRect, _ b: CGRect, floor: CGFloat,
                                 slack: CGFloat = 1) -> CGFloat? {
        let overlap = iou(a, b)
        if overlap > floor { return 1 + overlap }

        let span = max(a.width, a.height, b.width, b.height)
        guard span > 0.0001 else { return nil }
        let dx = a.midX - b.midX, dy = a.midY - b.midY
        let distance = sqrt(dx * dx + dy * dy) / span
        guard distance < 0.75 * slack else { return nil }
        // Sizes must also be in the same ballpark, or a distant car matches a
        // nearby one that happens to sit in the same part of the frame. Widened a
        // little for a track that has been hidden, because someone who walks
        // behind a car and out again has usually changed apparent size on the way.
        let areaA = max(a.width * a.height, 1e-6)
        let areaB = max(b.width * b.height, 1e-6)
        let ratio = max(areaA, areaB) / min(areaA, areaB)
        guard ratio < 3.0 * min(slack, 1.6) else { return nil }
        // Normalised by slack so a wide, uncertain match still scores below a
        // tight one and never outranks real overlap.
        return 1 - distance / slack
    }

    func recordSize(height: Double?, width: Double?, for track: Track) {
        if let h = height {
            track.heightSamples.append(h)
            if track.heightSamples.count > 20 { track.heightSamples.removeFirst() }
        }
        if let w = width {
            track.widthSamples.append(w)
            if track.widthSamples.count > 20 { track.widthSamples.removeFirst() }
        }
    }

    func recordSample(range: Double?, for track: Track) {
        if let r = range {
            track.rangeHistory.append(r)
            if track.rangeHistory.count > 30 { track.rangeHistory.removeFirst() }
        }
        let centre = CGPoint(x: track.box.midX, y: track.box.midY)
        track.notePosition(centre)
        track.samples.append((Date(), range, centre))
        // Keep roughly the last three seconds; older points make speed sluggish.
        let cutoff = Date().addingTimeInterval(-3.0)
        track.samples.removeAll { $0.t < cutoff }
        if track.samples.count > 40 { track.samples.removeFirst(track.samples.count - 40) }
    }

    func reset() {
        tracks.removeAll()
    }
}
