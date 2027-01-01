import AVFoundation
import MediaPlayer
import SwiftUI

/// The voice that talks you through setup from across a court. The words are made
/// into sound first and brought up as loud as they'll go, because the phone's
/// plain speech is too quiet at 40 feet.
@MainActor
final class CoachVoice: NSObject, ObservableObject, AVAudioPlayerDelegate, @preconcurrency AVSpeechSynthesizerDelegate {
    private let maker = AVSpeechSynthesizer(), plain = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var ready: [String: Data] = [:]
    private var waiting: [String] = []
    private var talking: String?
    private var turn = 0
    /// Told the moment a line starts, so a clip can note when the phone was talking.
    var onSpeak: ((String) -> Void)?

    override init() {
        super.init()
        plain.delegate = self
    }

    /// Nothing being said, or about to be.
    var quiet: Bool { talking == nil && waiting.isEmpty }

    func say(_ words: String) {
        waiting.append(words)
        if talking == nil { next() }
    }

    /// Drop whatever is being said.
    func hush() {
        turn += 1
        waiting = []; talking = nil
        player?.stop(); player = nil
        plain.stopSpeaking(at: .immediate)
    }

    /// Makes lines ahead of time so the countdown lands on the second.
    func prepare(_ lines: [String]) {
        guard let w = lines.first(where: { ready[$0] == nil }) else { return }
        make(w) { [weak self] d in
            guard let self, let d else { return }
            self.ready[w] = d
            self.prepare(lines)
        }
    }

    private func next() {
        guard !waiting.isEmpty else { return }
        let w = waiting.removeFirst()
        talking = w
        turn += 1
        let mine = turn
        if let d = ready[w] { play(d, w); return }
        var settled = false
        make(w) { [weak self] d in
            guard let self else { return }
            if let d { self.ready[w] = d }      // too late for this time, but there for the next
            guard self.turn == mine, !settled else { return }
            settled = true
            if let d { self.play(d, w) } else { self.speakPlainly(w) }
        }
        // Never stay silent because the louder version didn't arrive.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.turn == mine, !settled else { return }
            settled = true
            self.speakPlainly(w)
        }
    }

    private static let voice: AVSpeechSynthesisVoice? = {
        let all = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" && !$0.voiceTraits.contains(.isNoveltyVoice) }
        return all.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "en-US")
    }()

    private func utterance(_ w: String) -> AVSpeechUtterance {
        let u = AVSpeechUtterance(string: w)
        u.voice = CoachVoice.voice
        u.volume = 1
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        return u
    }

    private func make(_ w: String, _ then: @escaping @MainActor (Data?) -> Void) {
        let box = SoundBox()
        maker.write(utterance(w)) { piece in
            guard let b = piece as? AVAudioPCMBuffer else { return }
            if b.frameLength > 0 { box.add(b); return }
            guard let (x, rate) = box.take() else { return }
            let d = x.isEmpty ? nil : LoudSpeech.wav(LoudSpeech.boost(x, rate: rate), rate: Int(rate))
            DispatchQueue.main.async { MainActor.assumeIsolated { then(d) } }
        }
    }

    private func play(_ d: Data, _ w: String) {
        do {
            let p = try AVAudioPlayer(data: d)
            p.volume = 1
            p.delegate = self
            player = p
            guard p.play() else { speakPlainly(w); return }
            onSpeak?(w)
        } catch {
            EventLog.error(error, name: "tennis.voice")
            speakPlainly(w)
        }
    }

    private func speakPlainly(_ w: String) {
        EventLog.action("tennis.voice.plain", ["line": w])
        onSpeak?(w)
        plain.speak(utterance(w))
    }

    private func finished() {
        talking = nil
        next()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully ok: Bool) {
        let id = ObjectIdentifier(player)
        DispatchQueue.main.async { MainActor.assumeIsolated { if let p = self.player, ObjectIdentifier(p) == id { self.finished() } } }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { finished() }
}

/// Collects speech as it's made. The synthesizer hands it over on a thread of its own.
private final class SoundBox: @unchecked Sendable {
    private let lock = NSLock()
    private var x: [Float] = [], rate = 0.0, taken = false
    func add(_ b: AVAudioPCMBuffer) {
        let n = Int(b.frameLength), step = b.stride
        var new = [Float](repeating: 0, count: n)
        if let p = b.floatChannelData?[0] { for i in 0..<n { new[i] = p[i * step] } }
        else if let p = b.int16ChannelData?[0] { for i in 0..<n { new[i] = Float(p[i * step]) / 32768 } }
        else if let p = b.int32ChannelData?[0] { for i in 0..<n { new[i] = Float(p[i * step]) / 2_147_483_648 } }
        lock.withLock { x += new; rate = b.format.sampleRate }
    }
    func take() -> ([Float], Double)? { lock.withLock { if taken { return nil }; taken = true; return (x, rate) } }
}

/// Turns the phone all the way up for setup and back down afterwards. Apple gives
/// apps no volume setting, only its own slider, so this moves that slider. It's
/// left alone with headphones on, where full volume would hurt.
@MainActor
final class LoudVolume {
    static let shared = LoudVolume()
    fileprivate let slider = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 120, height: 30))
    private var before: Float?

    static var onSpeaker: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.allSatisfy { $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver }
    }

    func raise() {
        guard before == nil, LoudVolume.onSpeaker else { return }
        let was = AVAudioSession.sharedInstance().outputVolume
        guard was < 0.95, let s = find() else { return }
        before = was
        s.setValue(1, animated: false); s.sendActions(for: .valueChanged)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            EventLog.action("tennis.volume", ["was": was, "now": AVAudioSession.sharedInstance().outputVolume])
        }
    }
    func restore() {
        guard let v = before else { return }
        before = nil
        guard LoudVolume.onSpeaker, let s = find() else { return }
        s.setValue(v, animated: false); s.sendActions(for: .valueChanged)
    }
    /// Still too quiet to carry, so the person has to press the button.
    var tooQuiet: Bool { LoudVolume.onSpeaker && AVAudioSession.sharedInstance().outputVolume < 0.7 }
    private func find() -> UISlider? { slider.subviews.compactMap { $0 as? UISlider }.first }
}

/// Apple's slider has to be on screen to work, so it sits there unseen.
struct HiddenVolume: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.alpha = 0.011
        v.accessibilityElementsHidden = true
        v.addSubview(LoudVolume.shared.slider)
        return v
    }
    func updateUIView(_ v: UIView, context: Context) {}
}
