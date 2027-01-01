/// One of the phone's voices for reading replies aloud.
public struct Voice: Equatable {
    public var id, name, language: String
    /// 1 is the basic voice, 2 enhanced, 3 premium.
    public var quality: Int
    /// Bells, whispers and the like.
    public var novelty: Bool

    public init(id: String, name: String, language: String, quality: Int, novelty: Bool = false) {
        self.id = id; self.name = name; self.language = language; self.quality = quality; self.novelty = novelty
    }
}

public enum Voices {
    /// The voices that can read replies in this language, the most natural first:
    /// the first is used unless another was picked.
    public static func suitable(_ voices: [Voice], language: String, usual: String?) -> [Voice] {
        let family = language.prefix { $0 != "-" }
        // Eloquence and the old system voices are the ones that sound like a robot.
        let robots = ["com.apple.eloquence.", "com.apple.speech.synthesis."]
        func rank(_ voice: Voice) -> (Int, Int, Int) {
            (voice.quality, voice.language == language ? 1 : 0, voice.id == usual ? 1 : 0)
        }
        return voices
            .filter { voice in
                voice.language.prefix { $0 != "-" } == family && !voice.novelty
                    && !robots.contains { voice.id.hasPrefix($0) }
            }
            .sorted { rank($0) == rank($1) ? $0.name < $1.name : rank($0) > rank($1) }
    }
}
