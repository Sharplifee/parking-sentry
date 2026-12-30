import Combine
import Foundation

/// Every rally measured, per sport, kept on this phone. The ball map reads it.
final class BallBook: ObservableObject {
    static let shared = BallBook()

    /// Main thread only.
    @Published private(set) var rallies: [CourtSport: [[BallShot]]] = [:]

    /// Rallies since this court was found, in the camera's own directions.
    private let lock = NSLock()
    private var current: [[BallShot]] = []
    private var version = 0

    private let disk = DispatchQueue(label: "sport.balls.disk", qos: .utility)
    /// Disk queue only.
    private var kept: [CourtSport: [[BallShot]]] = [:]
    private static let limit = 400

    private init() {
        disk.async {
            for s in CourtSport.allCases {
                guard let data = try? Data(contentsOf: BallBook.file(s)),
                      let old = try? JSONDecoder().decode([[BallShot]].self, from: data) else { continue }
                self.kept[s] = old
            }
            self.publish()
        }
    }

    private static func file(_ s: CourtSport) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("balls-\(s.rawValue).json")
    }
    private func publish() { let k = kept; DispatchQueue.main.async { self.rallies = k } }
    private func save(_ s: CourtSport) {
        do { try JSONEncoder().encode(kept[s] ?? []).write(to: BallBook.file(s), options: .atomic) }
        catch { EventLog.error(error, name: "sport.balls.save") }
    }

    func add(_ rally: [BallShot], _ sport: CourtSport) {
        lock.lock(); current.append(rally); version += 1; lock.unlock()
        disk.async {
            self.kept[sport, default: []].append(rally)
            if self.kept[sport]!.count > BallBook.limit { self.kept[sport]!.removeFirst(self.kept[sport]!.count - BallBook.limit) }
            self.save(sport)
            self.publish()
        }
    }
    /// A different court, or the camera has moved to the other end.
    func newCourt() { lock.lock(); current = []; version += 1; lock.unlock() }

    var session: (version: Int, rallies: [[BallShot]]) {
        lock.lock(); defer { lock.unlock() }
        return (version, current)
    }

    func clear(_ sport: CourtSport) {
        newCourt()
        disk.async {
            let n = self.kept[sport]?.count ?? 0
            self.kept[sport] = []
            self.save(sport)
            self.publish()
            EventLog.action("sport.balls.clear", ["sport": sport.rawValue, "rallies": n])
        }
    }
}
