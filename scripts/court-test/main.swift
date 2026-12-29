// Runs the app's CourtFitter over grey pictures (raw bytes named NAME_WxH.gray)
// and prints what it found.
//   swiftc -O Sources/MotionSentry/CourtFitter.swift scripts/court-test/main.swift -o /tmp/ct && /tmp/ct *.gray
import Foundation

for path in CommandLine.arguments.dropFirst() {
    let name = (path as NSString).lastPathComponent.replacingOccurrences(of: ".gray", with: "")
    let size = name.split(separator: "_").last!.split(separator: "x").map { Int($0)! }
    let gray = [UInt8](try! Data(contentsOf: URL(fileURLWithPath: path)))
    let started = Date()
    let fits = CourtFitter(width: size[0], height: size[1]).find(gray)
    let fit = fits.first
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    if let f = fit {
        print(name, f.sport.rawValue, String(format: "%.2f %.2f", f.coverage, f.score), "\(ms)ms",
              String(format: "cam %.0f,%.0f,%.1f f%.2f", f.camera.x, f.camera.y, f.camera.z, f.focal / Double(size[0])),
              f.h.map { "\($0)" }.joined(separator: ","), fits.count, separator: "|")
    } else { print(name, "none", "", "\(ms)ms", "", "", separator: "|") }
}
