import Foundation

/// A spoken conversation as decisions: what was heard goes in, what to do about
/// it comes out. It knows nothing about microphones, so it can be tested.
public struct LiveTalk {
    /// What auto-chat is doing while they talk.
    public enum Doing: Equatable {
        case idle, working
        /// Waiting for Allow or Don't.
        case asking
        /// Waiting for Resume or Stop.
        case paused
    }

    public enum Move: Equatable {
        /// Stop reading out.
        case hush
        /// They have started telling a running task something: stop it.
        case interrupt
        /// A request. One heard while a task runs takes its place.
        case send(String)
        case stop
        case answer(Bool)
        /// A spoken yes allows nothing: a bystander or a video could say it.
        case tapToAllow
        /// That was no answer to a pause, which only they end.
        case stillPaused
        /// Begin a new transcript.
        case restart
    }

    /// This much silence ends what they were saying.
    public static let quiet: TimeInterval = 1.5

    /// What they are saying now.
    public private(set) var heard = ""
    private var changed = Date.distantPast
    /// The words being read out, in order, which the microphone may pick up.
    private var echo: [String] = []
    private var interrupted = false

    public init() {}

    /// `transcript` is everything recognised since the last restart, and
    /// `saying` what is being read out at the moment. With `onlyStop`, other sound
    /// is about and nothing but a word to stop is taken from it.
    public mutating func hear(_ transcript: String, at now: Date, saying: String?, doing: Doing,
                              onlyStop: Bool = false) -> [Move] {
        if let saying { echo = Self.words(saying) }
        var text = transcript
        if onlyStop {
            let tokens = transcript.split(whereSeparator: \.isWhitespace)
            guard let end = [2, 1].map({ tokens.suffix($0).joined(separator: " ") }).first(where: Self.isStop)
            else { return [] }
            text = end
        }
        // A word we can act on is theirs even when we are saying it too.
        if !Self.isCommand(text) {
            // A start that repeats us word for word is our own voice, not theirs.
            var tokens = text.split(whereSeparator: \.isWhitespace)[...]
            let all = Self.words(text)
            var ours = run(all[...])
            if ours > 1 || ours == all.count {
                while let token = tokens.first, Self.words(String(token)).count <= ours {
                    ours -= Self.words(String(token)).count
                    tokens.removeFirst()
                }
            }
            text = tokens.joined(separator: " ")
        }
        let words = Self.words(text)
        guard !words.isEmpty else { return [] }
        var moves: [Move] = []
        if saying != nil {
            // One unknown word, or mostly ours with some misheard, is our own voice.
            // A "not" we didn't say turns our words around, and is theirs.
            let denies = words.contains { Self.negations.contains($0) && !echo.contains($0) }
            guard Self.isCommand(text) || words.count > 1 && (denies || quoted(words) * 3 < words.count * 2)
            else { return [] }
            moves.append(.hush)
        }
        // The recogniser goes back to add punctuation, which is not them still talking.
        if Self.words(text) != Self.words(heard) { changed = now }
        heard = text
        // One word may be a cough heard as a word, unless it is a word to stop.
        if doing == .working, !interrupted, Self.words(text).count > 1 || Self.isStop(text) {
            interrupted = true
            moves.append(.interrupt)
        }
        return moves
    }

    /// Call often: this is what notices that they have finished.
    public mutating func tick(at now: Date, doing: Doing) -> [Move] {
        guard !heard.isEmpty, now.timeIntervalSince(changed) >= (Self.isStop(heard) ? 0.6 : Self.quiet) else { return [] }
        let text = heard, said = Self.words(text).joined(separator: " "), cutIn = interrupted
        forget()
        if Self.fillers.contains(said) { return [.restart] }
        // One word that did not interrupt the task does not replace it either.
        if doing == .working, !cutIn, !Self.isStop(text) { return [.restart] }
        if Self.isStop(text) { return doing == .idle ? [.restart] : [.restart, .stop] }
        switch doing {
        case .idle, .working: return [.restart, .send(text)]
        case .asking:
            if Self.noes.contains(said) { return [.restart, .answer(false)] }
            if Self.yeses.contains(said) { return [.restart, .tapToAllow] }
            return [.restart, .send(text)]
        case .paused:
            if Self.yeses.contains(said) || Self.resumes.contains(said) { return [.restart, .answer(true)] }
            if Self.noes.contains(said) { return [.restart, .stop] }
            // Nearby talk must not take the phone back from them.
            return [.restart, .stillPaused]
        }
    }

    /// How many of these, from the first, we said in the same order.
    private func run(_ words: ArraySlice<String>) -> Int {
        echo.indices.map { start in zip(echo[start...], words).prefix { $0 == $1 }.count }.max() ?? 0
    }

    /// How many of these are part of some stretch of two or more that we said.
    private func quoted(_ words: [String]) -> Int {
        var count = 0, index = 0
        while index < words.count {
            let length = run(words[index...])
            if length > 1 { count += length }
            index += max(length, 1)
        }
        return count
    }

    /// Drops what was being said, and what was being read out.
    public mutating func forget() { heard = ""; echo = []; interrupted = false }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func isStop(_ text: String) -> Bool { stops.contains(words(text).joined(separator: " ")) }

    private static func isCommand(_ text: String) -> Bool {
        let said = words(text).joined(separator: " ")
        return [stops, noes, yeses, resumes].contains { $0.contains(said) }
    }

    private static let stops: Set = ["stop", "stop it", "stop that", "stop now", "stop please", "please stop",
                                     "stop stop", "cancel", "cancel that", "never mind", "nevermind", "abort",
                                     "wait", "hold on"]
    private static let noes: Set = ["no", "nope", "dont", "no dont", "do not", "no thanks", "no thank you",
                                    "dont do that", "dont do it"]
    private static let yeses: Set = ["yes", "yeah", "yep", "yes please", "allow", "allow it", "go ahead", "do it",
                                     "ok", "okay", "sure", "confirm"]
    private static let resumes: Set = ["resume", "continue", "carry on", "go on", "keep going"]
    private static let negations: Set = ["dont", "not", "no", "never", "stop", "cancel"]
    private static let fillers: Set = ["um", "uh", "hmm", "mm", "er", "ah"]
}
