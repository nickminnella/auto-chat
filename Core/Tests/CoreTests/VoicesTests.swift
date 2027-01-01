import Testing
@testable import Core

@Suite struct VoicesTests {
    private func voice(_ id: String, _ language: String = "en-US", quality: Int = 1, novelty: Bool = false) -> Voice {
        Voice(id: id, name: id, language: language, quality: quality, novelty: novelty)
    }

    @Test func testTheBestInstalledVoiceComesFirst() {
        let found = Voices.suitable([voice("compact"), voice("premium", quality: 3), voice("enhanced", quality: 2)],
                                    language: "en-US", usual: "compact")
        #expect(found.map(\.id) == ["premium", "enhanced", "compact"])
    }

    @Test func testTheirOwnAccentBeforeAnotherOfTheSameQuality() {
        let found = Voices.suitable([voice("british", "en-GB", quality: 2), voice("american", quality: 2),
                                     voice("better british", "en-GB", quality: 3), voice("french", "fr-FR", quality: 3)],
                                    language: "en-US", usual: nil)
        #expect(found.map(\.id) == ["better british", "american", "british"])
    }

    @Test func testAmongEqualsTheUsualOneLeadsAndJokeVoicesNeverShow() {
        let found = Voices.suitable([voice("Aaron"), voice("Samantha"), voice("Zarvox", novelty: true),
                                     voice("com.apple.eloquence.en-US.Eddy"), voice("com.apple.speech.synthesis.voice.Fred")],
                                    language: "en-US", usual: "Samantha")
        #expect(found.map(\.id) == ["Samantha", "Aaron"])
    }
}
