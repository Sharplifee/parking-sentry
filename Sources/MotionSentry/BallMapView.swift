import SwiftUI

/// One warm hue, dark to light, so more is always brighter.
enum HeatRamp {
    private static let stops: [(at: Double, rgb: [Double])] = [(0, [38, 16, 9]), (0.3, [122, 48, 24]), (0.58, [201, 89, 44]), (0.82, [255, 154, 77]), (1, [255, 214, 148])]
    static func rgb(_ v: Double) -> [Double] {
        let t = min(1, max(0, v)), i = max(1, stops.firstIndex { $0.at >= t } ?? stops.count - 1)
        let a = stops[i - 1], b = stops[i], u = (t - a.at) / (b.at - a.at)
        return zip(a.rgb, b.rgb).map { $0 + ($1 - $0) * u }
    }
    static func color(_ v: Double) -> Color {
        let c = rgb(v)
        return Color(red: c[0] / 255, green: c[1] / 255, blue: c[2] / 255)
    }

    /// The heat as a small picture, for the canvas or the 3D floor to smooth.
    /// Nothing is drawn on the side of the net the ball can't be on, and the edge
    /// fades out. With `speeds`, the color is how fast and the strength how many.
    static func picture(_ F: BallMap.Field, far: Bool, speeds: (Double, Double)? = nil) -> CGImage? {
        guard F.top > 0 else { return nil }
        var px = [UInt8](repeating: 0, count: F.cols * F.rows * 4)
        for j in 0..<F.rows { for i in 0..<F.cols where (F.centre(i, j).y > 0) == far {
            let o = j * F.cols + i, h = F.heat[o] / F.top
            let v = speeds.map { (F.mph[o] - $0.0) / max(1, $0.1 - $0.0) } ?? pow(h, 0.75)
            let edge = min(1, Double(min(i, F.cols - 1 - i)) / 5 + 0.1) * min(1, Double(min(j, F.rows - 1 - j)) / 5 + 0.1)
            let a = min(1, max(0, h - (speeds != nil ? 0.05 : 0.03)) * (speeds != nil ? 9 : 5)) * edge, c = rgb(v), k = ((F.rows - 1 - j) * F.cols + i) * 4
            for q in 0..<3 { px[k + q] = UInt8(min(255, c[q] * a)) }
            px[k + 3] = UInt8(255 * a)
        } }
        guard let data = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: F.cols, height: F.rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: F.cols * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    static let bar = LinearGradient(stops: stops.map { .init(color: color($0.at), location: $0.at) }, startPoint: .leading, endPoint: .trailing)
}

/// Every ball on one court: where it landed, where it was hit, who met it and what
/// came back, as heat, paths and spread. The hitter is always at the bottom.
struct BallMapView: View {
    private enum Mode: String, CaseIterable { case land, from, met, back, next
        var title: String { switch self { case .land: "Landed"; case .from: "Hit from"; case .met: "Met at"; case .back: "Reply"; case .next: "Next ball" } }
        var says: String { switch self {
            case .land: "Where the ball came down. The hitter is at the bottom."
            case .from: "Where the ball was hit. The hitter is at the bottom."
            case .met: "Where the other end met it. The hitter is at the bottom."
            case .back: "Where the ball that came back landed. The hitter is at the bottom."
            case .next: "Tap the lower half to see where a ball hit from there usually goes."
        } }
        var spot: BallMap.Spot? { BallMap.Spot(rawValue: rawValue) }
    }
    private enum End: String, CaseIterable { case both = "Both ends", near = "Near end", far = "Far end" }
    private enum Pick: Hashable { case all, third, kind(BallShot.Kind)
        var title: String { switch self { case .all: "All shots"; case .third: "Third shots"; case .kind(let k): k.title } }
        func has(_ b: MapBall) -> Bool { switch self { case .all: true; case .third: b.third; case .kind(let k): b.kind == k } }
    }

    @ObservedObject private var book = BallBook.shared
    @ObservedObject private var court = SportCourt.shared
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: CourtSport?
    @State private var mode = Mode.land
    @State private var end = End.both
    @State private var pick = Pick.all
    @State private var bySpeed = false
    @State private var dots = true
    @State private var paths = false
    @State private var rings = true
    @State private var ball: UUID?
    @State private var from: Spot2?
    @State private var clearing = false
    @State private var solid = false
    /// The ball to open the 3D view on.
    @State private var flown: UUID?

    init() {}
    /// Opens on a given view, for scripts/ball-check to photograph.
    init(start words: [String]) {
        if words.contains("next") { _mode = State(initialValue: .next) }
        if words.contains("drive") { _pick = State(initialValue: .kind(.drive)) }
        _paths = State(initialValue: words.contains("paths"))
        _bySpeed = State(initialValue: words.contains("speed"))
        showOne = words.contains("one")
        toBottom = words.contains("bottom")
        _solid = State(initialValue: words.contains("3d"))
        self.words = words
    }
    private var showOne = false
    private var toBottom = false
    private var words: [String] = []

    private var sport: CourtSport {
        chosen ?? court.playing ?? (CourtSport.allCases.max { (book.rallies[$0]?.count ?? 0) < (book.rallies[$1]?.count ?? 0) } ?? .pickleball)
    }

    var body: some View {
        let map = BallMap(sport), all = BallMap.balls(book.rallies[sport] ?? [])
        NavigationStack {
            Group {
                if all.isEmpty { empty }
                else if solid { Rally3DView(sport: sport, rallies: book.rallies[sport] ?? [], start: flown, words: words) }
                else { content(map, all) }
            }
            .navigationTitle("Ball map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Show as", selection: $solid) { Text("Map").tag(false); Text("3D").tag(true) }
                        .pickerStyle(.segmented).frame(width: 150)
                        .onChange(of: solid) { _, on in if !on { flown = nil } }
                }
                ToolbarItem(placement: .topBarLeading) {
                    if !all.isEmpty { Button("Clear") { clearing = true } }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Clear every \(sport.title.lowercased()) ball?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear \(all.count) balls", role: .destructive) { book.clear(sport); ball = nil; from = nil }
            } message: { Text("This can't be undone.") }
        }
        .onAppear { EventLog.action("sport.map.open", ["sport": sport.rawValue, "balls": all.count]) }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            sports
            Spacer()
            Image(systemName: "circle.grid.cross").font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
            Text("No \(sport.title.lowercased()) shots yet").font(Style.title)
            Text("Point the camera at the whole court from behind one end, up high if you can. The map fills in after each rally.")
                .font(Style.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer(); Spacer()
        }
        .padding(24)
    }

    private var sports: some View {
        Picker("Sport", selection: Binding(get: { sport }, set: { chosen = $0; ball = nil; from = nil; pick = .all })) {
            ForEach(CourtSport.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    // MARK: Filled in

    private func content(_ map: BallMap, _ all: [MapBall]) -> some View {
        let mine = all.filter { end == .both || $0.near == (end == .near) }
        let kinds = count(mine), choice = pick == .all || kinds.contains { $0.0 == pick } ? pick : .all
        let shown = mine.filter(choice.has)
        let P = mode.spot.map { BallMap.points(shown, $0) } ?? []
        let middle = usual(shown), start = from ?? middle
        let next = mode == .next ? map.forecast(shown, from: start) : nil
        let range = speeds(shown)
        let ring = choice != .all && mode != .next && rings ? BallMap.spread(P) : nil
        let one = showOne && ball == nil ? P.first { $0.ball.reply?.land != nil && $0.ball.from != nil } : P.first { $0.ball.id == ball }

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sports
                Picker("What the map shows", selection: $mode) { ForEach(Mode.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
                    .onChange(of: mode) { _, _ in ball = nil }
                Text(mode.says).font(Style.caption).foregroundStyle(.secondary)

                CourtCanvas(map: map, points: P, heat: image(map, P, next, range), paths: paths && mode != .next ? lanes(shown) : [],
                            rings: ring?.rings ?? [], dots: dots && mode != .next, hollow: hollow, one: one?.ball,
                            from: mode == .next ? start : nil, lanes: next?.lanes, best: next?.best) { tap($0, P, map) }
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Heat map: \(mode.title), \(choice.title), \(end.rawValue)")

                scale(range)
                if mode == .land || mode == .back {
                    HStack(spacing: 14) {
                        Label("Seen landing", systemImage: "circle.fill")
                        Label("Met in the air, landing worked out", systemImage: "circle")
                    }
                    .font(Style.footnote).foregroundStyle(.secondary).imageScale(.small)
                }
                filters(kinds, choice, mine.count)

                if let one { picked(one.ball, map, P) }
                else if mode == .next { forecast(next, map, shown) }
                else { numbers(shown, ring, choice) }
                table(mine, kinds, map)
            }
            .padding(16)
        }
        .defaultScrollAnchor(toBottom ? .bottom : .top)
    }

    private var hollow: (MapBall) -> Bool {
        switch mode { case .land: { $0.aimed }; case .back: { $0.reply?.aimed ?? false }; default: { _ in false } }
    }
    private func count(_ B: [MapBall]) -> [(Pick, Int)] {
        var c: [Pick: Int] = [:]
        for b in B {
            if b.kind != .shot { c[.kind(b.kind), default: 0] += 1 }
            if b.third, sport == .pickleball { c[.third, default: 0] += 1 }
        }
        return c.sorted { $0.value == $1.value ? $0.key.title < $1.key.title : $0.value > $1.value }.map { ($0.key, $0.value) }
    }
    private func usual(_ B: [MapBall]) -> Spot2 {
        let F = B.compactMap(\.from)
        return F.isEmpty ? Spot2(0, sport == .tennis ? -39 : -15) : Spot2(BallMap.middle(F.map(\.x)), BallMap.middle(F.map(\.y)))
    }
    private func speeds(_ B: [MapBall]) -> (Double, Double) {
        let a = B.compactMap(\.mph).sorted()
        guard let first = a.first, let last = a.last else { return (0, 60) }
        let lo = a.count > 20 ? a[a.count / 20] : first, hi = a.count > 20 ? a[a.count * 19 / 20] : last
        return ((lo / 5).rounded(.down) * 5, max((hi / 5).rounded(.up) * 5, (lo / 5).rounded(.down) * 5 + 5))
    }
    private func lanes(_ B: [MapBall]) -> [[Spot2]] {
        B.map { mode == .back ? ($0.reply?.path ?? []) : $0.path }.filter { $0.count > 2 }
    }

    private func image(_ map: BallMap, _ P: [BallMap.Point], _ next: BallMap.Forecast?, _ range: (Double, Double)) -> CGImage? {
        let speed = bySpeed && mode != .next
        let F = map.field(mode == .next ? (next?.points ?? []) : (speed ? P.filter { $0.mph != nil } : P))
        return HeatRamp.picture(F, far: mode == .land || mode == .met || mode == .next, speeds: speed ? range : nil)
    }

    private func tap(_ p: Spot2, _ P: [BallMap.Point], _ map: BallMap) {
        if mode == .next {
            if p.y < 0 { from = Spot2(min(map.rules.halfW + 2, max(-map.rules.halfW - 2, p.x)), max(-map.rules.halfL - 4, min(-1, p.y))) }
            return
        }
        let reach = sport == .tennis ? 4.0 : 2.4
        let best = P.min { $0.p.distance(p) < $1.p.distance(p) }
        let id = best.flatMap { $0.p.distance(p) < reach ? $0.ball.id : nil }
        ball = id == ball ? nil : id
    }

    // MARK: Pieces

    private func scale(_ range: (Double, Double)) -> some View {
        HStack(spacing: 8) {
            Text(mode == .next ? "Less likely" : bySpeed ? "\(Int(range.0)) mph or less" : "Fewer")
            Capsule().fill(HeatRamp.bar).frame(height: 8)
            Text(mode == .next ? "More likely" : bySpeed ? "\(Int(range.1)) mph or more" : "More")
        }
        .font(Style.footnote).foregroundStyle(.secondary)
    }

    private func filters(_ kinds: [(Pick, Int)], _ choice: Pick, _ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Whose shots", selection: $end) { ForEach(End.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
                .onChange(of: end) { _, _ in ball = nil }
            HStack {
                Text("Shot").font(Style.body)
                Spacer()
                Picker("Shot", selection: Binding(get: { choice }, set: { pick = $0; ball = nil })) {
                    Text("All shots, \(n)").tag(Pick.all)
                    ForEach(kinds, id: \.0) { Text("\($0.0.title), \($0.1)").tag($0.0) }
                }
                .labelsHidden()
            }
            if mode != .next {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("Color by speed", bySpeed) { bySpeed.toggle() }
                        chip("Every ball", dots) { dots.toggle() }
                        chip("Paths", paths) { paths.toggle() }
                        if choice != .all { chip("Spread", rings) { rings.toggle() } }
                    }
                }
            }
        }
    }
    private func chip(_ title: String, _ on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title).font(Style.body)
                .padding(.horizontal, 14).frame(minHeight: Style.touch)
                .background(on ? Color.orange.opacity(0.28) : Color.secondary.opacity(0.14), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func numbers(_ B: [MapBall], _ ring: BallMap.Spread?, _ choice: Pick) -> some View {
        let s = BallMap.sum(B)
        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 10) {
                big("Average speed", s.mph.map { "\(Int($0.rounded()))" }, "mph")
                big("Fastest", s.top?.mph.map { "\(Int($0.rounded()))" }, "mph")
                big("Time to react", s.gap.map { String(format: "%.1f", $0) }, "seconds")
                big("Came back at", s.back.map { "\(Int($0.rounded()))" }, "mph")
            }
            if let ring {
                Text("\(Text("Spread \(feet(ring.feet)).").fontWeight(.semibold)) Two out of three \(choice.title.lowercased()) balls \(mode == .land ? "came down" : "were") within that distance of the usual spot for that side.")
            }
            if s.out > 0 { Text("\(s.out) landed out.") }
            if s.met > 0 { Text("\(s.met) \(s.met == 1 ? "ball that was" : "balls that were") going out got played anyway.") }
            Text("Tap a ball on the map to see its path, who met it and what came back.").font(Style.caption).foregroundStyle(.secondary)
        }
        .font(Style.body)
    }
    private func big(_ title: String, _ v: String?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Style.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(v ?? "–").font(.system(size: 28, weight: .medium)).monospacedDigit()
                if v != nil { Text(unit).font(Style.caption).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
    private func feet(_ v: Double) -> String { v < 10 ? String(format: "%.1f ft", v) : "\(Int(v.rounded())) ft" }

    private func picked(_ b: MapBall, _ map: BallMap, _ P: [BallMap.Point]) -> some View {
        func step(_ d: Int) { if let i = P.firstIndex(where: { $0.ball.id == b.id }) { ball = P[(i + d + P.count) % P.count].ball.id } }
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(b.third && sport == .pickleball ? "Third shot, " : "")\(b.kind.title), \(b.near ? "near" : "far") end").font(Style.title)
            fact("When", b.date.formatted(date: .abbreviated, time: .shortened))
            fact("Speed off the racket", b.mph.map { String(format: "%.0f mph ±%.0f", $0, b.mphMargin ?? 0) } ?? "not seen")
            if let l = b.land {
                fact(b.aimed ? "Was heading" : "Landed", "\(map.place(l)), within \(feet(b.margin))" + (b.call == .out ? (b.aimed ? ". It was going out" : ". Out") : b.call == .close ? ". Too close to call" : ""))
            }
            if let r = b.reply {
                fact("Met", String(format: "%.2f seconds later", r.after) + (r.at.map { ", \(feet(abs($0.y))) from the net" } ?? ""))
                fact("Came back", (r.mph.map { String(format: "at %.0f mph", $0) } ?? "speed not seen") + (r.land.map { ", \(r.aimed ? "heading" : "landing") \(map.place($0))" } ?? ""))
            }
            HStack(spacing: 8) {
                if book.rallies[sport]?.joined().first(where: { $0.id == b.id })?.arc != nil { chip("See in 3D", false) { flown = b.id; solid = true } }
                chip("Before", false) { step(-1) }
                chip("After", false) { step(1) }
                chip("Show all", false) { ball = nil }
            }
        }
    }
    private func fact(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(Style.caption).foregroundStyle(.secondary)
            Text(v).font(Style.body)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func forecast(_ f: BallMap.Forecast?, _ map: BallMap, _ B: [MapBall]) -> some View {
        if let f {
            VStack(alignment: .leading, spacing: 8) {
                Text("A ball from here most often goes \(f.best.title)").font(Style.title)
                Text("\(Int((f.deep * 100).rounded()))% go past the \(sport == .tennis ? "service line" : "kitchen")\(f.mph.map { ", at about \(Int($0.rounded())) mph" } ?? ""). About \(max(1, Int(f.near.rounded()))) \(Int(f.near.rounded()) <= 1 ? "ball was" : "balls were") hit near this spot\(f.near < 4 ? ", so treat it as a hint" : "").")
                if let t = map.proven(B) {
                    let holds = Double(t.hit - t.plain) >= max(3, 0.05 * Double(t.of))
                    Text("\(Text(holds ? "It holds up." : "Don't lean on it yet.").fontWeight(.semibold)) Tested on these rallies, it named the right third of the court \(t.hit) of \(t.of) times. Always naming the most common third gets \(t.plain).")
                        .foregroundStyle(holds ? Color.primary : Color.orange)
                }
            }
            .font(Style.body)
        } else {
            Text("At least 5 balls with a known landing are needed first.").font(Style.body).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func table(_ B: [MapBall], _ kinds: [(Pick, Int)], _ map: BallMap) -> some View {
        let rows = kinds.filter { $0.1 >= 3 }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("How tight each shot is").font(Style.title).padding(.top, 6)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
                    GridRow { Text("Shot"); Text("Spread"); Text("Average"); Text("Fastest") }
                        .font(Style.caption).foregroundStyle(.secondary)
                    ForEach(rows, id: \.0) { row in
                        let mine = B.filter(row.0.has), s = BallMap.sum(mine), tight = BallMap.spread(BallMap.points(mine, .land))
                        GridRow {
                            Button { pick = pick == row.0 ? .all : row.0; if mode == .next { mode = .land }; ball = nil } label: {
                                Text(row.0.title).frame(minHeight: Style.touch).contentShape(Rectangle())
                            }
                            Text(tight.map { feet($0.feet) } ?? "too few").foregroundStyle(tight == nil ? .secondary : .primary)
                            Text(s.mph.map { "\(Int($0.rounded())) mph" } ?? "–")
                            Text(s.top?.mph.map { "\(Int($0.rounded())) mph" } ?? "–")
                        }
                        .font(Style.body).monospacedDigit()
                    }
                }
                Text("Spread is how far from the usual spot two out of three came down, with the left and right side measured apart. Smaller is tighter.")
                    .font(Style.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The court from above, the far end at the top.
private struct CourtCanvas: View {
    let map: BallMap
    let points: [BallMap.Point]
    let heat: CGImage?
    let paths: [[Spot2]]
    let rings: [BallMap.Ring]
    let dots: Bool
    let hollow: (MapBall) -> Bool
    let one: MapBall?
    let from: Spot2?
    let lanes: [Double]?
    let best: BallMap.Lane?
    let tap: (Spot2) -> Void

    private var ex: Double { map.rules.halfW + 4 }
    private var ey: Double { map.rules.halfL + (map.rules.sport == .tennis ? 7 : 5) }

    var body: some View {
        GeometryReader { geo in
            let k = geo.size.width / (2 * ex)
            Canvas { ctx, size in draw(&ctx, size, k) }
                .contentShape(Rectangle())
                .onTapGesture { p in tap(Spot2(p.x / k - ex, ey - p.y / k)) }
        }
        .aspectRatio(ex / ey, contentMode: .fit)
        .frame(maxHeight: 560)
        .background(Color(red: 0.05, green: 0.05, blue: 0.055), in: RoundedRectangle(cornerRadius: Style.radiusSmall))
        .clipShape(RoundedRectangle(cornerRadius: Style.radiusSmall))
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ k: Double) {
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: (x + ex) * k, y: (ey - y) * k) }
        func at(_ p: Spot2) -> CGPoint { at(p.x, p.y) }
        func line(_ P: [Spot2]) -> Path { var q = Path(); q.addLines(P.map { at($0) }); return q }
        func disc(_ c: CGPoint, _ r: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        func square(_ c: CGPoint, _ r: Double) -> Path { Path(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        let r = map.rules, s = r.sport

        ctx.fill(Path(CGRect(origin: at(-r.halfW, r.halfL), size: CGSize(width: 2 * r.halfW * k, height: 2 * r.halfL * k))),
                 with: .color(Color(red: 0.08, green: 0.063, blue: 0.047)))
        if let heat { ctx.draw(Image(decorative: heat, scale: 1).interpolation(.high), in: CGRect(origin: .zero, size: size)) }
        var lines = Path()
        for l in s.lines {
            lines.move(to: at(l.x0 - s.width / 2, l.y0 - s.depth / 2))
            lines.addLine(to: at(l.x1 - s.width / 2, l.y1 - s.depth / 2))
        }
        ctx.stroke(lines, with: .color(.white.opacity(0.5)), lineWidth: 1.2)
        ctx.stroke(line([Spot2(-r.halfW - 1, 0), Spot2(r.halfW + 1, 0)]), with: .color(.white.opacity(0.85)), lineWidth: 2)

        if one == nil {
            for p in paths { ctx.stroke(line(p), with: .color(.white.opacity(paths.count > 60 ? 0.12 : 0.25)), lineWidth: 1) }
            for g in rings {
                var c = ctx
                c.translateBy(x: at(g.at).x, y: at(g.at).y)
                c.rotate(by: .radians(-g.turn))
                c.stroke(Path(ellipseIn: CGRect(x: -g.rx * k, y: -g.ry * k, width: 2 * g.rx * k, height: 2 * g.ry * k)),
                         with: .color(.white), style: StrokeStyle(lineWidth: 1.6, dash: [5, 4]))
            }
        }
        if dots {
            let size = points.count > 120 ? 2.2 : 3.0
            for q in points {
                let c = disc(at(q.p), size), dim = one == nil ? 1.0 : 0.25
                if hollow(q.ball) { ctx.stroke(c, with: .color(.white.opacity(0.9 * dim)), lineWidth: 1.2) }
                else { ctx.fill(c, with: .color(.white.opacity(0.9 * dim))) }
            }
        }
        if let from {
            ctx.stroke(disc(at(from), 10), with: .color(.white), lineWidth: 1.6)
            ctx.fill(disc(at(from), 3.5), with: .color(.white))
            if let lanes { for l in BallMap.Lane.allCases {
                ctx.draw(Text("\(Int((lanes[l.rawValue] * 100).rounded()))%").font(.system(size: 15, weight: l == best ? .semibold : .regular)).foregroundColor(.white.opacity(l == best ? 1 : 0.7)),
                         at: at(Double(l.rawValue - 1) * r.halfW * 2 / 3, r.halfL + 2.5))
            } }
        }
        guard let b = one else { return }
        let mine = Color.white, theirs = Color.cyan
        func path(_ P: [Spot2], _ c: Color, _ dash: [CGFloat] = []) {
            guard P.count > 1 else { return }
            ctx.stroke(line(P), with: .color(.black.opacity(0.7)), lineWidth: 4.5)
            ctx.stroke(line(P), with: .color(c), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: dash))
        }
        path(b.path, mine)
        if b.aimed { path(b.ghost, mine, [2, 5]) }
        if let y = b.reply { path(y.path, theirs) }
        if let l = b.land {
            ctx.stroke(disc(at(l), max(5, b.margin * k)), with: .color(mine.opacity(0.7)), lineWidth: 1)
            ctx.fill(disc(at(l), 4.5), with: .color(mine))
        }
        if let f = b.from { ctx.fill(square(at(f), 4), with: .color(mine)) }
        if let f = b.reply?.at { ctx.fill(square(at(f), 4), with: .color(theirs)) }
        if let l = b.reply?.land { ctx.fill(disc(at(l), 4.5), with: .color(theirs)) }
    }
}
