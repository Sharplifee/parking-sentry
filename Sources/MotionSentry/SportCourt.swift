import Accelerate
import Combine
import CoreGraphics
import CoreVideo
import Foundation

/// The court in front of the camera, found and followed without being told
/// anything: which sport it is, where every line lies, and how many feet a pixel
/// is worth at any spot on the ground.
///
/// `CourtFitter` does the looking, off the capture queue. This keeps the answer
/// current: it waits for two looks to agree before believing one, follows the
/// court if the camera shifts, starts again if it's lost, and keeps checking
/// whether the sport has changed.
///
/// Only the ground is measured. A ball in the air maps to a point further away
/// than it really is, so ball speeds are given as a range.
final class SportCourt: ObservableObject {
    static let shared = SportCourt()

    /// What's being played, for the screen. Nil until a court is found.
    @Published private(set) var playing: CourtSport?

    private let lock = NSLock()
    private var fit: CourtFit?
    private var size = CGSize(width: 1, height: 1)

    // Scan queue only.
    private let queue = DispatchQueue(label: "sport.court", qos: .utility)
    private var fitter: CourtFitter?
    private var candidate: CourtFit?
    private var misses = 0
    private var otherSport = 0

    // Capture queue only.
    private var frame = -1
    private var nextLook = 0.0
    private var nextSearch = 0.0
    /// Players' distances from the net, to tell which game is on when both
    /// sports share the same ground.
    private var fromNet: [Double] = []

    // Under the lock.
    private var busy = false
    private var soon = false

    private static let longSide = 960

    // MARK: Reading it (any thread)

    var current: CourtFit? {
        lock.lock(); defer { lock.unlock() }
        return fit
    }
    var sport: CourtSport? { current?.sport }
    var isFound: Bool { current != nil }

    /// Where a picture point is on the ground, in court feet. Picture points are
    /// normalized with a bottom-left origin.
    func courtPoint(_ p: CGPoint) -> CGPoint? {
        lock.lock(); let fit = fit, size = size; lock.unlock()
        guard let fit else { return nil }
        return SportCourt.ground(fit, p, size)
    }

    private static func ground(_ fit: CourtFit, _ p: CGPoint, _ size: CGSize) -> CGPoint? {
        guard let inv = CourtFitter.invert(fit.h) else { return nil }
        let u = Double(p.x * size.width), v = Double((1 - p.y) * size.height)
        let w = inv[6] * u + inv[7] * v + inv[8]
        guard abs(w) > 1e-12 else { return nil }
        let x = (inv[0] * u + inv[1] * v + inv[2]) / w, y = (inv[3] * u + inv[4] * v + inv[5]) / w
        // Above the horizon the sums still give a number, for a spot behind the camera.
        guard x.isFinite, y.isFinite, fit.project(x, y) != nil else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Where a spot on the court is in the picture.
    func imagePoint(_ c: CGPoint) -> CGPoint? {
        lock.lock(); let fit = fit, size = size; lock.unlock()
        guard let p = fit?.project(Double(c.x), Double(c.y)) else { return nil }
        return CGPoint(x: p.x / size.width, y: 1 - p.y / size.height)
    }

    func feet(from a: CGPoint, to b: CGPoint) -> Double? {
        guard let p = courtPoint(a), let q = courtPoint(b) else { return nil }
        return Double(hypot(p.x - q.x, p.y - q.y))
    }

    /// On the court or where its players stand, which leaves out spectators and
    /// the court next door.
    func isInPlay(_ c: CGPoint) -> Bool {
        guard let s = sport else { return false }
        let side = s == .tennis ? 12.0 : 7.0, back = s == .tennis ? 21.0 : 13.0
        return Double(c.x) > -side && Double(c.x) < s.width + side
            && Double(c.y) > -back && Double(c.y) < s.depth + back
    }

    /// Close enough to measure. Past this, one pixel is worth most of a foot and
    /// a wobble would read as a sprint.
    func isMeasurable(_ c: CGPoint) -> Bool {
        guard let fit = current, isInPlay(c),
              let p = fit.project(Double(c.x), Double(c.y)),
              let q = fit.project(Double(c.x), Double(c.y) + 1),
              let r = fit.project(Double(c.x) + 1, Double(c.y)) else { return false }
        // Pixels per foot in the worst direction: the area of a square foot over
        // its longest side.
        let ax = q.x - p.x, ay = q.y - p.y, bx = r.x - p.x, by = r.y - p.y
        let longest = max(hypot(ax, ay), hypot(bx, by))
        return longest > 0 && abs(ax * by - ay * bx) / longest > 1.3
    }

    /// Feet from the net.
    func fromNet(_ c: CGPoint) -> Double? {
        sport.map { abs(Double(c.y) - $0.depth / 2) }
    }

    /// How far off a ball's speed could be, as a fraction. A ball crossing the
    /// view barely changes distance; one coming at the camera changes it a lot.
    func ballTolerance(from a: CGPoint, to b: CGPoint) -> Double {
        guard let fit = current, let p = courtPoint(a), let q = courtPoint(b) else { return 0.25 }
        let dx = Double(q.x - p.x), dy = Double(q.y - p.y)
        let vx = Double(p.x) - fit.camera.x, vy = Double(p.y) - fit.camera.y
        let l = hypot(dx, dy) * hypot(vx, vy)
        return l > 0 ? 0.10 + 0.15 * abs(dx * vx + dy * vy) / l : 0.25
    }

    static func mph(feetPerSecond: Double) -> Double { feetPerSecond * 0.681818 }

    // MARK: Keeping it current (capture queue)

    /// Any sport layer calls this each frame; only the first call does anything.
    func update(_ ctx: FrameContext) {
        guard ctx.frameIndex != frame else { return }
        frame = ctx.frameIndex
        let now = ctx.timestamp.seconds
        guard now.isFinite else { return }
        if now < nextLook - 30 { nextLook = 0; nextSearch = 0 }   // a new feed's clock
        guard now >= nextLook else { return }
        lock.lock()
        let running = busy, known = fit, again = soon
        if !running { busy = true; soon = false }
        lock.unlock()
        guard !running else { return }
        nextLook = now + (known == nil ? 0.4 : 0.7)
        guard let (gray, w, h) = SportCourt.gray(ctx.pixelBuffer) else {
            lock.lock(); busy = false; lock.unlock()
            return
        }
        // Even with a court in hand, look afresh now and then in case this is a
        // different one, or a different sport.
        let search = known == nil || again || now >= nextSearch
        if search { nextSearch = now + 10 }
        let players = fromNet
        queue.async { [weak self] in
            guard let self else { return }
            self.look(gray, w, h, known: known, search: search, players: players)
            self.lock.lock(); self.busy = false; self.lock.unlock()
        }
    }

    /// Where the players are, reported by whoever is tracking them.
    func noteFromNet(_ feet: Double) {
        fromNet.append(feet)
        if fromNet.count > 600 { fromNet.removeFirst(200) }
    }

    /// The camera changed, or sport mode was switched off.
    func reset() {
        queue.async {
            self.candidate = nil
            self.misses = 0
            self.otherSport = 0
            self.set(nil, .zero)
        }
    }

    // MARK: Looking (scan queue)

    private func look(_ gray: [UInt8], _ w: Int, _ h: Int, known: CourtFit?, search: Bool, players: [Double]) {
        if fitter?.width != w || fitter?.height != h {
            fitter = CourtFitter(width: w, height: h)
            candidate = nil
            if known != nil { set(nil, .zero); return }
        }
        guard let fitter else { return }
        let size = CGSize(width: w, height: h)

        if let known {
            if let moved = fitter.follow(known, in: gray) {
                misses = 0
                set(moved, size)
            } else {
                misses += 1
            }
            if misses >= 8 {
                EventLog.action("sport.court.lost", ["sport": known.sport.rawValue])
                misses = 0
                candidate = nil
                set(nil, .zero)
                return
            }
            guard search || misses > 2 else { return }
        }

        guard let found = pick(fitter.find(gray), players: players) else { return }
        if let known {
            if CourtFitter.agree(found, known, w, h) { otherSport = 0; return }
            // Something else has to turn up three times before it replaces a
            // court that's still being followed, once if that one has gone.
            otherSport += 1
            if otherSport < (misses > 2 ? 2 : 3) { nextSoon(); return }
        } else {
            guard let last = candidate, CourtFitter.agree(found, last, w, h) else { candidate = found; return }
        }
        otherSport = 0
        misses = 0
        candidate = nil
        EventLog.action("sport.court.found", [
            "sport": found.sport.rawValue,
            "lines": Int(found.coverage * 100),
            "cameraHeightFt": Int(found.camera.z.rounded())
        ])
        set(found, size)
    }

    /// Asks for a fresh search on the next look instead of in ten seconds.
    private func nextSoon() { lock.lock(); soon = true; lock.unlock() }

    /// With both sports on the ground, the players settle it: pickleball is
    /// played within about 22 feet of the net, tennis mostly further back.
    private func pick(_ fits: [CourtFit], players: [Double]) -> CourtFit? {
        guard fits.count > 1, players.count > 60 else { return fits.first }
        let middle = players.sorted()[players.count * 3 / 4]
        let sport: CourtSport = middle > 27 ? .tennis : .pickleball
        return fits.first { $0.sport == sport } ?? fits.first
    }

    private func set(_ new: CourtFit?, _ newSize: CGSize) {
        lock.lock()
        // Seen from beside the net either end could be called the near one.
        // Keep to whichever was chosen first, or positions would jump across.
        var next = new
        if let old = fit, let n = new, old.sport == n.sport, let was = old.project(0, 0),
           let a = n.project(0, 0), let b = n.project(n.sport.width, n.sport.depth),
           hypot(b.x - was.x, b.y - was.y) < hypot(a.x - was.x, a.y - was.y) { next = n.turned() }
        let changed = fit?.sport != next?.sport
        fit = next
        if new != nil { size = newSize }
        lock.unlock()
        if changed { DispatchQueue.main.async { self.playing = next?.sport } }
    }

    // MARK: Pixels

    /// The brightness plane, shrunk so its long side is 960.
    private static func gray(_ pb: CVPixelBuffer) -> ([UInt8], Int, Int)? {
        guard CVPixelBufferGetPlaneCount(pb) >= 1,
              CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        guard w > 200, h > 200 else { return nil }
        let k = min(1, Double(longSide) / Double(max(w, h)))
        let tw = Int(Double(w) * k), th = Int(Double(h) * k)
        var out = [UInt8](repeating: 0, count: tw * th)
        var src = vImage_Buffer(data: base, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            var dst = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(th),
                                    width: vImagePixelCount(tw), rowBytes: tw)
            return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        return ok ? (out, tw, th) : nil
    }
}
