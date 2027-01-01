import AVFoundation
import SwiftUI

// Stand-ins for the parts of the app the map screen talks to.
enum EventLog {
    static func action(_ n: String, _ p: [String: Any] = [:]) { print(n, p) }
    static func error(_ e: Error, name: String? = nil, _ p: [String: Any] = [:]) { print(name ?? "", e) }
}
final class SportCourt: ObservableObject {
    static let shared = SportCourt()
    @Published var playing: CourtSport? = ProcessInfo.processInfo.arguments.contains("tennis") ? .tennis : .pickleball
}

@main struct Check: App {
    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for s in CourtSport.allCases {
            let to = base.appendingPathComponent("balls-\(s.rawValue).json")
            try? FileManager.default.removeItem(at: to)
            if !ProcessInfo.processInfo.arguments.contains("empty"), let from = Bundle.main.url(forResource: "balls-\(s.rawValue)", withExtension: "json") { try? FileManager.default.copyItem(at: from, to: to) }
        }
    }
    var body: some Scene { WindowGroup {
        let words = ProcessInfo.processInfo.arguments
        if words.contains("voice") { VoiceCheck() }
        else
        if let i = words.firstIndex(of: "setup") {
            GeometryReader { g in
                let land = words.contains("land")
                SetupPicture(words: Array(words[(i + 1)...]))
                    .frame(width: land ? g.size.height : g.size.width, height: land ? g.size.width : g.size.height)
                    .rotationEffect(.degrees(land ? 90 : 0)).position(x: g.size.width / 2, y: g.size.height / 2)
            }.preferredColorScheme(.dark)
        }
        else { BallMapView(start: words).preferredColorScheme(.dark) }
    } }
}

// The setup screens, with a drawn stand-in for the camera's picture.
struct TennisCamera { struct Chosen: Codable, Equatable { var fps = 60.0; var words = "1080p at 60, 1x lens, shutter 1/1000" } }
struct TennisClip: Identifiable {
    var id = UUID(), angle: SetupAngle?, date = Date(), heightInches: Int? = 73, seconds = 120.0, inCameraRoll = true
    var title: String { angle!.title }
    var urls: [URL] { [URL(fileURLWithPath: "/tmp/\(title).mov")] }
    static let day = { let d = DateFormatter(); d.dateFormat = "MMM d yyyy, h:mm a"; return d }()
}
struct SetupPicture: View {
    let words: [String]
    @State private var tape = true
    var body: some View {
        let has = { (w: String) in words.contains(w) }, a: SetupAngle = has("facing") ? .facing : .behind
        if has("home") { TennisHome(setupDone: has("ready"), watching: true, clips: has("ready") ? 2 : 0, close: {}, practice: {}, match: {}, practiceMenu: {}, openClips: {}) }
        else {
            SetupView(look: look(a, has), tape: $tape, press: { _ in }, heightDone: { _ in }, leave: {}, hit: {}, clearWarning: {}) {
                ZStack { LinearGradient(colors: [.cyan.opacity(0.5), .green.opacity(0.35), .teal.opacity(0.4)], startPoint: .top, endPoint: .bottom); Image(systemName: "figure.tennis").font(.system(size: 130)).foregroundStyle(.black.opacity(0.5)) }
            }
        }
    }
    private func look(_ a: SetupAngle, _ has: (String) -> Bool) -> SetupLook {
        var l = SetupLook(stage: .place, angle: a)
        for s in ["height", "place", "check", "count", "record", "done"] where has(s) { l.stage = SetupScript.Stage(rawValue: s)! }
        if has("fix") { l.fix = .tiltUp }; if has("stuck") { l.fix = .straighten; l.canStartAnyway = true }
        l.paused = has("paused"); l.counted = 3; if l.stage == .record { l.elapsed = 47 }
        if has("warn") { l.warning = "The battery is at 9 percent. Plug in if you can." }
        if l.stage == .done { l.clips = [TennisClip(angle: .behind), TennisClip(angle: .facing)] }
        return l
    }
}

/// Says the real lines and reports whether the loud version was the one played.
struct VoiceCheck: View {
    @StateObject private var voice = CoachVoice()
    var body: some View {
        HiddenVolume().task {
            try? AVAudioSession.sharedInstance().setCategory(.playback); try? AVAudioSession.sharedInstance().setActive(true)
            let t0 = Date(); var lines = 0
            voice.onSpeak = { lines += 1; print("VOICE \(String(format: "%.2f", Date().timeIntervalSince(t0))) \($0)") }
            voice.prepare(["3", "2", "1"])
            voice.say(SetupScript.placing(.behind)); voice.say("3"); voice.say("2"); voice.say("1"); voice.say(FramingFix.tiltUp.spoken); voice.say(SetupScript.placing(.behind)); voice.say(SetupScript.placing(.facing))
            while !voice.quiet, Date().timeIntervalSince(t0) < 90 { try? await Task.sleep(nanoseconds: 50_000_000) }
            print("VOICE end \(String(format: "%.2f", Date().timeIntervalSince(t0))) lines \(lines) quiet \(voice.quiet)")
            fflush(stdout); exit(0)
        }
    }
}
