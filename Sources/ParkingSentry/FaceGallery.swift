import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Every face this phone remembers, and the name it has learned for each.
///
/// One owner, behind a lock, because two threads need it: face memory matches
/// against it on the camera queue several times a second, and the People screen
/// reads, renames and deletes from it on the main thread. The face layer used to
/// hold this array privately, which is why there was no way to see or clear it
/// from anywhere in the app.
///
/// Stays on this phone. What is kept per person: a 128-number face print (not a
/// picture — nobody can be redrawn from it), one small face picture so the People
/// screen is usable, the name if one has been learned, and when they were seen.
final class FaceGallery: ObservableObject, @unchecked Sendable {

    static let shared = FaceGallery()

    struct Person: Codable, Identifiable {
        var label: Int
        var vector: [Float]
        var sightings: Int
        var firstSeen: Date
        var lastSeen: Date
        /// Optional so a gallery written before names existed still decodes —
        /// synthesized Codable treats a missing key as nil for an Optional.
        var name: String?
        /// True when the name was typed in, which outranks anything overheard.
        var nameIsManual: Bool?
        /// Accumulated evidence for each candidate name.
        var nameVotes: [String: Float]?
        /// Face area of the stored picture, so a bigger, closer sighting can
        /// replace a small one.
        var thumbArea: Double?
        var id: Int { label }

        var displayName: String { name ?? "Person #\(label)" }
    }

    @Published private(set) var revision = 0

    private let lock = NSLock()
    private var people: [Person] = []
    private var nextLabel = 1
    private var loaded = false
    private var dirty = false
    private var lastSaved = Date.distantPast
    private var lastPublished = Date.distantPast

    private let learnNamesKey = "faces.learnNamesFromSpeech"
    /// Default on: a face memory that can hear "hey Mike" and not learn from it is
    /// the version Connor asked not to ship.
    var learnNames: Bool {
        get { UserDefaults.standard.object(forKey: learnNamesKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: learnNamesKey)
            EventLog.action("faces.learnNames.set", ["on": newValue])
            bump(force: true)
        }
    }

    private init() {}

    // MARK: - Storage

    private var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("faces", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Same file the layer always used, so faces remembered by earlier builds
    /// carry over.
    private var galleryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("face-gallery.json")
    }

    func thumbnailURL(for label: Int) -> URL {
        folder.appendingPathComponent("\(label).jpg")
    }

    func loadIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        loadIfNeededLocked()
    }

    /// Writes at most every few seconds unless forced.
    func saveIfDue(force: Bool = false) {
        lock.lock()
        guard dirty, force || Date().timeIntervalSince(lastSaved) > 10 else { lock.unlock(); return }
        let copy = people
        dirty = false
        lastSaved = Date()
        lock.unlock()
        guard let data = try? JSONEncoder().encode(copy) else { return }
        try? data.write(to: galleryURL, options: .atomic)
    }

    // MARK: - Access

    /// Runs `body` with exclusive access. Keep it short: the camera queue holds
    /// this for one frame's matching.
    func mutate<R>(_ body: (inout [Person], inout Int) -> R) -> R {
        lock.lock()
        loadIfNeededLocked()
        let r = body(&people, &nextLabel)
        dirty = true
        lock.unlock()
        bump()
        return r
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: galleryURL),
              let decoded = try? JSONDecoder().decode([Person].self, from: data) else { return }
        people = decoded
        nextLabel = (people.map(\.label).max() ?? 0) + 1
    }

    func snapshot() -> [Person] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeededLocked()
        return people
    }

    // MARK: - Edits from the People screen

    func rename(_ label: Int, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mutate { people, _ in
            guard let i = people.firstIndex(where: { $0.label == label }) else { return }
            people[i].name = trimmed.isEmpty ? nil : trimmed
            people[i].nameIsManual = !trimmed.isEmpty
            if trimmed.isEmpty { people[i].nameVotes = nil }
        }
        EventLog.action("faces.person.renamed", ["label": label, "named": !trimmed.isEmpty])
        saveIfDue(force: true)
        bump(force: true)
    }

    func forget(_ label: Int) {
        mutate { people, _ in people.removeAll { $0.label == label } }
        try? FileManager.default.removeItem(at: thumbnailURL(for: label))
        EventLog.action("faces.person.forgotten", ["label": label])
        saveIfDue(force: true)
        bump(force: true)
    }

    func forgetEveryone() {
        mutate { people, next in people.removeAll(); next = 1 }
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: galleryURL)
        EventLog.action("faces.gallery.cleared", [:])
        saveIfDue(force: true)
        bump(force: true)
    }

    // MARK: - Pictures

    /// Keeps the biggest, clearest sighting as the person's picture.
    func offerThumbnail(_ image: CGImage, label: Int, area: Double) {
        let better: Bool = lock.withLock {
            guard let i = people.firstIndex(where: { $0.label == label }) else { return false }
            if let a = people[i].thumbArea, a >= area * 0.9 { return false }
            people[i].thumbArea = area
            dirty = true
            return true
        }
        guard better else { return }
        let url = thumbnailURL(for: label)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL,
                                                         UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(dest)
        bump(force: true)
    }

    // MARK: - UI refresh

    /// Republishes for the People screen, at most twice a second — the camera
    /// queue mutates this several times a second and SwiftUI does not need each.
    private func bump(force: Bool = false) {
        lock.lock()
        let due = force || Date().timeIntervalSince(lastPublished) > 0.5
        if due { lastPublished = Date() }
        lock.unlock()
        guard due else { return }
        DispatchQueue.main.async { self.revision &+= 1 }
    }
}
