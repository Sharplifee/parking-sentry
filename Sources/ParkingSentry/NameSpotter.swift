import Foundation
import NaturalLanguage

/// Listens to the running transcript for people's names being said out loud.
///
/// "Hey Mike!", "this is Sarah", "I'm Dave" — when someone greets, introduces or
/// is introduced, their name is almost always spoken within a few seconds of their
/// face being in front of the camera. This turns those moments into hearings that
/// face memory can tie to whoever was in view.
///
/// Works from the *partial* transcript, not finished sentences. On a continuous
/// stream the speech framework rarely marks anything final before its own one
/// minute rollover, so waiting for finals would mean binding a name heard now to
/// whoever happened to be in view up to fifty seconds later.
///
/// Everything here runs on the phone: the transcript comes from on-device
/// recognition and the name tagging is Apple's on-device NaturalLanguage tagger.
final class NameSpotter: @unchecked Sendable {

    static let shared = NameSpotter()

    struct Hearing {
        let name: String
        let at: Date
        /// 1 for a name heard in passing, 2 for a self-introduction or an
        /// explicit introduction, which are far less ambiguous about who it is.
        let strength: Float
    }

    private let queue = DispatchQueue(label: "names.spotter")
    /// NLTagger is documented as not thread-safe; it is only ever touched on
    /// `queue`.
    private let tagger = NLTagger(tagSchemes: [.nameType])
    private let lock = NSLock()
    private var pending: [Hearing] = []

    /// How many times each name has already been counted in the current
    /// recognition task's transcript. A partial is re-sent every time a word is
    /// added, so the same "Mike" would otherwise be heard twenty times.
    private var counted: [String: Int] = [:]
    private var lastPrefix = ""

    /// Called by SpeechHub for every partial result.
    func ingest(_ transcript: String) {
        queue.async { [weak self] in self?.scan(transcript) }
    }

    /// A fresh recognition task starts its transcript from empty.
    func newTask() {
        queue.async { [weak self] in
            self?.counted.removeAll()
            self?.lastPrefix = ""
        }
    }

    /// Everything heard since the last call, oldest first.
    func drain() -> [Hearing] {
        lock.lock(); defer { lock.unlock() }
        let out = pending
        pending.removeAll()
        return out
    }

    // MARK: - Scanning

    private func scan(_ transcript: String) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // The recogniser sometimes rewrites earlier words as context arrives. If
        // the new partial is not a continuation of the last, it is a revision or a
        // new utterance — recount from scratch rather than double-count.
        if !text.hasPrefix(lastPrefix.prefix(max(0, lastPrefix.count - 24))) {
            counted.removeAll()
        }
        lastPrefix = text

        var found: [String: (count: Int, strength: Float)] = [:]

        // 1. Introductions — the strongest signal there is.
        for (name, strength) in introductions(in: text) {
            let key = name.lowercased()
            let prior = found[key]
            found[key] = ((prior?.count ?? 0) + 1, max(prior?.strength ?? 0, strength))
        }

        // 2. Any other personal name the tagger recognises.
        tagger.string = text
        let options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .joinNames]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word,
                             scheme: .nameType, options: options) { tag, range in
            guard tag == .personalName else { return true }
            let raw = String(text[range])
            guard let name = NameSpotter.clean(raw) else { return true }
            let key = name.lowercased()
            if found[key] == nil { found[key] = (0, 1) }
            // Count tagger hits too, but never below an introduction's count.
            found[key]!.count = max(found[key]!.count, occurrences(of: name, in: text))
            return true
        }

        let now = Date()
        var fresh: [Hearing] = []
        for (key, hit) in found {
            let before = counted[key] ?? 0
            guard hit.count > before else { continue }
            counted[key] = hit.count
            let display = key.split(separator: " ")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
            fresh.append(Hearing(name: display, at: now, strength: hit.strength))
        }
        guard !fresh.isEmpty else { return }

        lock.lock()
        pending.append(contentsOf: fresh)
        if pending.count > 50 { pending.removeFirst(pending.count - 50) }
        lock.unlock()
        for h in fresh {
            EventLog.action("faces.name.heard", ["name": h.name, "strength": h.strength])
        }
    }

    /// "I'm Mike", "my name is Mike", "this is Mike", "meet Mike", "hey Mike".
    private func introductions(in text: String) -> [(String, Float)] {
        let patterns: [(String, Float)] = [
            (#"\b(?:i'm|i am|my name is|my name's|name's|call me)\s+([A-Z][a-z]{1,15})"#, 2),
            (#"\b(?:this is|meet|say hi to|say hello to)\s+([A-Z][a-z]{1,15})"#, 2),
            (#"\b(?:hey|hi|hello|yo|sup|morning|evening|thanks|bye)\s*,?\s+([A-Z][a-z]{1,15})\b"#, 1),
        ]
        var out: [(String, Float)] = []
        for (pattern, strength) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            else { continue }
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard m.numberOfRanges > 1 else { continue }
                let raw = ns.substring(with: m.range(at: 1))
                // Case-insensitive on the lead-in, but the name itself has to be
                // capitalised — the recogniser capitalises names, and requiring it
                // is what stops "this is great" yielding a person called Great.
                guard raw.first?.isUppercase == true,
                      let name = NameSpotter.clean(raw) else { continue }
                out.append((name, strength))
            }
        }
        return out
    }

    private func occurrences(of name: String, in text: String) -> Int {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return 1 }
        return max(1, regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)))
    }

    /// Words the recogniser capitalises that are not anybody's name here.
    private static let notNames: Set<String> = [
        "i", "im", "god", "siri", "alexa", "hey", "okay", "ok", "yes", "no", "yeah",
        "mom", "dad", "mum", "bro", "dude", "man", "guys", "sir", "maam", "buddy",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december", "christmas", "jesus",
        "great", "good", "fine", "here", "there", "back", "home", "sorry", "sure",
        "going", "doing", "just", "not", "so", "really", "gonna", "the", "a",
    ]

    private static func clean(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard trimmed.count >= 2, trimmed.count <= 30 else { return nil }
        guard trimmed.allSatisfy({ $0.isLetter || $0 == " " || $0 == "-" || $0 == "'" })
        else { return nil }
        let first = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
        guard !notNames.contains(first.lowercased().replacingOccurrences(of: "'", with: ""))
        else { return nil }
        return trimmed
    }
}
