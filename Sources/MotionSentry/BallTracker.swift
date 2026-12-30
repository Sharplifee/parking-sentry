import AVFoundation
import CoreGraphics
import CoreML
import Foundation
import VideoToolbox
import Vision

// MARK: - Finding and reading the ball

/// Follows the ball. Three pictures at a time go to the ball model, the bright
/// spots it finds go to `RallyReader` with the court, the players and the sound,
/// and out come rallies, speeds, landings and where the ball is heading.
///
/// Pictures are shrunk on the capture queue, which costs about a millisecond.
/// Everything else runs on two queues of its own, so the preview never waits.
final class BallTracker {
    static let shared = BallTracker()
    static let width = BallHeat.width, height = BallHeat.height

    /// What to draw right now, in picture shares with a bottom-left origin.
    struct Live {
        var trail: [CGPoint] = []
        var ahead: [CGPoint] = []
        var spot: CGPoint?
        var call: BallRules.Call?
        var margin = 0.0
        var mph: Double?
        var seenAt = 0.0
        var speedAt = 0.0
        /// The rally that just finished, handed over once.
        var finished: [BallShot]?
        var balls = 0
        var fastest = 0.0
        var problem: String?
    }

    private struct Frame { let small: CVPixelBuffer; let t: Double }
    /// Which part of the picture the model was shown, as shares.
    private struct Window { let x, y, w, h: Double }

    private let lock = NSLock()
    private var live = Live()
    private var waiting = 0
    private var hostClock = false

    // Capture queue only.
    private var group: [Frame] = []
    private var scaler: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var lastPeople = 0.0
    private let bodies: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        return r
    }()

    // Looking queue only.
    private let looking = DispatchQueue(label: "sport.ball.look", qos: .userInitiated)
    private var model: MLModel?

    // Reading queue only.
    private let reading = DispatchQueue(label: "sport.ball.read", qos: .userInitiated)
    private var reader: RallyReader?
    private var aspect = 0.0
    private var lastSeen = 0.0
    private var converter: AVAudioConverter?
    private static let sound16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PopFinder.rate, channels: 1, interleaved: false)!

    static var modelURL: URL? { Bundle.main.url(forResource: "BallFinder", withExtension: "mlmodelc") }

    // MARK: On and off

    func start() {
        looking.async {
            guard self.model == nil, let url = BallTracker.modelURL else { return }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            do { self.model = try MLModel(contentsOf: url, configuration: config) }
            catch {
                EventLog.error(error, name: "sport.ball.model")
                self.change { $0.problem = "The ball model didn't load" }
            }
        }
    }

    func stop() {
        looking.async { self.model = nil }
        reading.async {
            self.reader?.think(last: true)
            self.reader = nil
            self.converter = nil
            self.change { $0 = Live() }
        }
    }

    var now: Live { lock.lock(); defer { lock.unlock() }; return live }
    func takeFinished() -> [BallShot]? {
        lock.lock(); defer { lock.unlock() }
        let f = live.finished
        live.finished = nil
        return f
    }
    private func change(_ f: (inout Live) -> Void) { lock.lock(); f(&live); lock.unlock() }

    // MARK: Pictures (capture queue)

    func feed(_ ctx: FrameContext) {
        let t = ctx.timestamp.seconds
        guard t.isFinite, let (fit, aspect) = SportCourt.shared.wide,
              let camera = CourtCamera(fit, width: BallLinker.W, height: BallLinker.W / aspect) else { return }
        // Sound and picture share a clock on this phone's own camera, not on others.
        let near = abs(CMClockGetTime(CMClockGetHostTimeClock()).seconds - t) < 2
        lock.lock(); hostClock = near; lock.unlock()

        people(ctx, camera, fit.sport, t)

        if let last = group.last?.t {
            if t - last < 0.022 { return }             // a feed faster than the model needs
            if t - last > 0.11 || t < last { group = [] }   // too far apart to be one movement
        }
        guard let small = shrink(ctx.pixelBuffer) else { return }
        group.append(Frame(small: small, t: t))
        guard group.count == 3 else { return }
        let three = group
        group = []
        lock.lock()
        let busy = waiting >= 2
        if !busy { waiting += 1 }
        lock.unlock()
        guard !busy else { return }
        let A = Double(ctx.width) / Double(max(1, ctx.height)), B = Double(BallTracker.width) / Double(BallTracker.height)
        let window = A >= B ? Window(x: (1 - B / A) / 2, y: 0, w: B / A, h: 1) : Window(x: 0, y: (1 - A / B) / 2, w: 1, h: A / B)
        looking.async {
            let spots = self.look(three)
            self.lock.lock(); self.waiting -= 1; self.lock.unlock()
            guard let spots else { return }
            self.reading.async {
                self.read(three.map(\.t), spots.map { $0.map { BallSpot(x: window.x + $0.x * window.w, y: window.y + $0.y * window.h, mass: $0.mass, peak: $0.peak) } },
                          camera, fit.sport, aspect)
            }
        }
    }

    /// The picture at the model's size. A tall picture gives its middle band, so
    /// the ball isn't squashed out of sight.
    private func shrink(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        if scaler == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
            if let scaler { VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim) }
        }
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: BallTracker.width,
                kCVPixelBufferHeightKey: BallTracker.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ] as CFDictionary, &pool)
        }
        guard let scaler, let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, VTPixelTransferSessionTransferImage(scaler, from: source, to: out) == noErr else { return nil }
        return out
    }

    /// Everyone on the court. Joints come from the shared player tracker; people
    /// it misses at the far end are looked for again, magnified.
    private func people(_ ctx: FrameContext, _ camera: CourtCamera, _ sport: CourtSport, _ t: Double) {
        let H = BallLinker.W / (Double(ctx.width) / Double(max(1, ctx.height)))
        let known = SportPlayers.shared.already(ctx)
        guard known != nil || t - lastPeople > 0.15 || t < lastPeople else { return }
        guard let players = known ?? (try? SportPlayers.shared.players(in: ctx)) else { return }
        func ground(_ x: Double, _ yUp: Double) -> Spot2? {
            let d = camera.ray(x * BallLinker.W, (1 - yUp) * H)
            guard d.z < -1e-4 else { return nil }
            let g = camera.centre + d * (-camera.centre.z / d.z)
            let r = BallRules.of(sport)
            return abs(g.x) < r.halfW + 9 && abs(g.y) < r.halfL + 16 ? Spot2(g.x, g.y) : nil
        }
        var out: [RallyReader.Person] = players.compactMap { p in
            guard let g = ground(Double(p.feet.x), Double(p.feet.y)) else { return nil }
            let hands = [p.joints[.leftWrist], p.joints[.rightWrist]].compactMap { $0 }.map { Spot2(Double($0.x), 1 - Double($0.y)) }
            return .init(x: g.x, y: g.y, hands: hands, tall: Double(p.box.height))
        }
        if t - lastPeople > 0.15 || t < lastPeople {
            lastPeople = t
            let r = BallRules.of(sport)
            var xs: [Double] = [], ys: [Double] = []
            for x in [-r.halfW - 5, r.halfW + 5] { for y in [1.0, r.halfL + 10] { for z in [0.0, 8.5] {
                if let p = camera.pixel(Vec(x, y, z)) { xs.append(p.x / BallLinker.W); ys.append(1 - p.y / H) }
            } } }
            if xs.count == 8 {
                let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                if !box.isNull, box.width > 0.05, box.height > 0.05 {
                    bodies.regionOfInterest = box
                    try? ctx.handler.perform([bodies])
                    for b in bodies.results ?? [] {
                        // Vision gives these as shares of the part it was shown.
                        let q = b.boundingBox
                        let foot = CGPoint(x: box.minX + q.midX * box.width, y: box.minY + q.minY * box.height)
                        guard let g = ground(Double(foot.x), Double(foot.y)), g.y > 0,
                              !out.contains(where: { hypot($0.x - g.x, $0.y - g.y) < 4 }) else { continue }
                        out.append(.init(x: g.x, y: g.y, hands: [], tall: Double(q.height * box.height)))
                    }
                }
            }
        }
        guard !out.isEmpty else { return }
        reading.async { self.reader?.place(t: t, people: out) }
    }

    // MARK: Sound (audio thread)

    func hear(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock(); let usable = hostClock; lock.unlock()
        guard usable, time.isHostTimeValid, buffer.frameLength > 0,
              let copy = BallTracker.mono(buffer) else { return }
        let t = AVAudioTime.seconds(forHostTime: time.hostTime)
        reading.async {
            guard let reader = self.reader else { return }
            if self.converter?.inputFormat != copy.format { self.converter = AVAudioConverter(from: copy.format, to: BallTracker.sound16k) }
            guard let converter = self.converter,
                  let out = AVAudioPCMBuffer(pcmFormat: BallTracker.sound16k,
                                             frameCapacity: AVAudioFrameCount(Double(copy.frameLength) * PopFinder.rate / copy.format.sampleRate) + 64) else { return }
            var given = false
            _ = converter.convert(to: out, error: nil) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return copy
            }
            guard out.frameLength > 0, let x = out.floatChannelData?[0] else { return }
            reader.ears.push(Array(UnsafeBufferPointer(start: x, count: Int(out.frameLength))), at: t)
        }
    }

    /// The tap reuses its buffer, so the first channel is copied out before leaving.
    private static func mono(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let from = b.floatChannelData?[0],
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: b.format.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: b.frameLength), let to = out.floatChannelData?[0] else { return nil }
        out.frameLength = b.frameLength
        let step = b.format.isInterleaved ? Int(b.format.channelCount) : 1
        for i in 0..<Int(b.frameLength) { to[i] = from[i * step] }
        return out
    }

    // MARK: Looking (its own queue)

    private func look(_ F: [Frame]) -> [[BallSpot]]? {
        guard let model else { return nil }
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "first": MLFeatureValue(pixelBuffer: F[0].small),
                "second": MLFeatureValue(pixelBuffer: F[1].small),
                "third": MLFeatureValue(pixelBuffer: F[2].small)
            ])
            guard let heat = try model.prediction(from: input).featureValue(for: "heat")?.multiArrayValue else { return nil }
            return BallHeat.spots(heat)
        } catch {
            EventLog.error(error, name: "sport.ball.look")
            self.model = nil
            change { $0.problem = "The ball model stopped" }
            return nil
        }
    }

    // MARK: Reading (its own queue)

    private func read(_ T: [Double], _ spots: [[BallSpot]], _ camera: CourtCamera, _ sport: CourtSport, _ aspect: Double) {
        if reader == nil || reader!.rules.sport != sport || abs(self.aspect - aspect) > 0.01 || T[0] - lastSeen > 6 || T[0] < lastSeen - 1 {
            // A court found again after a gap may be seen from the other end.
            if reader != nil { reader!.think(last: true) }
            let r = RallyReader(sport: sport, aspect: aspect)
            r.onRally = { [weak self] in self?.finish($0, sport) }
            reader = r
            self.aspect = aspect
            BallBook.shared.newCourt()
        }
        guard let reader else { return }
        lastSeen = T[2]
        for (t, s) in zip(T, spots) { reader.see(t: t, spots: s, camera: camera) }
        reader.think()

        let H = BallLinker.W / aspect
        func place(_ p: (x: Double, y: Double)?) -> CGPoint? { p.map { CGPoint(x: $0.x / BallLinker.W, y: 1 - $0.y / H) } }
        // Dropped once the ball hasn't been seen for a moment, so nothing stale is drawn.
        let trail = reader.trail(0.7), fresh = trail.last.map { T[2] - $0.t < 0.25 } ?? false
        let h = reader.heading()
        change { v in
            v.seenAt = T[2]
            v.trail = fresh ? trail.map { CGPoint(x: $0.x, y: 1 - $0.y) } : []
            v.ahead = h.map { $0.path.compactMap { place(camera.pixel($0)) } } ?? []
            v.spot = h.flatMap { place(camera.pixel(Vec($0.at.x, $0.at.y, 0))) }
            v.call = h?.call
            v.margin = h?.margin ?? 0
            if let h { v.mph = h.mph; v.speedAt = T[2] }
        }
    }

    private func finish(_ shots: [BallShot], _ sport: CourtSport) {
        BallBook.shared.add(shots, sport)
        let speeds = shots.compactMap(\.mph)
        change { v in
            v.finished = shots
            v.balls += shots.count
            v.fastest = max(v.fastest, speeds.max() ?? 0)
        }
        EventLog.action("sport.rally", [
            "sport": sport.rawValue,
            "shots": shots.count,
            "landings": shots.filter { $0.land != nil }.count,
            "out": shots.filter { $0.call == .out }.count,
            "fastestMph": Int((speeds.max() ?? 0).rounded())
        ])
    }
}

// MARK: - The two layers

/// The ball itself: its path, its speed and where it's going to come down.
final class BallLayer: VideoAILayer, AudioAILayer {
    let id = "sport.ball"
    let title = "Ball"
    let detail = "Follows the ball: speed off the racket, its path, where it's heading and whether that's in or out, with how sure it is. Listens for the hit. Starts once the court is found and both ends are in view."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    var availability: LayerAvailability { BallTracker.modelURL == nil ? .modelMissing("The ball model isn't in this build.") : .available }
    let warmAtLaunch = false

    func warm() { BallTracker.shared.start() }
    func cool() { BallTracker.shared.stop() }

    func process(buffer: AVAudioPCMBuffer, at time: AVAudioTime) -> LayerOutput? {
        BallTracker.shared.hear(buffer, at: time)
        return nil
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        SportCourt.shared.update(ctx)
        BallTracker.shared.feed(ctx)
        let now = BallTracker.shared.now, t = ctx.timestamp.seconds
        var out = LayerOutput()
        if t - now.seenAt < 0.4 {
            if now.trail.count > 1 { out.shapes.append(.polyline(now.trail, tint: .text)) }
            if now.ahead.count > 1, let spot = now.spot, let call = now.call {
                let tint: LayerTint = call == .out ? .alert : (call == .in ? .person : .warn)
                out.shapes.append(.polyline(now.ahead, tint: tint))
                let word = call == .out ? "Out" : (call == .in ? "In" : "Close")
                out.shapes.append(.label(String(format: "%@ ±%.1f ft", word, now.margin), at: spot, tint: tint))
            }
        }
        if let mph = now.mph, t - now.speedAt < 3 { out.badge = String(format: "%.0f mph", mph) }
        if now.balls > 0 {
            out.total = "\(now.balls) balls" + (now.fastest > 0 ? String(format: ", fastest %.0f mph", now.fastest) : "")
        }
        if let problem = now.problem { out.badge = problem }
        if let shots = BallTracker.shared.takeFinished() {
            var line = "Rally: \(shots.count) \(shots.count == 1 ? "shot" : "shots")"
            if let top = shots.filter({ $0.mph != nil }).max(by: { $0.mph! < $1.mph! }) {
                line += String(format: ", fastest %.0f ±%.0f mph (%@)", top.mph!, top.mphMargin ?? 0, top.kind.title.lowercased())
            }
            if let last = shots.last, let land = last.land, let call = last.call {
                line += ". Last ball " + (call == .close ? "too close to call" : call.rawValue) + ", " + BallMap(SportCourt.shared.sport ?? .pickleball).place(land)
            }
            out.lines = [line]
        }
        return out.isEmpty ? nil : out
    }
}

/// Where balls have been landing, warmed onto the real court in the picture.
final class BallHeatLayer: VideoAILayer {
    let id = "sport.map"
    let title = "Ball map"
    let detail = "Paints where balls land onto the court as a heat map, with a ring for how spread out each end's shots are. Tap the map button for speeds, paths, replies and what usually comes next."
    let group = LayerGroup.sports
    let modality = LayerModality.video
    var availability: LayerAvailability { BallTracker.modelURL == nil ? .modelMissing("The ball model isn't in this build.") : .available }
    let preferredInterval = 6
    let warmAtLaunch = false

    private var made = -1
    private var sport: CourtSport?
    private var squares: [(corners: [Spot2], value: Double)] = []
    private var landings: [(at: Spot2, out: Bool)] = []
    private var rings: [(edge: [Spot2], at: Spot2, feet: Double)] = []

    func cool() { made = -1; squares = []; landings = []; rings = [] }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        SportCourt.shared.update(ctx)
        guard let sport = SportCourt.shared.sport else { return nil }
        let (version, rallies) = BallBook.shared.session
        if version != made || sport != self.sport { build(rallies, sport); made = version; self.sport = sport }
        guard !landings.isEmpty else { return nil }
        let court = SportCourt.shared
        func place(_ p: Spot2) -> CGPoint? { court.imagePoint(CGPoint(x: p.x + sport.width / 2, y: p.y + sport.depth / 2)) }
        var out = LayerOutput()
        out.shapes.append(.heat(squares.compactMap { s in
            let c = s.corners.compactMap(place)
            return c.count == 4 ? HeatSquare(corners: c, value: s.value) : nil
        }))
        for r in rings {
            let edge = r.edge.compactMap(place)
            guard edge.count == r.edge.count, let at = place(r.at) else { continue }
            out.shapes.append(.polyline(edge, tint: .neutral))
            out.shapes.append(.label(String(format: "Spread %.1f ft", r.feet), at: at, tint: .neutral))
        }
        out.shapes.append(.points(landings.filter { !$0.out }.compactMap { place($0.at) }, tint: .neutral))
        out.shapes.append(.points(landings.filter(\.out).compactMap { place($0.at) }, tint: .alert))
        out.total = "\(landings.count) landings"
        return out
    }

    private func build(_ rallies: [[BallShot]], _ sport: CourtSport) {
        let map = BallMap(sport), B = BallMap.balls(rallies)
        /// Back to the camera's own directions.
        func turn(_ p: Spot2, _ near: Bool) -> Spot2 { near ? p : Spot2(-p.x, -p.y) }
        let P = BallMap.points(B, .land)
        landings = P.map { (turn($0.p, $0.ball.near), $0.ball.call == .out) }
        let F = map.field(P.map { BallMap.Point(p: turn($0.p, $0.ball.near), margin: $0.margin, mph: $0.mph, ball: $0.ball) }, step: sport == .tennis ? 3 : 2)
        squares = []
        for j in 0..<F.rows { for i in 0..<F.cols {
            let v = F.heat[j * F.cols + i] / max(F.top, 1e-9)
            guard v > 0.1 else { continue }
            let c = F.centre(i, j), h = F.step / 2
            squares.append(([Spot2(c.x - h, c.y - h), Spot2(c.x + h, c.y - h), Spot2(c.x + h, c.y + h), Spot2(c.x - h, c.y + h)], v))
        } }
        rings = []
        for near in [true, false] {
            guard let s = BallMap.spread(P.filter { $0.ball.near == near }) else { continue }
            for r in s.rings {
                let edge = (0...28).map { k -> Spot2 in
                    let a = Double(k) / 28 * 2 * .pi, u = r.rx * cos(a), v = r.ry * sin(a)
                    return turn(Spot2(r.at.x + u * cos(r.turn) - v * sin(r.turn), r.at.y + u * sin(r.turn) + v * cos(r.turn)), near)
                }
                rings.append((edge, turn(r.at, near), s.feet))
            }
        }
    }
}
