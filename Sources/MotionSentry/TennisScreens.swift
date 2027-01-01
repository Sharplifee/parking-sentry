import SwiftUI

// What tennis mode looks like. Nothing in here touches the camera, so the
// "Ball check" workflow can photograph every screen in a simulator.

enum TennisStyle {
    static let ball = Color(red: 0.84, green: 0.96, blue: 0.25)
    static let court = LinearGradient(colors: [Color(red: 0.05, green: 0.16, blue: 0.17), Color(red: 0.02, green: 0.06, blue: 0.08)], startPoint: .top, endPoint: .bottom)
    static func clock(_ s: Double) -> String {
        let n = max(0, Int(s))
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
    }
}

/// The one button a screen is about.
struct TennisButton: View {
    let title: String
    var icon: String?
    var quiet = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { TennisLabel(title: title, icon: icon, quiet: quiet) }.buttonStyle(.plain)
    }
}
struct TennisLabel: View {
    let title: String
    var icon: String?
    var quiet = false
    var body: some View {
        HStack(spacing: 8) {
            if let icon { Image(systemName: icon).font(.system(size: 16, weight: .medium)) }
            Text(title).font(.system(size: 17, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity).frame(height: 54)
        .foregroundStyle(quiet ? .white : .black)
        .background(quiet ? AnyShapeStyle(.white.opacity(0.12)) : AnyShapeStyle(TennisStyle.ball), in: Capsule())
        .contentShape(Capsule())
    }
}

// MARK: - Choosing

struct TennisHome: View {
    var setupDone: Bool
    var halfDone = false
    var watching = false
    var clips = 0
    var warning: String?
    let close: () -> Void
    let practice: () -> Void
    let match: () -> Void
    let practiceMenu: () -> Void
    let openClips: () -> Void

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    SentryToolButton(icon: "xmark", label: "Leave tennis", action: close)
                    Spacer()
                    if clips > 0 { SentryToolButton(icon: "film", label: "Tennis clips", badge: clips, action: openClips) }
                }
                Text("Tennis").font(.system(size: 40, weight: .semibold)).padding(.top, wide ? 6 : 26)
                Text("Pick one. Everything else sets itself.").font(.system(size: 17)).foregroundStyle(.white.opacity(0.6)).padding(.top, 4)
                let cards = Group {
                    card("Practice", setupDone ? "Hit against a wall" : halfDone ? "Setup picks up where it stopped" : "Starts with a 5-minute setup, just once",
                         "figure.tennis", main: true, menu: setupDone ? practiceMenu : nil, practice)
                    card("Match", "Play on a court", "tennisball", main: false, menu: nil, match)
                }
                if wide { HStack(spacing: 14) { cards }.padding(.top, 18) } else { VStack(spacing: 14) { cards }.padding(.top, 28) }
                Spacer(minLength: 12)
                if watching {
                    Label("Security watching pauses while you play and starts again when you leave.", systemImage: "shield")
                        .font(.system(size: 14)).foregroundStyle(.white.opacity(0.6))
                }
            }
            .padding(20)
        }
        .foregroundStyle(.white)
        .background(TennisStyle.court.ignoresSafeArea())
    }

    private func card(_ title: String, _ says: String, _ icon: String, main: Bool, menu: (() -> Void)?, _ go: @escaping () -> Void) -> some View {
        Button(action: go) {
            HStack(spacing: 18) {
                Image(systemName: icon).font(.system(size: 40, weight: .regular)).frame(width: 58)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 26, weight: .semibold))
                    Text(says).font(.system(size: 15)).opacity(0.7).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: menu == nil ? 0 : 44)
            }
            .padding(22).frame(maxWidth: .infinity, minHeight: 128)
            .foregroundStyle(main ? .black : .white)
            .background(main ? AnyShapeStyle(TennisStyle.ball) : AnyShapeStyle(.white.opacity(0.1)), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if let menu {
                Button(action: menu) {
                    Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).foregroundStyle(.black.opacity(0.7))
                        .frame(width: 52, height: 64).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.trailing, 10).accessibilityLabel("Practice menu")
            }
        }
    }
}

// MARK: - Height

struct HeightPicker: View {
    @State var inches: Int
    var button = "Next"
    let done: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("How tall are you?").font(.system(size: 30, weight: .semibold))
            Text("This is how distances get measured. You're only asked once.")
                .font(.system(size: 16)).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center).padding(.top, 8)
            HStack(spacing: 0) {
                Picker("Feet", selection: Binding(get: { inches / 12 }, set: { inches = clamp($0 * 12 + inches % 12) })) {
                    ForEach(3...7, id: \.self) { Text("\($0) ft").tag($0) }
                }
                Picker("Inches", selection: Binding(get: { inches % 12 }, set: { inches = clamp(inches / 12 * 12 + $0) })) {
                    ForEach(0...11, id: \.self) { Text("\($0) in").tag($0) }
                }
            }
            .pickerStyle(.wheel).frame(maxWidth: 320).frame(height: 170)
            TennisButton(title: button) { done(inches) }.frame(maxWidth: 340).padding(.top, 8)
        }
    }
    private func clamp(_ i: Int) -> Int { min(PlayerHeight.range.upperBound, max(PlayerHeight.range.lowerBound, i)) }
}

// MARK: - Where the phone goes

/// The scene from above: the wall, you, the ball's path and the phone with what it sees.
struct PlacementPicture: View {
    let angle: SetupAngle
    var tape = false

    var body: some View {
        Canvas { c, size in
            let w = size.width, h = size.height
            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * w, y: y * h) }
            let you = at(0.44, 0.56), phone = angle == .behind ? at(0.74, 0.88) : at(0.80, 0.24)
            // What the phone sees.
            var view = Path()
            view.move(to: phone)
            if angle == .behind { view.addLine(to: at(0.05, 0.47)); view.addLine(to: at(0.05, 0.13)); view.addLine(to: at(0.92, 0.13)) }
            else { view.addLine(to: at(0.02, 0.52)); view.addLine(to: at(0.42, 1.0)) }
            view.closeSubpath()
            c.fill(view, with: .linearGradient(Gradient(colors: [TennisStyle.ball.opacity(0.34), TennisStyle.ball.opacity(0.04)]),
                                               startPoint: phone, endPoint: angle == .behind ? at(0.5, 0.13) : at(0.2, 0.8)))
            // The wall.
            c.fill(Path(roundedRect: CGRect(x: w * 0.05, y: h * 0.06, width: w * 0.9, height: h * 0.065), cornerRadius: 4), with: .color(Color(red: 0.80, green: 0.47, blue: 0.36)))
            if tape { c.fill(Path(CGRect(x: w * 0.05, y: h * 0.113, width: w * 0.9, height: max(3, h * 0.014))), with: .color(.white)) }
            c.draw(Text("Wall").font(.system(size: 13, weight: .medium)).foregroundColor(.white.opacity(0.75)), at: at(0.5, 0.18))
            // The ball, there and back.
            var ball = Path()
            ball.move(to: CGPoint(x: you.x - w * 0.02, y: you.y - h * 0.11))
            ball.addQuadCurve(to: at(0.34, 0.14), control: at(0.36, 0.34))
            c.stroke(ball, with: .color(.white.opacity(0.7)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 7]))
            c.fill(Path(ellipseIn: CGRect(x: w * 0.34 - 6, y: h * 0.27, width: 12, height: 12)), with: .color(TennisStyle.ball))
        }
        .overlay {
            GeometryReader { g in
                let w = g.size.width, h = g.size.height
                VStack(spacing: 2) {
                    Image(systemName: "figure.tennis").font(.system(size: h * 0.16))
                    Text("You").font(.system(size: 14, weight: .semibold))
                }
                .position(x: w * 0.44, y: h * 0.59)
                let phone = angle == .behind ? CGPoint(x: 0.74, y: 0.88) : CGPoint(x: 0.80, y: 0.26)
                HStack(spacing: 7) {
                    Image(systemName: "iphone.landscape").font(.system(size: 21, weight: .medium))
                    Text("Phone").font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.black).padding(.horizontal, 13).padding(.vertical, 8)
                .background(TennisStyle.ball, in: Capsule())
                .position(x: w * phone.x, y: h * phone.y)
            }
        }
        .foregroundStyle(.white)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityLabel(SetupScript.placing(angle))
    }
}

// MARK: - The guided setup

/// Everything the setup screen shows, in one place.
struct SetupLook {
    var stage: SetupScript.Stage
    var angle = SetupAngle.behind
    var paused = false
    var fix: FramingFix?
    var counted = 5
    var elapsed = 0.0
    var canStartAnyway = false
    var height: Int?
    var warning: String?
    var clips: [TennisClip] = []
    var saving = false
}

struct SetupView<Camera: View>: View {
    let look: SetupLook
    @Binding var tape: Bool
    let press: (SetupScript.Event) -> Void
    let heightDone: (Int) -> Void
    let leave: () -> Void
    let hit: () -> Void
    let clearWarning: () -> Void
    @ViewBuilder let camera: Camera

    private var showsCamera: Bool { [.check, .count, .record].contains(look.stage) }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height, big = min(geo.size.width, geo.size.height)
            ZStack {
                TennisStyle.court.ignoresSafeArea()
                // Kept alive underneath, so the picture is there the moment it's needed.
                camera.ignoresSafeArea().opacity(showsCamera ? 1 : 0)
                if showsCamera {
                    LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.1), .black.opacity(0.1), .black.opacity(0.65)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                }
                VStack(spacing: 12) {
                    top
                    if let w = look.warning { TennisWarning(text: w, close: clearWarning) }
                    middle(wide, big).frame(maxWidth: .infinity, maxHeight: .infinity)
                    if look.stage != .done, look.stage != .height { bottom(wide) }
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                if showsCamera, !look.paused { frame }
            }
        }
        .foregroundStyle(.white)
    }

    private var top: some View {
        HStack {
            SentryToolButton(icon: "xmark", label: "Leave setup", action: leave)
            Spacer()
            if look.stage != .height, look.stage != .done {
                Text("Clip \(look.angle.number) of 2 · \(look.angle.title)").font(.system(size: 16, weight: .medium))
                    .padding(.horizontal, 14).padding(.vertical, 9).sentryGlass(Capsule())
            }
            Spacer()
            if look.stage == .height {
                Button("Skip") { press(.skip) }.font(.system(size: 16, weight: .medium)).frame(width: 60, height: 46)
            } else { Color.clear.frame(width: 46, height: 46) }
        }
    }

    /// Corners around the picture, green when it's ready to film.
    private var frame: some View {
        let good = look.stage != .check || look.fix == nil
        return RoundedRectangle(cornerRadius: 34, style: .continuous)
            .strokeBorder(look.stage == .record ? Color.red : good ? .green : .white.opacity(0.35), lineWidth: look.stage == .check && !good ? 3 : 7)
            .ignoresSafeArea().allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.25), value: good)
    }

    @ViewBuilder private func middle(_ wide: Bool, _ big: CGFloat) -> some View {
        if look.paused {
            VStack(spacing: 10) {
                Image(systemName: "pause.fill").font(.system(size: big * 0.14))
                Text("Paused").font(.system(size: big * 0.13, weight: .semibold))
                if look.elapsed > 0 { Text("\(TennisStyle.clock(look.elapsed)) is saved").font(.system(size: 18)).foregroundStyle(.white.opacity(0.7)) }
            }
        } else {
            switch look.stage {
            case .height:
                HeightPicker(inches: look.height ?? 70, done: heightDone)
            case .place:
                place(wide)
            case .check:
                VStack(spacing: big * 0.02) {
                    Image(systemName: look.fix?.icon ?? "checkmark").font(.system(size: big * 0.22, weight: .semibold))
                        .foregroundStyle(look.fix == nil ? .green : .white)
                    huge(look.fix?.title ?? "Hold it there", big * 0.19)
                }
                .shadow(color: .black.opacity(0.6), radius: 14)
            case .count:
                huge("\(look.counted)", big * 0.62).monospacedDigit()
            case .record:
                VStack(spacing: 0) {
                    huge(TennisStyle.clock(ceil(SetupScript.clipSeconds - look.elapsed)), big * 0.40).monospacedDigit()
                    Label("Filming. Keep hitting.", systemImage: "record.circle").font(.system(size: big * 0.06, weight: .medium)).foregroundStyle(.white)
                }
            case .done:
                done(wide)
            }
        }
    }

    private func huge(_ s: String, _ size: CGFloat) -> some View {
        Text(s).font(.system(size: size, weight: .bold)).lineLimit(2).minimumScaleFactor(0.4).multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.6), radius: 14)
    }

    private func place(_ wide: Bool) -> some View {
        let words = VStack(alignment: wide ? .leading : .center, spacing: 12) {
            Text(look.angle == .behind ? "Put the phone behind you" : "Put the phone by the wall").font(.system(size: 28, weight: .semibold))
                .multilineTextAlignment(wide ? .leading : .center)
            Text(SetupScript.placing(look.angle)).font(.system(size: 18)).foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(wide ? .leading : .center).fixedSize(horizontal: false, vertical: true)
            if look.angle == .behind {
                Button { tape.toggle() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tape ? "checkmark.circle.fill" : "circle").font(.system(size: 21)).foregroundStyle(tape ? TennisStyle.ball : .white.opacity(0.6))
                        Text("Optional: put tape on the wall at 3 feet").font(.system(size: 15))
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        let picture = PlacementPicture(angle: look.angle, tape: tape && look.angle == .behind)
        return Group {
            if wide { HStack(spacing: 24) { picture.aspectRatio(1.35, contentMode: .fit); words.frame(maxWidth: .infinity, alignment: .leading) } }
            else { VStack(spacing: 20) { picture.aspectRatio(1, contentMode: .fit).frame(maxWidth: 440); words } }
        }
    }

    private func bottom(_ wide: Bool) -> some View {
        VStack(spacing: 10) {
            if look.canStartAnyway, !look.paused {
                TennisButton(title: "Start Anyway", icon: "record.circle") { press(.startAnyway) }.frame(maxWidth: 420)
            }
            HStack(spacing: 10) {
                small(look.paused ? "Resume" : "Pause", look.paused ? "play.fill" : "pause.fill", main: look.paused) { press(look.paused ? .resume : .pause) }
                small("Redo This Clip", "arrow.counterclockwise", snug: true) { press(.redo) }
                small("Skip", "forward.end.fill") { press(.skip) }
            }
            .frame(maxWidth: 560)
        }
    }

    private func small(_ title: String, _ icon: String, main: Bool = false, snug: Bool = false, _ go: @escaping () -> Void) -> some View {
        Button(action: go) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                Text(title).font(.system(size: 15, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .padding(.horizontal, snug ? 15 : 6).fixedSize(horizontal: snug, vertical: false).frame(maxWidth: .infinity).frame(height: 50)
            .foregroundStyle(main ? .black : .white)
            .background(main ? AnyShapeStyle(TennisStyle.ball) : AnyShapeStyle(.black.opacity(0.45)), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(main ? 0 : 0.18), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func done(_ wide: Bool) -> some View {
        let head = VStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 58)).foregroundStyle(TennisStyle.ball)
            Text("Setup done").font(.system(size: 34, weight: .semibold))
            Text(look.saving ? "Saving your clips…" : look.clips.isEmpty ? "No clips were kept." : look.clips.allSatisfy(\.inCameraRoll) ? "Saved here and in your camera roll." : "Saved here. Camera roll access is off.")
                .font(.system(size: 16)).foregroundStyle(.white.opacity(0.65))
        }
        let rest = VStack(spacing: 12) {
            ForEach(look.clips) { c in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.title).font(.system(size: 17, weight: .medium))
                        Text("\(TennisClip.day.string(from: c.date)) · \(PlayerHeight.text(c.heightInches))").font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Spacer()
                    Text(TennisStyle.clock(c.seconds.rounded())).font(.system(size: 16)).monospacedDigit().foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 18).padding(.vertical, 12).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            TennisButton(title: "Start hitting", icon: "figure.tennis", action: hit).padding(.top, 6)
            if !look.clips.isEmpty, !look.saving {
                ShareLink(items: look.clips.flatMap(\.urls)) { TennisLabel(title: look.clips.count > 1 ? "Share both clips" : "Share the clip", icon: "square.and.arrow.up", quiet: true) }.buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 440)
        return Group {
            if wide { HStack(spacing: 34) { head.frame(maxWidth: 300); rest } } else { VStack(spacing: 30) { head; rest } }
        }
    }
}

struct TennisWarning: View {
    let text: String
    let close: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 4)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: 560)
    }
}
