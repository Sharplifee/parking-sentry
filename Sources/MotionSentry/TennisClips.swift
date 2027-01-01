import AVFoundation
import Photos
import SwiftUI

/// One recording made in tennis mode, and everything known about how it was made.
struct TennisClip: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case setup, practice, match }
    struct Said: Codable, Equatable { var at: Double, words: String }

    var id = UUID()
    var kind: Kind
    var angle: SetupAngle?
    var date: Date
    var heightInches: Int?
    /// One file, unless the phone was turned partway and the pieces don't fit together.
    var files: [String]
    var seconds: Double
    var camera: TennisCamera.Chosen
    /// Tape was put on the wall at 3 feet.
    var tape = false
    /// When the phone was talking, so its own voice isn't taken for a hit.
    var said: [Said] = []
    var inCameraRoll = false
    /// Which version of the wall and ball analysis has been through it.
    var analysed: Int?

    var urls: [URL] { files.map { TennisClips.folder.appendingPathComponent($0) } }
    var title: String { angle?.title ?? (kind == .match ? "Match" : "Practice") }
    var label: String { "\(title), \(TennisClip.day.string(from: date)), \(PlayerHeight.text(heightInches))" }
    /// Same label, safe as a file name.
    var fileLabel: String { "\(title) \(TennisClip.stamp.string(from: date)) \(PlayerHeight.text(heightInches))" }

    private static func format(_ f: String) -> DateFormatter { let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.dateFormat = f; return d }
    static let day = format("MMM d yyyy, h:mm a"), stamp = format("yyyy-MM-dd h.mm.ss a")
}

/// Every tennis recording on this device. Nothing here is ever cleared out by the
/// security side's keep-limit.
@MainActor
final class TennisClips: ObservableObject {
    static let shared = TennisClips()
    @Published private(set) var all: [TennisClip] = []

    nonisolated static let folder: URL = {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Tennis", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    /// Unfinished pieces, kept through an interruption.
    nonisolated static let partsFolder: URL = {
        let u = folder.appendingPathComponent("Parts", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    private init() { reload() }

    func reload() {
        let found = (try? FileManager.default.contentsOfDirectory(at: TennisClips.folder, includingPropertiesForKeys: nil)) ?? []
        all = found.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(TennisClip.self, from: Data(contentsOf: $0)) }
            .filter { c in !c.urls.isEmpty && c.urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }
            .sorted { $0.date > $1.date }
    }

    func save(_ c: TennisClip) {
        do {
            try JSONEncoder().encode(c).write(to: TennisClips.folder.appendingPathComponent(c.id.uuidString + ".json"), options: .atomic)
            if let i = all.firstIndex(where: { $0.id == c.id }) { all[i] = c } else { all.insert(c, at: 0) }
        } catch { EventLog.error(error, name: "tennis.clip.save") }
    }

    func delete(_ c: TennisClip) {
        for u in c.urls + [TennisClips.folder.appendingPathComponent(c.id.uuidString + ".json")] { try? FileManager.default.removeItem(at: u) }
        all.removeAll { $0.id == c.id }
        EventLog.action("tennis.clip.delete", ["clip": c.label])
    }

    /// The newest finished pair, for the one Share button.
    var setupPair: [TennisClip] {
        SetupAngle.allCases.compactMap { a in all.first { $0.kind == .setup && $0.angle == a } }
    }

    // MARK: Parts

    nonisolated static func parts(_ a: SetupAngle) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: partsFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(a.rawValue + "-") && $0.pathExtension == "mov" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    nonisolated static func newPart(_ a: SetupAngle) -> URL {
        partsFolder.appendingPathComponent("\(a.rawValue)-\(Int(Date().timeIntervalSince1970 * 1000)).mov")
    }
    nonisolated static func dropParts(_ a: SetupAngle) { parts(a).forEach { try? FileManager.default.removeItem(at: $0) } }
    /// Seconds already on disk for a clip that was cut short, leaving out unreadable pieces.
    nonisolated static func secondsInParts(_ a: SetupAngle) async -> Double {
        var total = 0.0
        for u in parts(a) {
            let s = (try? await AVURLAsset(url: u).load(.duration)).map { $0.isNumeric ? $0.seconds : 0 } ?? 0
            if s < 0.2 { try? FileManager.default.removeItem(at: u) } else { total += s }
        }
        return total
    }

    /// Puts a clip's pieces together, files it and copies it to the camera roll.
    func finish(_ clip: TennisClip, parts: [URL]) async {
        var c = clip
        guard !parts.isEmpty else { return }
        let name = c.fileLabel
        if parts.count > 1, let joined = await TennisClips.join(parts, title: c.label, to: TennisClips.folder.appendingPathComponent(name + ".mov")) {
            c.files = [joined.lastPathComponent]
            parts.forEach { try? FileManager.default.removeItem(at: $0) }
        } else {
            c.files = []
            for (i, p) in parts.enumerated() {
                let to = TennisClips.folder.appendingPathComponent(parts.count == 1 ? name + ".mov" : "\(name) part \(i + 1).mov")
                do { try? FileManager.default.removeItem(at: to); try FileManager.default.moveItem(at: p, to: to); c.files.append(to.lastPathComponent) }
                catch { EventLog.error(error, name: "tennis.clip.move") }
            }
        }
        guard !c.files.isEmpty else { return }
        save(c)
        EventLog.action("tennis.clip.ready", ["clip": c.label, "seconds": c.seconds, "pieces": parts.count, "files": c.files.count, "camera": c.camera.words])
        if c.kind == .setup { await copyToCameraRoll(c) }
        ClipAnalysis.runWaiting()
    }

    /// Glues pieces end to end without touching a pixel. Nil if they don't match.
    nonisolated private static func join(_ parts: [URL], title: String, to: URL) async -> URL? {
        do {
            let film = AVMutableComposition()
            var size: CGSize?
            for u in parts {
                let a = AVURLAsset(url: u)
                guard let v = try await a.loadTracks(withMediaType: .video).first else { continue }
                let s = try await v.load(.naturalSize)
                guard size == nil || size == s else { return nil }
                size = s
                try await film.insertTimeRange(CMTimeRange(start: .zero, duration: a.load(.duration)), of: a, at: film.duration)
            }
            guard let out = AVAssetExportSession(asset: film, presetName: AVAssetExportPresetPassthrough) else { return nil }
            try? FileManager.default.removeItem(at: to)
            out.outputURL = to
            out.outputFileType = .mov
            out.metadata = TennisRecorder.labels(title, Date())
            await out.export()
            if let e = out.error { throw e }
            return out.status == .completed ? to : nil
        } catch {
            EventLog.error(error, name: "tennis.clip.join")
            return nil
        }
    }

    // MARK: Camera roll

    static func askForCameraRoll() async -> Bool {
        let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return s == .authorized || s == .limited
    }

    func copyToCameraRoll(_ clip: TennisClip) async {
        var c = clip
        guard !c.inCameraRoll else { return }
        guard await TennisClips.askForCameraRoll() else {
            EventLog.action("tennis.cameraRoll.off", ["clip": c.label])
            return
        }
        do {
            let urls = c.urls, date = c.date
            try await PHPhotoLibrary.shared().performChanges {
                for u in urls {
                    let r = PHAssetCreationRequest.forAsset(), o = PHAssetResourceCreationOptions()
                    o.originalFilename = u.lastPathComponent
                    r.creationDate = date
                    r.addResource(with: .video, fileURL: u, options: o)
                }
            }
            c.inCameraRoll = true
            save(c)
            EventLog.action("tennis.cameraRoll.saved", ["clip": c.label])
        } catch { EventLog.error(error, name: "tennis.cameraRoll") }
    }
}

/// Where the wall and ball analysis plugs in. Until it exists this does nothing;
/// once it does, every setup clip it hasn't seen goes through it by itself,
/// including the ones filmed before it was built.
@MainActor
enum ClipAnalysis {
    /// Set at launch by the analysis, with a version that goes up when it improves.
    static var analyser: (version: Int, run: (TennisClip) async throws -> Void)?
    private static var running = false

    static var waiting: [TennisClip] {
        guard let a = analyser else { return [] }
        return TennisClips.shared.all.filter { $0.kind == .setup && ($0.analysed ?? 0) < a.version }.reversed()
    }

    static func runWaiting() {
        guard let a = analyser, !running, !waiting.isEmpty else { return }
        running = true
        Task {
            for clip in waiting {
                do {
                    try await a.run(clip)
                    var c = TennisClips.shared.all.first { $0.id == clip.id } ?? clip
                    c.analysed = a.version
                    TennisClips.shared.save(c)
                    EventLog.action("tennis.analysis.done", ["clip": clip.label, "version": a.version])
                } catch { EventLog.error(error, name: "tennis.analysis") }
            }
            running = false
        }
    }
}
