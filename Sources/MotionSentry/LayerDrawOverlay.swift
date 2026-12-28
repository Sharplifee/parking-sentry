import SwiftUI

/// Drawing zones, counting lines and redaction boxes directly on the feed.
///
/// All three go through one overlay because they are the same gesture with a
/// different destination, and because only one can sensibly be active at a time.
enum DrawMode: String, Identifiable {
    case zone, line, redaction
    /// A window for Window watch to look through.
    case window
    /// Marking the four corners of a tennis court. Taps rather than a drag, so
    /// it takes over the overlay entirely instead of sharing the gesture.
    case court
    var id: String { rawValue }

    var prompt: String {
        switch self {
        case .zone:      return "Drag a box over the area to watch"
        case .line:      return "Drag across the line people will cross"
        case .redaction: return "Drag a box over anything that must never be recorded"
        case .window:    return "Drag a box over a window to look through"
        case .court:     return "Tap the four corners of the court"
        }
    }

    var tint: Color {
        switch self {
        case .zone:      return .cyan
        case .line:      return .yellow
        case .redaction: return .red
        case .window:    return .mint
        case .court:     return .green
        }
    }
}

struct LayerDrawOverlay: View {
    @EnvironmentObject var engine: DetectionEngine
    @EnvironmentObject var settings: Settings
    @ObservedObject var geometry = LayerGeometry.shared
    @Binding var mode: DrawMode?

    @State private var start: CGPoint?
    @State private var current: CGPoint?

    var body: some View {
        if mode == .court {
            CourtMarkingOverlay(mode: $mode).environmentObject(engine)
        } else {
            dragBody
        }
    }

    private var dragBody: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.25)

                // What already exists, so a second zone is not drawn on top of the
                // first by accident.
                ForEach(geometry.zones) { zone in
                    let r = screenRect(zone.rect, geo.size)
                    Rectangle().strokeBorder(.cyan.opacity(0.6), lineWidth: 1.5)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
                ForEach(settings.windowRegions.indices, id: \.self) { i in
                    let r = screenRect(settings.windowRegions[i], geo.size)
                    Rectangle().strokeBorder(.mint.opacity(0.7), lineWidth: 1.5)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
                ForEach(settings.redactionRegions.indices, id: \.self) { i in
                    let r = screenRect(settings.redactionRegions[i], geo.size)
                    Rectangle().fill(.red.opacity(0.35))
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }

                if let live = dragRect {
                    if mode == .line, let s = start, let c = current {
                        Path { p in p.move(to: s); p.addLine(to: c) }
                            .stroke(DrawMode.line.tint, lineWidth: 3)
                    } else {
                        Rectangle()
                            .strokeBorder(mode?.tint ?? .white, lineWidth: 2)
                            .frame(width: live.width, height: live.height)
                            .offset(x: live.minX, y: live.minY)
                    }
                }

                VStack {
                    Text(mode?.prompt ?? "")
                        .font(Style.caption)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.7), in: Capsule())
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Done") { mode = nil }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 44)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { v in
                        if start == nil { start = v.startLocation }
                        current = v.location
                    }
                    .onEnded { v in
                        let s = start ?? v.startLocation
                        defer { start = nil; current = nil }
                        commit(from: s, to: v.location, in: geo.size)
                    }
            )
        }
        .ignoresSafeArea()
    }

    private var dragRect: CGRect? {
        guard let s = start, let c = current else { return nil }
        return CGRect(x: min(s.x, c.x), y: min(s.y, c.y),
                      width: abs(c.x - s.x), height: abs(c.y - s.y))
    }

    /// Screen point to normalized bottom-left, through the preview layer so the
    /// shape lands on the pixels the layers actually read.
    private func normalized(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        if let video = engine.layerRect(fromVisionRect: CGRect(x: 0, y: 0, width: 1, height: 1)),
           video.width > 1, video.height > 1 {
            return CGPoint(x: (p.x - video.minX) / video.width,
                           y: 1 - (p.y - video.minY) / video.height)
        }
        return CGPoint(x: p.x / size.width, y: 1 - p.y / size.height)
    }

    private func screenRect(_ r: CGRect, _ size: CGSize) -> CGRect {
        if let mapped = engine.layerRect(fromVisionRect: r), mapped.width > 1 { return mapped }
        return CGRect(x: r.minX * size.width, y: (1 - r.maxY) * size.height,
                      width: r.width * size.width, height: r.height * size.height)
    }

    private func commit(from a: CGPoint, to b: CGPoint, in size: CGSize) {
        let na = normalized(a, size), nb = normalized(b, size)
        switch mode {
        case .line:
            guard hypot(b.x - a.x, b.y - a.y) > 30 else { return }
            geometry.addLine(from: na, to: nb)
            geometry.refreshCaches()
        case .zone:
            let rect = rectBetween(na, nb)
            guard rect.width > 0.04, rect.height > 0.04 else { return }
            geometry.addZone(rect)
            geometry.refreshCaches()
        case .redaction:
            let rect = rectBetween(na, nb)
            guard rect.width > 0.02, rect.height > 0.02 else { return }
            settings.redactionRegions.append(rect)
            EventLog.action("layer.redaction.add", ["count": settings.redactionRegions.count])
        case .window:
            let rect = rectBetween(na, nb)
            guard rect.width > 0.03, rect.height > 0.03 else { return }
            settings.windowRegions.append(rect)
            if !LayerRegistry.shared.isActive("window.watch") {
                LayerRegistry.shared.setActive("window.watch", true)
            }
            EventLog.action("layer.window.add", ["count": settings.windowRegions.count])
        case .court, .none:
            // Taps, handled by its own overlay.
            break
        }
        mode = nil
    }

    /// Clipped to the frame by intersection. Clamping the origin and the size
    /// separately, as this did, lets a drag that ends off the edge of the screen
    /// produce a rect whose far edge sits past 1.0 — a zone partly outside the
    /// picture it is supposed to describe.
    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(b.x - a.x), height: abs(b.y - a.y))
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

// MARK: - Marking the court

/// Four taps that turn the picture into a measured surface.
///
/// The taps are named by what they are on the court — an end of the baseline, an
/// end of the net — rather than by where they fall on the screen, because the
/// whole point is to tell the app which physical rectangle it is looking at. An
/// iPad standing at the side of the court sees that rectangle rotated almost
/// ninety degrees from how one in the corner sees it, and "top left" would mean
/// something different in each. Going round the real rectangle in order means
/// the same four taps work from anywhere.
struct CourtMarkingOverlay: View {
    @EnvironmentObject var engine: DetectionEngine
    @ObservedObject private var court = TennisCourt.shared
    @Binding var mode: DrawMode?

    @State private var taps: [CGPoint] = []
    @State private var extent: TennisCourt.Extent = .halfSingles
    @State private var placement: TennisCourt.Placement = .sideOn
    @State private var problem: String?

    private var isHalf: Bool {
        extent == .halfSingles || extent == .halfDoubles
    }

    private var steps: [String] {
        let farName = isHalf ? "net" : "far baseline"
        return ["Tap the LEFT end of the baseline nearest you",
                "Tap the RIGHT end of that same baseline",
                "Tap the RIGHT end of the \(farName)",
                "Tap the LEFT end of the \(farName)"]
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.2)

                // The quad so far, with the corners numbered in tap order.
                if taps.count > 1 {
                    Path { p in
                        p.move(to: taps[0])
                        for t in taps.dropFirst() { p.addLine(to: t) }
                        if taps.count == 4 { p.closeSubpath() }
                    }
                    .stroke(.green.opacity(0.9), lineWidth: 2)
                }
                ForEach(taps.indices, id: \.self) { i in
                    ZStack {
                        Circle().fill(.green).frame(width: 22, height: 22)
                        Text("\(i + 1)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.black)
                    }
                    .position(taps[i])
                }

                VStack(spacing: 12) {
                    VStack(spacing: 8) {
                        Text(taps.count < 4 ? steps[taps.count] : "Four corners marked")
                            .font(Style.headline)
                            .multilineTextAlignment(.center)
                        if let problem {
                            Text(problem)
                                .font(Style.caption)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.center)
                        } else {
                            Text(placement.hint)
                                .font(Style.caption)
                                .foregroundStyle(.white.opacity(0.7))
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))

                    Spacer()

                    VStack(spacing: 10) {
                        Picker("Where the iPad is", selection: $placement) {
                            ForEach(TennisCourt.Placement.allCases) { p in
                                Text(p == .sideOn ? "At the side" : "In a corner").tag(p)
                            }
                        }
                        .pickerStyle(.segmented)

                        Picker("How much is in shot", selection: $extent) {
                            ForEach(TennisCourt.Extent.allCases) { e in
                                Text(e.label).tag(e)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.white)

                        HStack(spacing: 10) {
                            Button("Cancel") { mode = nil }
                                .buttonStyle(.bordered)
                            Button("Undo") { if !taps.isEmpty { taps.removeLast(); problem = nil } }
                                .buttonStyle(.bordered)
                                .disabled(taps.isEmpty)
                            Button("Save court") { save(geo.size) }
                                .buttonStyle(.borderedProminent)
                                .disabled(taps.count != 4)
                        }
                    }
                    .padding(14)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                }
                .padding(.horizontal, 16)
                .padding(.top, 60)
                .padding(.bottom, 40)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .contentShape(Rectangle())
            // A tap anywhere that is not a control marks the next corner.
            .onTapGesture { location in
                guard taps.count < 4 else { return }
                problem = nil
                taps.append(location)
            }
        }
        .ignoresSafeArea()
    }

    private func save(_ size: CGSize) {
        let corners = taps.map { normalized($0, size) }
        // Solve before storing. A set of taps that cannot produce a usable
        // transform has to be rejected here, with the reason on screen, rather
        // than saved and left to make every speed in the app quietly wrong.
        let w = extent.widthFeet, d = extent.depthFeet
        let target = [CGPoint(x: 0, y: 0), CGPoint(x: w, y: 0),
                      CGPoint(x: w, y: d), CGPoint(x: 0, y: d)]
        guard TennisCourt.solveHomography(from: corners, to: target) != nil else {
            problem = "Those four points do not make a court. Check they go round the rectangle in order and that none of them are on top of each other."
            return
        }
        court.mark(corners: corners, extent: extent, placement: placement)
        mode = nil
    }

    /// Screen point to normalised bottom-left, through the preview mapping so
    /// the corners land on the pixels the layers read.
    private func normalized(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        if let video = engine.layerRect(fromVisionRect: CGRect(x: 0, y: 0, width: 1, height: 1)),
           video.width > 1, video.height > 1 {
            return CGPoint(x: (p.x - video.minX) / video.width,
                           y: 1 - (p.y - video.minY) / video.height)
        }
        return CGPoint(x: p.x / size.width, y: 1 - p.y / size.height)
    }
}
