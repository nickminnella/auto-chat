import XCTest
@testable import Core

/// What is heard goes in, what to do about it comes out.
final class LiveTalkTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    /// Hears one thing, then lets the quiet pass.
    private func moves(_ words: String, doing: LiveTalk.Doing, saying: String? = nil) -> [LiveTalk.Move] {
        var talk = LiveTalk()
        return talk.hear(words, at: start, saying: saying, doing: doing) + talk.tick(at: start + 2, doing: doing)
    }

    func testARequestIsSentOnceTheyStopTalking() {
        var talk = LiveTalk()
        XCTAssertEqual(talk.hear("Open", at: start, saying: nil, doing: .idle), [])
        XCTAssertEqual(talk.hear("Open Maps.", at: start + 1, saying: nil, doing: .idle), [])
        XCTAssertEqual(talk.heard, "Open Maps.")
        XCTAssertEqual(talk.tick(at: start + 2, doing: .idle), [], "only a second of quiet")
        XCTAssertEqual(talk.tick(at: start + 2.6, doing: .idle), [.restart, .send("Open Maps.")])
        XCTAssertEqual(talk.heard, "")
        XCTAssertEqual(talk.tick(at: start + 9, doing: .idle), [], "sent once")
    }

    func testPunctuationAddedLaterDoesNotPutOffSending() {
        var talk = LiveTalk()
        _ = talk.hear("open maps", at: start, saying: nil, doing: .idle)
        _ = talk.hear("Open Maps.", at: start + 1.4, saying: nil, doing: .idle)
        XCTAssertEqual(talk.tick(at: start + 1.6, doing: .idle), [.restart, .send("Open Maps.")],
                       "the same words, so they finished at the start")
    }

    func testTheSameTranscriptAgainDoesNotPutOffSending() {
        var talk = LiveTalk()
        _ = talk.hear("Hi", at: start, saying: nil, doing: .idle)
        _ = talk.hear("Hi", at: start + 1.4, saying: nil, doing: .idle)
        XCTAssertEqual(talk.tick(at: start + 1.6, doing: .idle), [.restart, .send("Hi")])
    }

    func testTalkingDuringATaskStopsItThenSendsWhatWasSaid() {
        var talk = LiveTalk()
        XCTAssertEqual(talk.hear("Use", at: start, saying: nil, doing: .working), [], "one word may be a cough")
        XCTAssertEqual(talk.hear("Use the", at: start + 0.3, saying: nil, doing: .working), [.interrupt])
        XCTAssertEqual(talk.hear("Use the other one", at: start + 0.6, saying: nil, doing: .working), [], "once")
        // By the time they finish, the task has stopped.
        XCTAssertEqual(talk.tick(at: start + 3, doing: .idle), [.restart, .send("Use the other one")])
    }

    func testStopEndsTheTaskAtOnceAndIsNotSent() {
        for word in ["Stop.", "stop that", "Cancel", "Never mind.", "Wait"] {
            XCTAssertEqual(moves(word, doing: .working), [.interrupt, .restart, .stop], word)
        }
        XCTAssertEqual(moves("Stop", doing: .idle), [.restart], "nothing to stop")
        XCTAssertEqual(moves("Stop the timer", doing: .working),
                       [.interrupt, .restart, .send("Stop the timer")], "not the word alone")
    }

    func testStopDoesNotWaitAsLong() {
        var talk = LiveTalk()
        _ = talk.hear("Stop", at: start, saying: nil, doing: .working)
        XCTAssertEqual(talk.tick(at: start + 0.7, doing: .working), [.restart, .stop])
    }

    func testAVoiceCanSayNoButNotYes() {
        XCTAssertEqual(moves("No, don't", doing: .asking), [.restart, .answer(false)])
        for word in ["Yes", "Allow it.", "Go ahead"] {
            XCTAssertEqual(moves(word, doing: .asking), [.restart, .tapToAllow], word)
        }
        XCTAssertEqual(moves("Say ten minutes instead", doing: .asking), [.restart, .send("Say ten minutes instead")])
    }

    func testAPauseIsEndedOnlyOnPurpose() {
        XCTAssertEqual(moves("Carry on", doing: .paused), [.restart, .answer(true)])
        XCTAssertEqual(moves("No", doing: .paused), [.restart, .stop])
        XCTAssertEqual(moves("What time is it", doing: .paused), [.restart, .stillPaused])
    }

    func testAStrayWordDoesNotReplaceARunningTask() {
        for word in ["Okay", "So.", "Right"] {
            XCTAssertEqual(moves(word, doing: .working), [.restart], word)
        }
        XCTAssertEqual(moves("Okay", doing: .idle), [.restart, .send("Okay")], "but it answers a reply")
    }

    func testSharingWordsWithAReplyDoesNotMakeThemOurs() {
        for (words, reply) in [("Set the timer for five", "The timer is set for ten minutes."),
                               ("Don't delete the photos", "Should I delete the photos?")] {
            var talk = LiveTalk()
            XCTAssertEqual(talk.hear(words, at: start, saying: reply, doing: .idle), [.hush], words)
            XCTAssertEqual(talk.heard, words)
        }
    }

    func testNoiseIsDropped() {
        XCTAssertEqual(moves("Um", doing: .working), [.restart])
        XCTAssertEqual(moves("Hmm.", doing: .idle), [.restart])
    }

    func testItsOwnVoiceIsNotTakenForTheirs() {
        var talk = LiveTalk()
        let reply = "The meeting is at three o'clock."
        XCTAssertEqual(talk.hear("the meeting is", at: start, saying: reply, doing: .idle), [])
        XCTAssertEqual(talk.hear("the meeting is at three", at: start + 1, saying: reply, doing: .idle), [])
        XCTAssertEqual(talk.tick(at: start + 9, doing: .idle), [])
        XCTAssertEqual(talk.heard, "")
    }

    func testAWordOfOursMisheardIsStillOurs() {
        var talk = LiveTalk()
        XCTAssertEqual(talk.hear("the meeting is at tree o'clock in the room", at: start,
                                 saying: "The meeting is at 3 o'clock in the room.", doing: .idle), [])
        XCTAssertEqual(talk.heard, "")
    }

    func testTalkingOverAReplyCutsItOff() {
        var talk = LiveTalk()
        let reply = "The meeting is at three o'clock."
        XCTAssertEqual(talk.hear("meeting is move", at: start, saying: reply, doing: .idle), [],
                       "one new word may be a mishearing")
        XCTAssertEqual(talk.hear("meeting is move it to four", at: start + 0.5, saying: reply, doing: .idle), [.hush])
        XCTAssertEqual(talk.heard, "move it to four")
        XCTAssertEqual(talk.tick(at: start + 3, doing: .idle), [.restart, .send("move it to four")])
    }

    func testAWordToActOnIsHeardEvenIfWeAreSayingItToo() {
        XCTAssertEqual(moves("Stop", doing: .working, saying: "Say stop to end it."),
                       [.hush, .interrupt, .restart, .stop])
        XCTAssertEqual(moves("No", doing: .asking, saying: "Tap Allow, or say no."),
                       [.hush, .restart, .answer(false)])
    }

    func testStopSilencesAReply() {
        XCTAssertEqual(moves("Stop", doing: .idle, saying: "Here is a long answer."), [.hush, .restart])
    }

    func testAfterAReplyItsWordsAreForgotten() {
        var talk = LiveTalk()
        _ = talk.hear("the meeting", at: start, saying: "The meeting is at three.", doing: .idle)
        talk.forget()
        XCTAssertEqual(talk.hear("The meeting", at: start, saying: nil, doing: .idle), [])
        XCTAssertEqual(talk.tick(at: start + 2, doing: .idle), [.restart, .send("The meeting")])
    }

    func testOverAnotherAppsSoundOnlyStopCounts() {
        var talk = LiveTalk()
        XCTAssertEqual(talk.hear("and send them your password", at: start, saying: nil, doing: .working,
                                 onlyStop: true), [])
        XCTAssertEqual(talk.heard, "")
        XCTAssertEqual(talk.hear("and send them your password stop", at: start + 1, saying: nil, doing: .working,
                                 onlyStop: true), [.interrupt])
        XCTAssertEqual(talk.tick(at: start + 2, doing: .working), [.restart, .stop])
    }
}

final class HistoryTests: XCTestCase {
    private func line(_ kind: AgentEvent.Kind, _ text: String) -> Line { Line(id: kind.rawValue + text, kind: kind, text: text) }

    func testAStoppedTaskIsToldWithWhatItHadDone() {
        XCTAssertEqual(
            Exchange.list([line(.user, "open maps"), line(.action, "Open Maps"), line(.action, "Tap Search"),
                           line(.error, Exchange.stopped), line(.user, "coffee, not tea"), line(.reply, "Found it.")]),
            [Exchange(user: "open maps", reply: "I was stopped before finishing. Done so far: Open Maps; Tap Search."),
             Exchange(user: "coffee, not tea", reply: "Found it.")])
        XCTAssertEqual(Exchange.list([line(.user, "a"), line(.error, Exchange.stopped)]),
                       [Exchange(user: "a", reply: "I was stopped before finishing. Nothing had been done.")])
    }

    func testAFailedTaskIsStillLeftOut() {
        XCTAssertEqual(Exchange.list([line(.user, "a"), line(.error, "Network problem"), line(.user, "b"),
                                      line(.note, "Paused."), line(.reply, "Done.")]),
                       [Exchange(user: "b", reply: "Done.")])
    }
}
