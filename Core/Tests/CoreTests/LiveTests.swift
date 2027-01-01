import Foundation
import Testing
@testable import Core

/// What is heard goes in, what to do about it comes out.
@Suite(.serialized) final class LiveTalkTests {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    /// Hears one thing, then lets the quiet pass.
    private func moves(_ words: String, doing: LiveTalk.Doing, saying: String? = nil) -> [LiveTalk.Move] {
        var talk = LiveTalk()
        return talk.hear(words, at: start, saying: saying, doing: doing) + talk.tick(at: start + 2, doing: doing)
    }

    @Test func testARequestIsSentOnceTheyStopTalking() {
        var talk = LiveTalk()
        #expect(talk.hear("Open", at: start, saying: nil, doing: .idle) == [])
        #expect((talk.hear("Open Maps.", at: start + 1, saying: nil, doing: .idle)) == [])
        #expect(talk.heard == "Open Maps.")
        #expect((talk.tick(at: start + 2, doing: .idle)) == [], "only a second of quiet")
        #expect((talk.tick(at: start + 2.6, doing: .idle)) == [.restart, .send("Open Maps.")])
        #expect(talk.heard == "")
        #expect((talk.tick(at: start + 9, doing: .idle)) == [], "sent once")
    }

    @Test func testPunctuationAddedLaterDoesNotPutOffSending() {
        var talk = LiveTalk()
        _ = talk.hear("open maps", at: start, saying: nil, doing: .idle)
        _ = talk.hear("Open Maps.", at: start + 1.4, saying: nil, doing: .idle)
        #expect((talk.tick(at: start + 1.6, doing: .idle)) == [.restart, .send("Open Maps.")], "the same words, so they finished at the start")
    }

    @Test func testTheSameTranscriptAgainDoesNotPutOffSending() {
        var talk = LiveTalk()
        _ = talk.hear("Hi", at: start, saying: nil, doing: .idle)
        _ = talk.hear("Hi", at: start + 1.4, saying: nil, doing: .idle)
        #expect((talk.tick(at: start + 1.6, doing: .idle)) == [.restart, .send("Hi")])
    }

    @Test func testTalkingDuringATaskStopsItThenSendsWhatWasSaid() {
        var talk = LiveTalk()
        #expect(talk.hear("Use", at: start, saying: nil, doing: .working) == [], "one word may be a cough")
        #expect((talk.hear("Use the", at: start + 0.3, saying: nil, doing: .working)) == [.interrupt])
        #expect((talk.hear("Use the other one", at: start + 0.6, saying: nil, doing: .working)) == [], "once")
        // By the time they finish, the task has stopped.
        #expect((talk.tick(at: start + 3, doing: .idle)) == [.restart, .send("Use the other one")])
    }

    @Test func testStopEndsTheTaskAtOnceAndIsNotSent() {
        for word in ["Stop.", "stop that", "Cancel", "Never mind.", "Wait"] {
            #expect(moves(word, doing: .working) == [.interrupt, .restart, .stop], "\(word)")
        }
        #expect(moves("Stop", doing: .idle) == [.restart], "nothing to stop")
        #expect(moves("Stop the timer", doing: .working) == [.interrupt, .restart, .send("Stop the timer")], "not the word alone")
    }

    @Test func testStopDoesNotWaitAsLong() {
        var talk = LiveTalk()
        _ = talk.hear("Stop", at: start, saying: nil, doing: .working)
        #expect((talk.tick(at: start + 0.7, doing: .working)) == [.restart, .stop])
    }

    @Test func testAVoiceCanSayNoButNotYes() {
        #expect(moves("No, don't", doing: .asking) == [.restart, .answer(false)])
        for word in ["Yes", "Allow it.", "Go ahead"] {
            #expect(moves(word, doing: .asking) == [.restart, .tapToAllow], "\(word)")
        }
        #expect(moves("Say ten minutes instead", doing: .asking) == [.restart, .send("Say ten minutes instead")])
    }

    @Test func testAPauseIsEndedOnlyOnPurpose() {
        #expect(moves("Carry on", doing: .paused) == [.restart, .answer(true)])
        #expect(moves("No", doing: .paused) == [.restart, .stop])
        #expect((moves("What time is it", doing: .paused)) == [.restart, .stillPaused])
    }

    @Test func testAStrayWordDoesNotReplaceARunningTask() {
        for word in ["Okay", "So.", "Right"] {
            #expect(moves(word, doing: .working) == [.restart], "\(word)")
        }
        #expect(moves("Okay", doing: .idle) == [.restart, .send("Okay")], "but it answers a reply")
    }

    @Test func testSharingWordsWithAReplyDoesNotMakeThemOurs() {
        for (words, reply) in [("Set the timer for five", "The timer is set for ten minutes."),
                               ("Don't delete the photos", "Should I delete the photos?")] {
            var talk = LiveTalk()
            #expect(talk.hear(words, at: start, saying: reply, doing: .idle) == [.hush], "\(words)")
            #expect(talk.heard == words)
        }
    }

    @Test func testNoiseIsDropped() {
        #expect(moves("Um", doing: .working) == [.restart])
        #expect(moves("Hmm.", doing: .idle) == [.restart])
    }

    @Test func testItsOwnVoiceIsNotTakenForTheirs() {
        var talk = LiveTalk()
        let reply = "The meeting is at three o'clock."
        #expect(talk.hear("the meeting is", at: start, saying: reply, doing: .idle) == [])
        #expect((talk.hear("the meeting is at three", at: start + 1, saying: reply, doing: .idle)) == [])
        #expect((talk.tick(at: start + 9, doing: .idle)) == [])
        #expect(talk.heard == "")
    }

    @Test func testAWordOfOursMisheardIsStillOurs() {
        var talk = LiveTalk()
        #expect((talk.hear("the meeting is at tree o'clock in the room", at: start,
                                 saying: "The meeting is at 3 o'clock in the room.", doing: .idle)) == [])
        #expect(talk.heard == "")
    }

    @Test func testTalkingOverAReplyCutsItOff() {
        var talk = LiveTalk()
        let reply = "The meeting is at three o'clock."
        #expect((talk.hear("meeting is move", at: start, saying: reply, doing: .idle)) == [], "one new word may be a mishearing")
        #expect((talk.hear("meeting is move it to four", at: start + 0.5, saying: reply, doing: .idle)) == [.hush])
        #expect(talk.heard == "move it to four")
        #expect((talk.tick(at: start + 3, doing: .idle)) == [.restart, .send("move it to four")])
    }

    @Test func testAWordToActOnIsHeardEvenIfWeAreSayingItToo() {
        #expect(moves("Stop", doing: .working, saying: "Say stop to end it.") == [.hush, .interrupt, .restart, .stop])
        #expect(moves("No", doing: .asking, saying: "Tap Allow, or say no.") == [.hush, .restart, .answer(false)])
    }

    @Test func testStopSilencesAReply() {
        #expect((moves("Stop", doing: .idle, saying: "Here is a long answer.")) == [.hush, .restart])
    }

    @Test func testAfterAReplyItsWordsAreForgotten() {
        var talk = LiveTalk()
        _ = talk.hear("the meeting", at: start, saying: "The meeting is at three.", doing: .idle)
        talk.forget()
        #expect(talk.hear("The meeting", at: start, saying: nil, doing: .idle) == [])
        #expect((talk.tick(at: start + 2, doing: .idle)) == [.restart, .send("The meeting")])
    }

    @Test func testOverAnotherAppsSoundOnlyStopCounts() {
        var talk = LiveTalk()
        #expect(talk.hear("and send them your password", at: start, saying: nil, doing: .working,
                                 onlyStop: true) == [])
        #expect(talk.heard == "")
        #expect((talk.hear("and send them your password stop", at: start + 1, saying: nil, doing: .working,
                                 onlyStop: true)) == [.interrupt])
        #expect((talk.tick(at: start + 2, doing: .working)) == [.restart, .stop])
    }
}

@Suite(.serialized) final class HistoryTests {
    private func line(_ kind: AgentEvent.Kind, _ text: String) -> Line { Line(id: kind.rawValue + text, kind: kind, text: text) }

    @Test func testAStoppedTaskIsToldWithWhatItHadDone() {
        #expect(Exchange.list([line(.user, "open maps"), line(.action, "Open Maps"), line(.action, "Tap Search"),
                           line(.error, Exchange.stopped), line(.user, "coffee, not tea"), line(.reply, "Found it.")]) == [Exchange(user: "open maps", reply: "I was stopped before finishing. Done so far: Open Maps; Tap Search."),
             Exchange(user: "coffee, not tea", reply: "Found it.")])
        #expect(Exchange.list([line(.user, "a"), line(.error, Exchange.stopped)]) == [Exchange(user: "a", reply: "I was stopped before finishing. Nothing had been done.")])
    }

    @Test func testAFailedTaskIsStillLeftOut() {
        #expect(Exchange.list([line(.user, "a"), line(.error, "Network problem"), line(.user, "b"),
                                      line(.note, "Paused."), line(.reply, "Done.")]) == [Exchange(user: "b", reply: "Done.")])
    }
}
