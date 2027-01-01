import AVFoundation
import AVKit
import SwiftUI

/// Tennis mode, wired to the camera.
struct TennisView: View {
    @StateObject private var session = TennisSession()
    @ObservedObject private var clips = TennisClips.shared
    @EnvironmentObject private var engine: DetectionEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showClips = false
    @State private var showMap = false
    @State private var showHeight = false
    @State private var menu = false
    @State private var layer: AVCaptureVideoPreviewLayer?

    var body: some View {
        Group {
            switch session.place {
            case .home:
                TennisHome(setupDone: TennisSession.setupDone, halfDone: TennisSession.setupHalfDone,
                           watching: engine.isRunning || session.watchingPaused, clips: clips.all.count,
                           close: { session.leave(); dismiss() },
                           practice: { session.choose(.practice) }, match: { session.choose(.match) },
                           practiceMenu: { menu = true }, openClips: { showClips = true })
            case .setup:
                SetupView(look: setupLook, tape: $session.tape, press: session.press, heightDone: session.heightChosen,
                          leave: session.home, hit: session.startHitting, clearWarning: { session.warning = nil }) { picture }
            case .live:
                live
            }
        }
        .background { HiddenVolume().frame(width: 1, height: 1) }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden(session.place != .home)
        .persistentSystemOverlays(session.place == .home ? .automatic : .hidden)
        .confirmationDialog("Practice", isPresented: $menu, titleVisibility: .visible) {
            Button("Redo setup") { session.home(); session.choose(.practice, redoSetup: true) }
            Button("Change my height") { showHeight = true }
            Button("Tennis clips") { showClips = true }
        }
        .sheet(isPresented: $showClips) { TennisClipsView().preferredColorScheme(.dark) }
        .sheet(isPresented: $showMap) { BallMapView().preferredColorScheme(.dark) }
        .sheet(isPresented: $showHeight) {
            HeightPicker(inches: PlayerHeight.saved ?? 70, button: "Save") { session.heightChosen($0); showHeight = false }
                .padding(24).presentationDetents([.medium]).preferredColorScheme(.dark)
        }
        .onAppear {
            clips.reload()
            TennisSession.recoverLive()
            EventLog.action("tennis.open")
        }
        // However it closes, the security side gets its camera back.
        .onDisappear { session.leave() }
    }

    private var setupLook: SetupLook {
        let s = session.script
        return SetupLook(stage: s.stage, angle: s.angle, paused: s.paused, fix: s.fix, counted: s.counted, elapsed: session.elapsed,
                         canStartAnyway: s.canStartAnyway, height: PlayerHeight.saved, warning: session.warning,
                         clips: s.stage == .done ? clips.setupPair.filter { c in c.angle.map(s.filmed.contains) ?? false } : [], saving: session.saving > 0)
    }

    private var picture: some View {
        TennisPicture(camera: session.camera) { layer = $0 }
    }

    private var live: some View {
        ZStack {
            picture.ignoresSafeArea()
            LayerOverlayView(over: layer)
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    SentryToolButton(icon: "xmark", label: "Done", action: session.home)
                    Spacer()
                    LiveClock(session: session)
                    Spacer()
                    SentryToolButton(icon: "circle.grid.cross", label: "Ball map") { showMap = true }
                    if session.kind == .practice { SentryToolButton(icon: "ellipsis", label: "Practice menu") { menu = true } }
                }
                if let w = session.warning { TennisWarning(text: w) { session.warning = nil } }
                CameraTrouble(camera: session.camera)
                Spacer()
                LiveReadout()
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
        }
        .foregroundStyle(.white)
    }
}

private struct LiveClock: View {
    @ObservedObject var session: TennisSession
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(session.recording ? .red : .white.opacity(0.4)).frame(width: 9, height: 9)
            Text(session.recording ? TennisStyle.clock(session.elapsed) : "Set the phone down").font(.system(size: 16, weight: .medium)).monospacedDigit()
        }
        .padding(.horizontal, 14).padding(.vertical, 9).sentryGlass(Capsule())
    }
}

private struct CameraTrouble: View {
    @ObservedObject var camera: TennisCamera
    var body: some View { if let p = camera.problem { TennisWarning(text: p) { camera.comeBack() } } }
}

/// What the layers are reading right now, along the bottom.
private struct LiveReadout: View {
    @ObservedObject private var registry = LayerRegistry.shared
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(registry.all.filter { registry.outputs[$0.id]?.badge != nil && registry.activeIDs.contains($0.id) }, id: \.id) { l in
                    SentryChip(title: l.title, value: registry.outputs[l.id]?.badge, total: registry.outputs[l.id]?.total, tone: .active)
                }
            }
        }
    }
}

/// The tennis camera's picture, all of it, so what's framed is what's filmed.
private struct TennisPicture: UIViewRepresentable {
    let camera: TennisCamera
    let ready: (AVCaptureVideoPreviewLayer) -> Void
    func makeUIView(context: Context) -> PreviewContainer {
        let v = PreviewContainer()
        v.previewLayer.session = camera.session
        v.previewLayer.videoGravity = .resizeAspect
        camera.previewLayer = v.previewLayer
        let l = v.previewLayer
        DispatchQueue.main.async { ready(l) }
        return v
    }
    func updateUIView(_ v: PreviewContainer, context: Context) {}
}

/// Everything filmed in tennis mode.
struct TennisClipsView: View {
    @ObservedObject private var clips = TennisClips.shared
    @Environment(\.dismiss) private var dismiss
    @State private var playing: URL?
    @State private var removing: TennisClip?

    var body: some View {
        NavigationStack {
            List {
                let pair = clips.setupPair
                if !pair.isEmpty {
                    Section {
                        ShareLink(items: pair.flatMap(\.urls)) {
                            Label(pair.count > 1 ? "Share both setup clips" : "Share the setup clip", systemImage: "square.and.arrow.up").frame(minHeight: 36)
                        }
                    } footer: { Text("Sends the original files at full quality.") }
                }
                Section {
                    ForEach(clips.all) { c in
                        ForEach(c.urls, id: \.absoluteString) { u in
                            Button { playing = u } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(c.title).font(.headline)
                                    Text("\(TennisClip.day.string(from: c.date)) · \(TennisStyle.clock(c.seconds.rounded())) · \(PlayerHeight.text(c.heightInches))").font(.caption).foregroundStyle(.secondary)
                                    if c.camera.fps > 0 { Text(c.camera.words).font(.caption2).foregroundStyle(.secondary) }
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) { removing = c } label: { Label("Delete", systemImage: "trash") }
                                ShareLink(items: c.urls) { Label("Share", systemImage: "square.and.arrow.up") }
                            }
                        }
                    }
                }
            }
            .overlay { if clips.all.isEmpty { ContentUnavailableView("No tennis clips yet", systemImage: "film", description: Text("Practice and matches are filmed by themselves and show up here.")) } }
            .navigationTitle("Tennis clips").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(item: $playing) { VideoPlayer(player: AVPlayer(url: $0)).ignoresSafeArea() }
            .confirmationDialog("Delete this clip?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let r = removing { clips.delete(r) }; removing = nil }
            } message: { Text("A copy in your camera roll stays there.") }
        }
    }
}
