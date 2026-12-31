import SwiftUI

/// Rallies rebuilt in 3D: the ball's real arc, height and all, on a court you can
/// turn. One rally at a time, or every ball at once.
struct Rally3DView: View {
    let sport: CourtSport
    let rallies: [[BallShot]]
    /// Opens on this ball, when one was picked on the map.
    let start: UUID?
    var words: [String] = []

    @StateObject private var court = Court3D()
    @State private var every = false
    /// Nil follows the newest rally.
    @State private var chosen: Int?

    private var usable: [[BallShot]] { rallies.filter { $0.contains { $0.arc != nil } } }

    var body: some View {
        let R = usable
        VStack(spacing: 0) {
            if R.isEmpty { none } else {
                ZStack(alignment: .topLeading) {
                    Court3DStage(court: court)
                        .accessibilityLabel("The court in 3D. Drag to turn it, pinch to zoom.")
                    headline(R).padding(16)
                }
                controls(R)
            }
        }
        .onAppear { open(R) }
        .onDisappear { court.stop() }
        .onChange(of: rallies.count) { _, _ in
            // A new rally just finished: fly it, unless an older one is being studied.
            if chosen == nil || every { load(usable) }
        }
        .onChange(of: sport) { _, _ in chosen = nil; load(usable) }
    }

    private var none: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "rotate.3d").font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
            Text("Nothing to fly yet").font(Style.title)
            Text(rallies.isEmpty ? "Play a rally with the whole court in view and it shows up here."
                                 : "Balls recorded before this update were saved without their height. The next rally shows up here.")
                .font(Style.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer(); Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    // MARK: Loading

    private func open(_ R: [[BallShot]]) {
        if words.contains("every") { every = true }
        if let start, let k = R.firstIndex(where: { $0.contains { $0.id == start } }) { chosen = k }
        load(R, shot: chosen.flatMap { k in R[k].firstIndex { $0.id == start } } ?? 0)
        for l in Court3D.Look.allCases where words.contains(l.rawValue.lowercased()) { court.aim(l, animated: false) }
        if words.contains("freeze"), let p = court.replay { court.pause(); court.seek(p.starts[min(2, p.starts.count - 1)] + 0.55) }
        EventLog.action("sport.3d.open", ["sport": sport.rawValue, "rallies": R.count])
    }
    private func load(_ R: [[BallShot]], shot: Int = 0) {
        guard !R.isEmpty else { court.pause(); return }
        court.build(sport)
        if every {
            let S = Array(R.joined().filter { $0.arc != nil }.suffix(120)), map = BallMap(sport)
            let F = map.field(BallMap.points(BallMap.balls(R), .land))
            court.show(every: S, floor: HeatRamp.picture(F, far: true),
                       size: CGSize(width: Double(F.cols) * F.step, height: Double(F.rows) * F.step), speeds: range(S))
        } else if let p = RallyReplay(R[min(chosen ?? R.count - 1, R.count - 1)]) { court.show(p, from: shot) }
    }
    private func range(_ S: [BallShot]) -> ClosedRange<Double> {
        let a = S.compactMap(\.mph).sorted()
        guard let lo = a.first, let hi = a.last, hi > lo else { return 0...60 }
        return a[a.count / 20]...max(a[a.count / 20] + 5, a[a.count * 19 / 20])
    }

    // MARK: Words over the picture

    @ViewBuilder
    private func headline(_ R: [[BallShot]]) -> some View {
        if every {
            let S = R.joined().filter { $0.arc != nil }, v = range(Array(S.suffix(120)))
            VStack(alignment: .leading, spacing: 4) {
                Text("Last \(min(120, S.count)) balls").font(.system(size: 28, weight: .medium))
                Text("Every hitter at this end. Glow is where they landed.").font(Style.caption).foregroundStyle(.white.opacity(0.7))
                HStack(spacing: 6) {
                    Text("\(Int(v.lowerBound)) mph"); Capsule().fill(HeatRamp.bar).frame(width: 90, height: 6); Text("\(Int(v.upperBound)) mph")
                }
                .font(Style.footnote).foregroundStyle(.white.opacity(0.7)).padding(.top, 2)
            }
            .allowsHitTesting(false)
        } else if let p = court.replay, p.shots.indices.contains(court.current) {
            let s = p.shots[court.current], rules = BallRules.of(sport)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(Color(uiColor: s.near ? Court3D.near : Court3D.far)).frame(width: 10, height: 10)
                    Text(s.kind.title).font(Style.title)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(s.mph.map { "\(Int($0.rounded()))" } ?? "–").font(.system(size: 40, weight: .medium)).monospacedDigit()
                    if s.mph != nil { Text("mph").font(Style.body).foregroundStyle(.white.opacity(0.7)) }
                }
                Group {
                    if let g = s.netGap(rules) { Text(g > 0.05 ? "\(feet(g)) over the net" : "Touched the net") }
                    if let top = s.peak { Text("\(feet(top)) at its highest") }
                    if let l = s.land { Text((s.aimed ? "Would have landed " : "Landed ") + BallMap(sport).place(l)) }
                    if s.arc == nil { Text("This ball wasn't seen well enough to rebuild") }
                }
                .font(Style.body).foregroundStyle(.white.opacity(0.85))
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        }
    }
    private func feet(_ v: Double) -> String { v < 10 ? String(format: "%.1f ft", v) : "\(Int(v.rounded())) ft" }

    // MARK: Controls

    private func controls(_ R: [[BallShot]]) -> some View {
        let k = min(chosen ?? R.count - 1, R.count - 1)
        return VStack(spacing: 12) {
            if !every, let p = court.replay {
                HStack(spacing: 12) {
                    Button { court.toggle() } label: {
                        Image(systemName: court.playing ? "pause.fill" : "play.fill").font(.system(size: 18))
                            .frame(width: 48, height: 48).background(Color.secondary.opacity(0.2), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(court.playing ? "Pause" : "Play")
                    Slider(value: Binding(get: { court.time }, set: { court.pause(); court.seek($0) }), in: 0...max(0.1, p.length))
                        .tint(.orange)
                        .accessibilityLabel("Moment in the rally")
                    chip("Slow", court.slow) { court.slow.toggle() }
                }
                ScrollViewReader { scroll in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(p.shots.indices, id: \.self) { i in
                                chip("\(p.shots[i].number) \(p.shots[i].kind.title)", i == court.current) { court.go(to: i) }.id(i)
                            }
                        }
                    }
                    .onChange(of: court.current) { _, i in withAnimation { scroll.scrollTo(i, anchor: .center) } }
                }
            }
            Picker("View from", selection: Binding(get: { court.look }, set: { court.aim($0) })) {
                ForEach(Court3D.Look.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 8) {
                if every { Spacer() } else {
                    arrow("chevron.left", "Earlier rally", k > 0) { chosen = k - 1; load(R) }
                    Text("Rally \(k + 1) of \(R.count)").font(Style.body).monospacedDigit().frame(maxWidth: .infinity)
                    arrow("chevron.right", "Later rally", k < R.count - 1) { chosen = k + 1 == R.count - 1 ? nil : k + 1; load(R) }
                }
                chip("Every ball", every) { every.toggle(); load(R) }
            }
        }
        .padding(16)
    }
    private func arrow(_ icon: String, _ label: String, _ on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: icon).frame(width: Style.touch, height: Style.touch).contentShape(Rectangle()) }
            .disabled(!on).accessibilityLabel(label)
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
}
