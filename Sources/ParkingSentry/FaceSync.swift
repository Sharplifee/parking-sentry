import Foundation
import UIKit

/// Keeps every camera in the group on one face list.
///
/// Every 15 seconds: send this camera's new sightings, names, pictures and
/// forgotten people up; pull down whatever the other cameras sent since last
/// time; merge it in. The same person walking past the front desk and then the
/// back lot ends up as one entry with one name on both phones.
///
/// When both cameras enrolled the same person on their own before ever syncing,
/// two ids exist for one face. On pulling, a new id whose face print matches
/// someone already here is folded into them, keeping whichever id sorts first —
/// both phones make the same choice, so they converge without talking — and the
/// other id is marked as merged so any third camera folds it the same way.
///
/// Talks only to two server functions that answer only to the group code.
final class FaceSync: @unchecked Sendable {

    static let shared = FaceSync()

    private let queue = DispatchQueue(label: "faces.sync", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var running = false
    private var busy = false
    private var lastPush = Date.distantPast
    private let cursorKey = "faces.sync.cursor"
    private let lastPushKey = "faces.sync.lastPush"
    private let gallery = FaceGallery.shared
    private let device = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
    private let matchThreshold: Float = 0.363

    /// Shown on the People screen.
    private(set) var lastResult: String = "Not synced yet"
    private(set) var lastSuccess: Date?

    private init() {
        if let d = UserDefaults.standard.object(forKey: lastPushKey) as? Date { lastPush = d }
    }

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 2, repeating: 15, leeway: .seconds(3))
            t.setEventHandler { [weak self] in self?.cycle() }
            t.resume()
            self.timer = t
            EventLog.action("faces.sync.started", [:])
        }
    }

    func syncSoon() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.cycle() }
    }

    func resetCursor() {
        UserDefaults.standard.removeObject(forKey: cursorKey)
        lastPush = .distantPast
        syncSoon()
    }

    // MARK: - One round

    private func cycle() {
        guard gallery.shareWithGroup, !busy else { return }
        guard let backend = EventLog.backend else { return }
        busy = true
        let group = gallery.groupCode
        let started = Date()

        // Up.
        let people = gallery.snapshot()
        let changed = people.filter {
            guard $0.uid != nil else { return false }
            return max($0.changedAt ?? .distantPast, $0.thumbAt ?? .distantPast) > lastPush
        }
        let tombstones = gallery.takeTombstones()
        var rows: [[String: Any]] = changed.map { row(for: $0) }
        rows += tombstones.map { ["uid": $0, "vector": [Float](), "deleted": true, "device": device] }

        var pushed = 0
        if !rows.isEmpty {
            for chunk in stride(from: 0, to: rows.count, by: 100) {
                let slice = Array(rows[chunk..<min(chunk + 100, rows.count)])
                guard let n: Int = call(backend, "sentry_faces_push",
                                         ["p_group": group, "p_rows": slice]) else {
                    gallery.returnTombstones(tombstones)
                    finish("Couldn't reach the shared list — will retry", ok: false)
                    return
                }
                pushed += n
            }
        }
        lastPush = started
        UserDefaults.standard.set(started, forKey: lastPushKey)

        // Down.
        var pulled = 0
        var cursor = UserDefaults.standard.string(forKey: cursorKey)
        while true {
            guard let page: [[String: Any]] = call(backend, "sentry_faces_pull",
                                                   ["p_group": group, "p_since": cursor as Any]) else {
                finish("Sent \(pushed), couldn't fetch — will retry", ok: false)
                return
            }
            let theirs = page.filter { ($0["device"] as? String) != device }
            if !theirs.isEmpty { merge(theirs) }
            pulled += theirs.count
            if let last = page.last?["updated_at"] as? String {
                cursor = last
                UserDefaults.standard.set(last, forKey: cursorKey)
            }
            if page.count < 500 { break }
        }

        if pushed > 0 || pulled > 0 {
            EventLog.action("faces.sync.round", ["sent": pushed, "received": pulled])
        }
        finish("Up to date", ok: true)
    }

    private func finish(_ text: String, ok: Bool) {
        lastResult = text
        if ok { lastSuccess = Date() } else {
            EventLog.action("faces.sync.failed", ["note": text])
        }
        busy = false
        gallery.publishChange()
    }

    private func row(for p: FaceGallery.Person) -> [String: Any] {
        var r: [String: Any] = [
            "uid": p.uid ?? "",
            "vector": p.vector,
            "name_is_manual": p.nameIsManual ?? false,
            "sightings": p.sightings,
            "first_seen": iso(p.firstSeen),
            "last_seen": iso(p.lastSeen),
            "device": device,
        ]
        if let n = p.name { r["name"] = n }
        if let v = p.nameVotes { r["name_votes"] = v }
        if let t = p.thumbAt, t > lastPush,
           let data = try? Data(contentsOf: gallery.thumbnailURL(for: p.label)) {
            r["thumb"] = data.base64EncodedString()
        }
        return r
    }

    // MARK: - Merge

    private func merge(_ rows: [[String: Any]]) {
        var thumbs: [(Int, Data)] = []
        var foldedAway: [(drop: String, keep: String)] = []

        gallery.mutate { people, nextLabel in
            for r in rows {
                guard let uid = r["uid"] as? String else { continue }

                if (r["deleted"] as? Bool) == true {
                    if let i = people.firstIndex(where: { $0.uid == uid }) {
                        try? FileManager.default.removeItem(at: gallery.thumbnailURL(for: people[i].label))
                        people.remove(at: i)
                    }
                    continue
                }
                if let into = r["merged_into"] as? String {
                    if let i = people.firstIndex(where: { $0.uid == uid }) {
                        if let j = people.firstIndex(where: { $0.uid == into }) {
                            absorb(&people[j], people[i])
                            people.remove(at: i)
                        } else {
                            people[i].uid = into
                        }
                    }
                    continue
                }

                let vector = (r["vector"] as? [NSNumber])?.map { $0.floatValue } ?? []
                guard !vector.isEmpty else { continue }
                let incoming = person(from: r, vector: vector, label: 0)

                if let i = people.firstIndex(where: { $0.uid == uid }) {
                    absorb(&people[i], incoming)
                    if let t = thumbData(r) { thumbs.append((people[i].label, t)) }
                    continue
                }

                // A face this camera may already know under its own id.
                var best: (Int, Float)?
                for (i, p) in people.enumerated() {
                    let s = cosine(vector, p.vector)
                    if best == nil || s > best!.1 { best = (i, s) }
                }
                if let (i, score) = best, score >= matchThreshold, let mine = people[i].uid {
                    let keep = min(mine, uid)
                    let drop = keep == mine ? uid : mine
                    absorb(&people[i], incoming)
                    people[i].uid = keep
                    people[i].changedAt = Date()
                    foldedAway.append((drop, keep))
                    if let t = thumbData(r), people[i].thumbArea == nil {
                        thumbs.append((people[i].label, t))
                    }
                } else {
                    var p = incoming
                    p.label = nextLabel
                    nextLabel += 1
                    people.append(p)
                    if let t = thumbData(r) { thumbs.append((p.label, t)) }
                }
            }
        }

        for (label, data) in thumbs {
            try? data.write(to: gallery.thumbnailURL(for: label), options: .atomic)
        }
        if !foldedAway.isEmpty, let backend = EventLog.backend {
            let rows: [[String: Any]] = foldedAway.map {
                ["uid": $0.drop, "vector": [Float](), "merged_into": $0.keep, "device": device]
            }
            let _: Int? = call(backend, "sentry_faces_push", ["p_group": gallery.groupCode, "p_rows": rows])
            EventLog.action("faces.sync.merged", ["count": foldedAway.count])
        }
        gallery.saveIfDue(force: true)
    }

    /// Two sightings of one person, combined.
    private func absorb(_ mine: inout FaceGallery.Person, _ theirs: FaceGallery.Person) {
        if mine.vector.count == theirs.vector.count {
            for k in mine.vector.indices { mine.vector[k] = (mine.vector[k] + theirs.vector[k]) / 2 }
            var n: Float = 0; for v in mine.vector { n += v * v }; n = max(1e-6, n.squareRoot())
            for k in mine.vector.indices { mine.vector[k] /= n }
        }
        mine.sightings = max(mine.sightings, theirs.sightings)
        mine.firstSeen = min(mine.firstSeen, theirs.firstSeen)
        mine.lastSeen = max(mine.lastSeen, theirs.lastSeen)
        if theirs.nameIsManual == true, let n = theirs.name {
            mine.name = n; mine.nameIsManual = true
        } else if mine.nameIsManual != true, mine.name == nil, let n = theirs.name {
            mine.name = n
        }
        if let tv = theirs.nameVotes {
            var v = mine.nameVotes ?? [:]
            for (k, x) in tv { v[k] = max(v[k] ?? 0, x) }
            mine.nameVotes = v
        }
    }

    private func person(from r: [String: Any], vector: [Float], label: Int) -> FaceGallery.Person {
        FaceGallery.Person(
            label: label, vector: vector,
            sightings: r["sightings"] as? Int ?? 1,
            firstSeen: date(r["first_seen"]) ?? Date(),
            lastSeen: date(r["last_seen"]) ?? Date(),
            name: r["name"] as? String,
            nameIsManual: r["name_is_manual"] as? Bool,
            nameVotes: (r["name_votes"] as? [String: NSNumber])?.mapValues { $0.floatValue },
            thumbArea: nil, uid: r["uid"] as? String, changedAt: nil, thumbAt: nil)
    }

    private func thumbData(_ r: [String: Any]) -> Data? {
        (r["thumb"] as? String).flatMap { Data(base64Encoded: $0) }
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var t: Float = 0; for i in a.indices { t += a[i] * b[i] }; return t
    }

    // MARK: - HTTP

    private static let isoOut: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoIn: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoInPlain = ISO8601DateFormatter()

    private func iso(_ d: Date) -> String { FaceSync.isoOut.string(from: d) }
    private func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        return FaceSync.isoIn.date(from: s) ?? FaceSync.isoInPlain.date(from: s)
    }

    /// Synchronous call on the sync queue — one round at a time is the point.
    private func call<T>(_ backend: (url: String, apiKey: String), _ fn: String,
                         _ body: [String: Any]) -> T? {
        guard let url = URL(string: "\(backend.url)/rest/v1/rpc/\(fn)"),
              let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = payload
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(backend.apiKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(backend.apiKey)", forHTTPHeaderField: "Authorization")

        var result: T?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { done.signal() }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard err == nil, (200..<300).contains(code), let data else {
                EventLog.action("faces.sync.http", ["fn": fn, "status": code,
                                                    "error": err?.localizedDescription ?? ""])
                return
            }
            result = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? T
        }.resume()
        _ = done.wait(timeout: .now() + 25)
        return result
    }
}
