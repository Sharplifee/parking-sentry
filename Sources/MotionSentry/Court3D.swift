import SceneKit
import SwiftUI

/// The court in three dimensions. Holds the scene, moves the camera and flies the
/// ball; `Rally3DView` only tells it what to show.
///
/// The scene is in feet: x across, y up, and the near end towards the viewer.
final class Court3D: NSObject, ObservableObject {
    enum Look: String, CaseIterable { case corner = "Corner", side = "Side", behind = "Behind", above = "Above" }

    /// Published a few times a second, for the slider and the numbers.
    @Published private(set) var time = 0.0
    @Published private(set) var playing = false
    @Published private(set) var current = 0
    @Published private(set) var replay: RallyReplay?
    @Published var slow = false
    @Published private(set) var look = Look.corner

    let scene = SCNScene()
    let camera = SCNNode()
    private let court = SCNNode(), shots = SCNNode(), folk = SCNNode()
    private let ball = SCNNode(), shade = SCNNode(), drop = SCNNode()
    private var sport: CourtSport?
    private var trails: [Trail] = []
    private var link: CADisplayLink?
    private var lastTick = 0.0, lastShown = 0.0

    /// Around, up, away and what it looks at. The camera eases towards the goal.
    /// `lift` and `slide` move the picture down and across, as shares of the distance.
    private struct Rig { var yaw, pitch, far: Double; var lift = 0.0, slide = 0.0 }
    private var rig = Rig(yaw: 0.6, pitch: 0.5, far: 60), goal = Rig(yaw: 0.6, pitch: 0.5, far: 60)
    /// Width over height of the view, so the whole court fits on any screen.
    private var shape = 0.6

    static let near = UIColor(red: 1, green: 0.6, blue: 0.3, alpha: 1), far = UIColor(red: 0.35, green: 0.82, blue: 1, alpha: 1)

    /// One shot's tube, the sheet under it and the marks it leaves.
    private struct Trail {
        let node: SCNNode
        let tube: SCNGeometryElement?, sheet: SCNGeometryElement?
        let sheetNode: SCNNode?, after: SCNNode?
        let points: Int
        let bounce: SCNNode?, bounceAt: Double
    }

    override init() {
        super.init()
        scene.background.contents = UIColor(red: 0.035, green: 0.04, blue: 0.05, alpha: 1)
        scene.fogColor = scene.background.contents ?? UIColor.black
        for n in [court, shots, folk] { scene.rootNode.addChildNode(n) }

        let lens = SCNCamera()
        lens.fieldOfView = 36
        lens.zNear = 1; lens.zFar = 500
        lens.wantsHDR = false
        camera.camera = lens
        scene.rootNode.addChildNode(camera)

        let sun = SCNNode(); sun.light = SCNLight(); sun.light!.type = .directional; sun.light!.intensity = 900
        sun.eulerAngles = SCNVector3(-1.0, 0.5, 0)
        let fill = SCNNode(); fill.light = SCNLight(); fill.light!.type = .ambient; fill.light!.intensity = 450
        scene.rootNode.addChildNode(sun); scene.rootNode.addChildNode(fill)

        let s = SCNSphere(radius: 0.32); s.segmentCount = 24
        s.firstMaterial!.diffuse.contents = UIColor(red: 0.9, green: 1, blue: 0.35, alpha: 1)
        s.firstMaterial!.emission.contents = UIColor(red: 0.45, green: 0.5, blue: 0.15, alpha: 1)
        ball.geometry = s
        shade.geometry = Court3D.disc(0.34, .black, 0.6)
        shade.renderingOrder = 5
        let pole = SCNCylinder(radius: 0.035, height: 1)
        pole.firstMaterial = Court3D.flat(.white, 0.45)
        drop.geometry = pole
        for n in [ball, shade, drop] { n.isHidden = true; scene.rootNode.addChildNode(n) }
        moveCamera()
    }

    // MARK: Pieces

    private static func flat(_ c: UIColor, _ alpha: Double = 1) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = c
        m.transparency = alpha
        m.isDoubleSided = true
        m.writesToDepthBuffer = alpha >= 1
        return m
    }
    private static func disc(_ r: Double, _ c: UIColor, _ alpha: Double) -> SCNGeometry {
        let g = SCNCylinder(radius: r, height: 0.01)
        g.radialSegmentCount = 32
        g.firstMaterial = flat(c, alpha)
        return g
    }
    private static func point(_ p: Vec) -> SCNVector3 { SCNVector3(p.x, p.z, -p.y) }

    /// A round tube along a path. Six sides are plenty at this size.
    private static func tube(_ P: [Vec], _ r: Double, _ m: SCNMaterial) -> (SCNGeometry, SCNGeometryElement)? {
        guard P.count > 1 else { return nil }
        let S = 6; var V: [SCNVector3] = [], I: [Int32] = []
        for i in P.indices {
            let d = (P[min(P.count - 1, i + 1)] - P[max(0, i - 1)]).unit
            var side = Vec(d.y, -d.x, 0); side = side.length < 0.01 ? Vec(1, 0, 0) : side.unit
            let up = Vec(side.y * d.z - side.z * d.y, side.z * d.x - side.x * d.z, side.x * d.y - side.y * d.x)
            for k in 0..<S { let a = Double(k) / Double(S) * 2 * .pi; V.append(point(P[i] + side * (r * cos(a)) + up * (r * sin(a)))) }
        }
        for i in 0..<(P.count - 1) { for k in 0..<S {
            let a = Int32(i * S + k), b = Int32(i * S + (k + 1) % S), c = a + Int32(S), e = b + Int32(S)
            I += [a, c, b, b, c, e]
        } }
        let el = SCNGeometryElement(indices: I, primitiveType: .triangles), g = SCNGeometry(sources: [SCNGeometrySource(vertices: V)], elements: [el])
        g.firstMaterial = m
        return (g, el)
    }
    /// The faint sheet from the arc down to the court, which is what makes a height
    /// readable on a flat screen.
    private static func sheet(_ P: [Vec], _ m: SCNMaterial) -> (SCNGeometry, SCNGeometryElement)? {
        guard P.count > 1 else { return nil }
        var V: [SCNVector3] = [], I: [Int32] = []
        for p in P { V.append(point(p)); V.append(point(Vec(p.x, p.y, 0.03))) }
        for i in 0..<(P.count - 1) { let a = Int32(i * 2); I += [a, a + 1, a + 2, a + 2, a + 1, a + 3] }
        let el = SCNGeometryElement(indices: I, primitiveType: .triangles), g = SCNGeometry(sources: [SCNGeometrySource(vertices: V)], elements: [el])
        g.firstMaterial = m
        return (g, el)
    }

    /// Paint, floor and net, built once per sport.
    func build(_ s: CourtSport) {
        guard s != sport else { return }
        sport = s
        court.childNodes.forEach { $0.removeFromParentNode() }
        let r = BallRules.of(s), long = 2 * r.halfL
        func slab(_ w: Double, _ l: Double, _ y: Double, _ z: Double, _ c: UIColor) {
            let g = SCNBox(width: w, height: 0.02, length: l, chamferRadius: 0)
            g.firstMaterial = Court3D.flat(c)
            let n = SCNNode(geometry: g); n.position = SCNVector3(0, y, z); court.addChildNode(n)
        }
        slab(400, 400, -0.08, 0, UIColor(red: 0.06, green: 0.072, blue: 0.087, alpha: 1))
        slab(2 * r.halfW, long, -0.05, 0, UIColor(red: 0.105, green: 0.17, blue: 0.235, alpha: 1))
        if s == .pickleball { slab(2 * r.halfW, 2 * r.front, -0.03, 0, UIColor(red: 0.13, green: 0.21, blue: 0.29, alpha: 1)) }
        for l in s.lines {
            let w = abs(l.x1 - l.x0) + 0.17, d = abs(l.y1 - l.y0) + 0.17
            let g = SCNBox(width: w, height: 0.02, length: d, chamferRadius: 0)
            g.firstMaterial = Court3D.flat(UIColor(white: 0.92, alpha: 1))
            let n = SCNNode(geometry: g)
            n.position = SCNVector3((l.x0 + l.x1) / 2 - s.width / 2, 0, -((l.y0 + l.y1) / 2 - s.depth / 2))
            court.addChildNode(n)
        }
        // The net dips in the middle, so it's built in strips.
        let half = r.halfW + 1, steps = 24
        func height(_ x: Double) -> Double { r.netMid + (r.netPost - r.netMid) * min(1, abs(x) / half) }
        let xs = (0...steps).map { -half + 2 * half * Double($0) / Double(steps) }
        var V: [SCNVector3] = [], I: [Int32] = []
        for x in xs { V.append(SCNVector3(x, height(x), 0)); V.append(SCNVector3(x, 0.05, 0)) }
        for i in 0..<steps { let a = Int32(i * 2); I += [a, a + 1, a + 2, a + 2, a + 1, a + 3] }
        let mesh = SCNGeometry(sources: [SCNGeometrySource(vertices: V)], elements: [SCNGeometryElement(indices: I, primitiveType: .triangles)])
        mesh.firstMaterial = Court3D.flat(UIColor(white: 0.8, alpha: 1), 0.16)
        let net = SCNNode(geometry: mesh); net.renderingOrder = 2; court.addChildNode(net)
        if let (tape, _) = Court3D.tube(xs.map { Vec($0, 0, height($0)) }, 0.08, Court3D.flat(.white)) { court.addChildNode(SCNNode(geometry: tape)) }
        for x in [-half, half] {
            let g = SCNCylinder(radius: 0.12, height: r.netPost)
            g.firstMaterial = Court3D.flat(UIColor(white: 0.55, alpha: 1))
            let n = SCNNode(geometry: g); n.position = SCNVector3(x, r.netPost / 2, 0); court.addChildNode(n)
        }
        aim(look, animated: false)
    }

    // MARK: What it shows

    private func clear() {
        shots.childNodes.forEach { $0.removeFromParentNode() }
        folk.childNodes.forEach { $0.removeFromParentNode() }
        trails = []
        for n in [ball, shade, drop] { n.isHidden = true }
    }

    /// One rally, ready to fly.
    func show(_ p: RallyReplay, from shot: Int = 0, play: Bool = true) {
        clear()
        replay = p
        for i in p.shots.indices {
            let s = p.shots[i], P = p.arcs[i], c = s.near ? Court3D.near : Court3D.far, node = SCNNode()
            let tube = Court3D.tube(P, 0.11, Court3D.flat(c)), sheet = Court3D.sheet(P, Court3D.flat(c, 0.13))
            if let t = tube { node.addChildNode(SCNNode(geometry: t.0)) }
            let under = sheet.map { SCNNode(geometry: $0.0) }
            if let under { under.renderingOrder = 3; node.addChildNode(under) }
            // Dashes for the part that never happened: where a volleyed ball was going.
            var after: SCNNode?
            if s.aimed, s.unseen.count > 2 {
                let q = SCNNode(), U = s.unseen
                for k in stride(from: 0, to: U.count - 1, by: 2) { if let d = Court3D.tube(Array(U[k...min(U.count - 1, k + 1)]), 0.07, Court3D.flat(c, 0.7)) { q.addChildNode(SCNNode(geometry: d.0)) } }
                node.addChildNode(q); after = q
            }
            var mark: SCNNode?, when = 0.0
            if let l = s.land {
                let ring = SCNTorus(ringRadius: 0.55, pipeRadius: 0.07)
                ring.firstMaterial = Court3D.flat(s.call == .out ? UIColor(red: 1, green: 0.3, blue: 0.3, alpha: 1) : .white, s.aimed ? 0.55 : 1)
                let n = SCNNode(geometry: ring); n.position = SCNVector3(l.x, 0.06, -l.y)
                node.addChildNode(n); mark = n
                when = s.aimed ? Double(P.count) : Double(P.indices.min { hypot(P[$0].x - l.x, P[$0].y - l.y) + P[$0].z < hypot(P[$1].x - l.x, P[$1].y - l.y) + P[$1].z } ?? 0)
            }
            shots.addChildNode(node)
            trails.append(Trail(node: node, tube: tube?.1, sheet: sheet?.1, sheetNode: under, after: after, points: P.count, bounce: mark, bounceAt: when))
        }
        for w in p.people(at: 0) { folk.addChildNode(figure(w.seat)) }
        seek(p.starts[min(shot, p.starts.count - 1)])
        playing = play
        run()
    }

    /// A plain standing marker: enough to see who was where, and no more than was measured.
    private func figure(_ s: Seat) -> SCNNode {
        let c = s.isNear ? Court3D.near : Court3D.far, n = SCNNode()
        n.name = "\(s.rawValue)"
        let body = SCNCapsule(capRadius: 0.62, height: 5.7)
        body.firstMaterial = Court3D.flat(c, 0.15)
        let b = SCNNode(geometry: body); b.position.y = 2.85; b.renderingOrder = 4
        let ring = SCNTorus(ringRadius: 0.95, pipeRadius: 0.05); ring.firstMaterial = Court3D.flat(c, 0.9)
        let g = SCNNode(geometry: ring); g.position.y = 0.05
        n.addChildNode(b); n.addChildNode(g)
        return n
    }

    /// Every arc at once, hitter at the near end, coloured by speed over the heat
    /// of where they landed.
    func show(every S: [BallShot], floor: CGImage?, size: CGSize, speeds: ClosedRange<Double>) {
        clear()
        replay = nil; playing = false
        for s in S {
            let g = s.near ? 1.0 : -1.0, v = s.mph.map { ($0 - speeds.lowerBound) / max(1, speeds.upperBound - speeds.lowerBound) }
            let c = v.map { q -> UIColor in let k = HeatRamp.rgb(0.25 + 0.75 * min(1, max(0, q))); return UIColor(red: k[0] / 255, green: k[1] / 255, blue: k[2] / 255, alpha: 1) } ?? UIColor(white: 0.5, alpha: 1)
            if let t = Court3D.tube(s.flight.map { Vec($0.x * g, $0.y * g, $0.z) }, S.count > 60 ? 0.045 : 0.07, Court3D.flat(c, S.count > 60 ? 0.3 : 0.7)) {
                let n = SCNNode(geometry: t.0); n.renderingOrder = 3; shots.addChildNode(n)
            }
        }
        if let floor {
            let p = SCNPlane(width: size.width, height: size.height)
            p.firstMaterial = Court3D.flat(.white, 0.9)
            p.firstMaterial!.diffuse.contents = floor
            p.firstMaterial!.diffuse.magnificationFilter = .linear
            let n = SCNNode(geometry: p); n.eulerAngles.x = -.pi / 2; n.position.y = 0.03; n.renderingOrder = 1
            shots.addChildNode(n)
        }
        run()
    }

    // MARK: Time

    func toggle() {
        guard let p = replay else { return }
        if !playing, time >= p.length - 0.02 { seek(0) }
        playing.toggle()
        run()
    }
    func pause() { playing = false }
    func go(to i: Int) { guard let p = replay, p.starts.indices.contains(i) else { return }; seek(p.starts[i]); playing = true; run() }
    func seek(_ t: Double) {
        guard let p = replay else { return }
        clock = min(p.length, max(0, t))
        draw(); tell()
    }
    private var clock = 0.0
    private func tell() { time = clock; if let p = replay { let i = p.shot(at: clock); if i != current { current = i } } }

    private func draw() {
        guard let p = replay else { return }
        let i = p.shot(at: clock)
        for (k, t) in trails.enumerated() {
            t.node.isHidden = k > i
            guard k <= i else { continue }
            let u = k < i ? t.points : min(t.points, max(0, Int(p.along(k, at: clock)) + 1)), done = max(0, u - 1)
            t.tube?.primitiveRange = NSRange(location: 0, length: done * 12)
            t.sheet?.primitiveRange = NSRange(location: 0, length: done * 2)
            // Older shots step back so the one in the air stands out.
            t.node.opacity = k == i ? 1 : (k == i - 1 ? 0.4 : 0.16)
            t.sheetNode?.isHidden = k != i
            t.after?.isHidden = k != i || u < t.points
            t.bounce?.isHidden = Double(u) < t.bounceAt
        }
        if let b = p.ball(at: clock) {
            ball.position = Court3D.point(b)
            shade.position = SCNVector3(b.x, 0.05, -b.y)
            drop.position = SCNVector3(b.x, b.z / 2, -b.y)
            drop.scale.y = Float(max(0.05, b.z))
            for n in [ball, shade, drop] { n.isHidden = false }
        } else { for n in [ball, shade, drop] { n.isHidden = true } }
        for w in p.people(at: clock) {
            var n = folk.childNode(withName: "\(w.seat.rawValue)", recursively: false)
            if n == nil { n = figure(w.seat); folk.addChildNode(n!) }
            n!.position = SCNVector3(w.x, 0, -w.y)
        }
    }

    // MARK: The clock behind it

    private func run() {
        guard link == nil else { return }
        lastTick = 0
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }
    func stop() { link?.invalidate(); link = nil; playing = false }

    @objc private func tick(_ l: CADisplayLink) {
        let dt = lastTick == 0 ? 0 : min(0.1, l.timestamp - lastTick)
        lastTick = l.timestamp
        if playing, let p = replay {
            clock = min(p.length, clock + dt * (slow ? 0.3 : 1))
            draw()
            if clock >= p.length { playing = false; tell() }
            else if l.timestamp - lastShown > 0.08 { lastShown = l.timestamp; tell() }
        }
        let k = 1 - exp(-dt * 9)
        rig.yaw += (goal.yaw - rig.yaw) * k; rig.pitch += (goal.pitch - rig.pitch) * k; rig.far += (goal.far - rig.far) * k
        rig.lift += (goal.lift - rig.lift) * k; rig.slide += (goal.slide - rig.slide) * k
        moveCamera()
        let still = abs(goal.yaw - rig.yaw) + abs(goal.pitch - rig.pitch) + abs(goal.far - rig.far) / 50 < 1e-3
        if !playing, still { l.invalidate(); link = nil }   // nothing moving costs nothing
    }

    // MARK: Camera

    /// Turns to a named view, the short way round, from far enough to fit it all.
    func aim(_ l: Look, animated: Bool = true) {
        look = l
        guard let sport else { return }
        let (yaw, pitch): (Double, Double)
        switch l {
        case .corner: (yaw, pitch) = shape < 1 ? (0.36, 0.52) : (0.75, 0.4)
        case .side: (yaw, pitch) = (.pi / 2, 0.13)
        case .behind: (yaw, pitch) = (0, 0.36)
        case .above: (yaw, pitch) = (0, 1.5)
        }
        var to = fitted(yaw, pitch, BallRules.of(sport))
        while to.yaw - rig.yaw > .pi { to.yaw -= 2 * .pi }
        while to.yaw - rig.yaw < -.pi { to.yaw += 2 * .pi }
        goal = to
        if animated { run() } else { rig = to; moveCamera() }
    }
    /// The closest spot that keeps the whole court, and the air above it, inside the
    /// part of the view the words leave free.
    private func fitted(_ yaw: Double, _ pitch: Double, _ r: BallRules) -> Rig {
        let th = tan(18 * Double.pi / 180) * max(1, shape), tv = tan(18 * Double.pi / 180) / min(1, shape)
        let left = -0.93, right = 0.93, low = -0.9, high = shape < 1 ? 0.34 : 0.8
        var P: [Vec] = []
        for x in [-r.halfW - 1.5, r.halfW + 1.5] { for y in [-r.halfL - 2, r.halfL + 2] { for z in [0.0, 6] { P.append(Vec(x, y, z)) } } }
        let sy = sin(yaw), cy = cos(yaw), sp = sin(pitch), cp = cos(pitch)
        // Camera space: across, up, and away from the point it turns about.
        let Q = P.map { p -> Vec in
            let x = p.x, y = p.z - 2, z = -p.y, flat = x * sy + z * cy
            return Vec(x * cy - z * sy, y * cp - flat * sp, -(y * sp + flat * cp))
        }
        func place(_ far: Double) -> (ok: Bool, lift: Double, slide: Double) {
            var lift = 0.0, slide = 0.0, w = 9.0, h = 9.0
            for _ in 0..<8 {
                let X = Q.map { ($0.x - slide * far) / (max(1, far + $0.z) * th) }, Y = Q.map { ($0.y - lift * far) / (max(1, far + $0.z) * tv) }
                w = X.max()! - X.min()!; h = Y.max()! - Y.min()!
                slide += ((X.max()! + X.min()!) / 2 - (left + right) / 2) * th
                lift += ((Y.max()! + Y.min()!) / 2 - (low + high) / 2) * tv
            }
            return (w <= right - left && h <= high - low, lift, slide)
        }
        var a = r.halfL * 1.1, b = 400.0
        for _ in 0..<26 { let m = (a + b) / 2; if place(m).ok { b = m } else { a = m } }
        let q = place(b)
        return Rig(yaw: yaw, pitch: pitch, far: b, lift: q.lift, slide: q.slide)
    }
    func turn(_ dx: Double, _ dy: Double) {
        goal.yaw -= dx * 0.008
        goal.pitch = min(1.54, max(0.04, goal.pitch + dy * 0.006))
        rig.yaw = goal.yaw; rig.pitch = goal.pitch
        moveCamera()
    }
    func zoom(_ k: Double) { goal.far = min(260, max(14, goal.far / k)); rig.far = goal.far; moveCamera() }
    func fit(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        let s = Double(size.width / size.height)
        guard abs(s - shape) > 0.02 else { return }
        shape = s
        // The lens angle is measured across the shorter side.
        camera.camera?.projectionDirection = s < 1 ? .horizontal : .vertical
        aim(look, animated: false)
    }
    private func moveCamera() {
        let sy = sin(rig.yaw), cy = cos(rig.yaw), sp = sin(rig.pitch), cp = cos(rig.pitch), up = rig.lift * rig.far, side = rig.slide * rig.far
        camera.position = SCNVector3(rig.far * cp * sy + side * cy - up * sp * sy,
                                     max(0.6, 2 + rig.far * sp + up * cp),
                                     rig.far * cp * cy - side * sy - up * sp * cy)
        camera.eulerAngles = SCNVector3(-rig.pitch, rig.yaw, 0)
        // The ground fades away instead of ending at an edge.
        scene.fogStartDistance = rig.far * 1.25
        scene.fogEndDistance = rig.far * 2.1
    }
}

/// The scene on screen: one finger turns it, two fingers bring it closer.
struct Court3DStage: UIViewRepresentable {
    let court: Court3D

    func makeCoordinator() -> Hands { Hands(court) }
    func makeUIView(context: Context) -> SCNView {
        let v = Sized()
        v.scene = court.scene
        v.pointOfView = court.camera
        v.antialiasingMode = .multisampling4X
        v.preferredFramesPerSecond = 60
        v.backgroundColor = .black
        v.onSize = { [weak court] in court?.fit($0) }
        v.addGestureRecognizer(UIPanGestureRecognizer(target: context.coordinator, action: #selector(Hands.pan)))
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Hands.pinch)))
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {}

    final class Sized: SCNView {
        var onSize: (CGSize) -> Void = { _ in }
        override func layoutSubviews() { super.layoutSubviews(); onSize(bounds.size) }
    }
    final class Hands: NSObject {
        let court: Court3D
        init(_ c: Court3D) { court = c }
        @objc func pan(_ g: UIPanGestureRecognizer) {
            let d = g.translation(in: g.view)
            court.turn(d.x, d.y)
            g.setTranslation(.zero, in: g.view)
        }
        @objc func pinch(_ g: UIPinchGestureRecognizer) { court.zoom(Double(g.scale)); g.scale = 1 }
    }
}
