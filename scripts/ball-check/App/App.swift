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
    var body: some Scene { WindowGroup { BallMapView(start: ProcessInfo.processInfo.arguments).preferredColorScheme(.dark) } }
}
