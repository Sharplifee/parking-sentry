import AVFoundation
import Foundation
// Films made-up 1080p60 video with sound through the app's own recorder and clip
// library, on a Mac: exact length, pieces joined after a pause, and a file that
// survives the app being killed.

enum EventLog {
    static func action(_ n: String, _ p: [String: Any] = [:]) { print("  \(n) \(p)") }
    static func error(_ e: Error, name: String? = nil, _ p: [String: Any] = [:]) { print("  ERROR \(name ?? "") \(e)") }
}
enum TennisCamera { struct Chosen: Codable, Equatable { var fps = 60.0; var words: String { "test" } } }

setbuf(stdout, nil)
let progress = CommandLine.arguments.contains("killed") ? URL(fileURLWithPath: "/tmp/killed-progress") : nil
var bad = 0
func check(_ n: String, _ ok: Bool, _ extra: String = "") { if !ok { bad += 1 }; print("\(ok ? "  ok" : "FAIL") \(n) \(extra)") }

func picture(_ n: Int) -> CVPixelBuffer {
    var p: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
    CVPixelBufferLockBaseAddress(p!, [])
    for plane in 0...1 {
        let b = CVPixelBufferGetBaseAddressOfPlane(p!, plane)!, r = CVPixelBufferGetBytesPerRowOfPlane(p!, plane), h = CVPixelBufferGetHeightOfPlane(p!, plane)
        memset(b, plane == 0 ? 90 : 128, r * h)
        if plane == 0 { for y in 500..<530 { memset(b + y * r + (n * 12) % 1880, 235, 30) } }
    }
    CVPixelBufferUnlockBaseAddress(p!, [])
    return p!
}
/// Only the newest feed plays, as there's only one camera.
final class Turn { var n = 0 }
let turn = Turn()
/// Plays `seconds` of video and sound into the recorder, as fast as it takes them.
func film(_ r: TennisRecorder, seconds: Double, from start: Double, rate: Double = 1) async {
    let clock = CMClockGetHostTimeClock(), format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    var nextSound = start
    turn.n += 1; let mine = turn.n
    for i in 0..<Int(seconds * 60) {
        if turn.n != mine { return }
        let t = start + Double(i) / 60
        if let u = progress { try? "\(i)".write(to: u, atomically: true, encoding: .utf8) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600_000), decodeTimeStamp: .invalid)
        let p = picture(i); var f: CMVideoFormatDescription?, s: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p, formatDescriptionOut: &f)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p, formatDescription: f!, sampleTiming: &timing, sampleBufferOut: &s)
        r.add(s!)
        while nextSound <= t {
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!; b.frameLength = 2048
            for k in 0..<2048 { b.floatChannelData![0][k] = Float(0.2 * sin(2 * .pi * 440 * (nextSound + Double(k) / 48_000))) }
            r.add(b, at: AVAudioTime(hostTime: CMClockConvertHostTimeToSystemUnits(CMTime(seconds: nextSound, preferredTimescale: 1_000_000_000))), clock: clock)
            nextSound += 2048.0 / 48_000
        }
        try? await Task.sleep(nanoseconds: UInt64(1e9 / 60 / rate))
    }
}
func record(_ r: TennisRecorder, to u: URL, limit: Double?, feed: Double, stop: Bool) async -> Double {
    await withCheckedContinuation { c in
        r.start(.init(url: u, limit: limit, fps: 60, best: true, title: "Behind me", withSound: true) { c.resume(returning: $0) })
        Task { await film(r, seconds: feed, from: CMClockGetTime(CMClockGetHostTimeClock()).seconds); if stop { r.stop() } }
    }
}
struct Facts { var seconds = 0.0, fps: Float = 0, size = CGSize.zero, sound = false, frames = 0, mb = 0.0, title = "" }
func facts(_ u: URL) async -> Facts {
    let a = AVURLAsset(url: u); var f = Facts()
    f.seconds = (try? await a.load(.duration).seconds) ?? 0
    if let v = try? await a.loadTracks(withMediaType: .video).first {
        f.fps = (try? await v.load(.nominalFrameRate)) ?? 0; f.size = (try? await v.load(.naturalSize)) ?? .zero
        if let r = try? AVAssetReader(asset: a) { let o = AVAssetReaderTrackOutput(track: v, outputSettings: nil); r.add(o); r.startReading(); while let s = o.copyNextSampleBuffer() { f.frames += CMSampleBufferGetNumSamples(s) } }
    }
    f.sound = ((try? await a.loadTracks(withMediaType: .audio).count) ?? 0) > 0
    f.mb = Double((try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0) / 1e6
    for i in (try? await a.load(.metadata)) ?? [] where i.identifier == .quickTimeMetadataTitle { f.title = (try? await i.load(.stringValue)) ?? "" }
    return f
}

Task { @MainActor in
    let r = TennisRecorder()
    if CommandLine.arguments.contains("killed") {   // never stops; the parent kills it
        r.start(.init(url: URL(fileURLWithPath: CommandLine.arguments.last!), limit: 120, fps: 60, best: true, title: "x", withSound: true) { _ in })
        await film(r, seconds: 30, from: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
        exit(0)
    }
    TennisClips.dropParts(.behind)
    // A clip that stops itself exactly on time, though more keeps coming.
    let one = TennisClips.newPart(.behind)
    let s1 = await record(r, to: one, limit: 5, feed: 6, stop: false); let f1 = await facts(one)
    check("stops itself exactly", abs(s1 - 5) < 0.001 && abs(f1.seconds - 5) < 0.02, "\(s1) \(f1)")
    check("1080p at 60 with sound", f1.size == CGSize(width: 1920, height: 1080) && abs(f1.fps - 60) < 1 && f1.sound, "\(f1)")
    TennisClips.dropParts(.behind)

    // Paused partway: two pieces make one clip of the full length.
    let a = TennisClips.newPart(.behind), s2 = await record(r, to: a, limit: 6, feed: 2.5, stop: true)
    try? await Task.sleep(nanoseconds: 300_000_000)
    let had = await TennisClips.secondsInParts(.behind)
    check("what's on disk matches what was counted", abs(had - s2) < 0.06, "\(had) \(s2)")
    let b = TennisClips.newPart(.behind), s3 = await record(r, to: b, limit: 6 - s2, feed: 5, stop: false)
    let clip = TennisClip(kind: .practice, angle: .behind, date: Date(), heightInches: 73, files: [], seconds: s2 + s3, camera: .init())
    await TennisClips.shared.finish(clip, parts: TennisClips.parts(.behind))
    let saved = TennisClips.shared.all.first { $0.id == clip.id }, f = saved?.urls.first != nil ? await facts(saved!.urls[0]) : Facts()
    check("two pieces join into one", saved?.files.count == 1 && abs(f.seconds - 6) < 0.06 && f.sound, "\(saved?.files ?? []) \(f)")
    check("no picture lost in the join", abs(f.frames - 360) <= 3, "\(f.frames)")
    check("labeled by angle, date and height", saved?.files.first?.contains("Behind me") == true && saved!.files[0].contains("6 ft 1 in") && f.title.contains("Behind me"), f.title)
    check("pieces cleaned up", TennisClips.parts(.behind).isEmpty)
    TennisClips.shared.reload(); check("found again after a restart", TennisClips.shared.all.contains { $0.id == clip.id })
    print("  size: a 2-minute setup clip is about \(Int(f.mb / max(0.1, f.seconds) * 120)) MB here (flat made-up picture), \(VideoBits.rate(width: 1920, height: 1080, fps: 60, best: true) * 120 / 8_000_000) MB at the target rate")

    // Analysis that turns up later finds the old clip by itself.
    var old = saved!; old.kind = .setup; old.inCameraRoll = true; TennisClips.shared.save(old)
    var seen: [UUID] = []
    ClipAnalysis.runWaiting(); ClipAnalysis.analyser = (1, { seen.append($0.id) }); ClipAnalysis.runWaiting()
    try? await Task.sleep(nanoseconds: 500_000_000)
    check("later analysis picks up earlier clips, once", seen == [old.id] && TennisClips.shared.all.first { $0.id == old.id }?.analysed == 1 && ClipAnalysis.waiting.isEmpty, "\(seen.count)")
    TennisClips.shared.delete(old); check("deleted with its file", !FileManager.default.fileExists(atPath: old.urls[0].path))

    // Killed in the middle of filming: the file must still play.
    let k = TennisClips.newPart(.facing), p = Process()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["killed", k.path]; p.standardOutput = FileHandle.nullDevice
    try! p.run()
    for _ in 0..<600 {   // until 8 seconds of film have gone in
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let n = try? String(contentsOfFile: "/tmp/killed-progress", encoding: .utf8), Int(n) ?? 0 >= 480 { break }
    }
    kill(p.processIdentifier, SIGKILL); p.waitUntilExit()
    let left = await TennisClips.secondsInParts(.facing)
    check("a killed app keeps what it filmed", left >= 5, String(format: "%.1f s kept of about 8", left))
    TennisClips.dropParts(.facing)
    print(bad == 0 ? "recording: all passed" : "recording: FAIL \(bad)")
    exit(bad == 0 ? 0 : 1)
}
RunLoop.main.run()
