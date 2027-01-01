import Foundation
import Testing
@testable import Core

@Suite(.serialized) final class StreamTests {
    @Test func testBuildsTextToolAndThinkingBlocks() throws {
        var s = StreamAccumulator()
        var text = "", notes: [String] = []
        s.onText = { text += $0 }
        s.onNote = { notes.append($0) }
        for line in [
            "event: message_start", #"data: {"type":"message_start","message":{}}"#,
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Opening Settings."}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}"#,
            #"data: {"type":"content_block_stop","index":0}"#,
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"#,
            #"data: {"type":"content_block_stop","index":1}"#,
            #"data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"t1","name":"tap","input":{}}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"elem"}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"ent\": 3}"}}"#,
            #"data: {"type":"content_block_stop","index":2}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#,
            #"data: {"type":"message_stop"}"#,
        ] { s.feed(line: line) }
        let turn = try s.turn()
        #expect(turn.stopReason == "tool_use")
        #expect(turn.content.count == 3)
        #expect((turn.content[0]["signature"] as? String) == "sig")
        #expect(((turn.content[2]["input"] as? [String: Any])?["element"] as? Int) == 3)
        #expect(text == "Hi")
        #expect(notes == ["Opening Settings."])
    }

    @Test func testCutOffStreamThrows() {
        var s = StreamAccumulator()
        s.feed(line: #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        #expect(throws: (any Error).self) { try s.turn() }
    }

    @Test func testErrorEventThrows() {
        var s = StreamAccumulator()
        s.feed(line: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        do {
            _ = try s.turn()
            Issue.record("expected an error")
        } catch {
            #expect((error as? ModelError) == ModelError("Overloaded"))
        }
    }
}

@Suite(.serialized) final class HelperTests {
    @Test func testRiskyWordsMatchWholeWordsOnly() {
        #expect(Safety.isRisky(label: "Send"))
        #expect(Safety.isRisky(label: "Delete Note"))
        #expect(Safety.isRisky(label: "Place Order · $12"))
        #expect(!(Safety.isRisky(label: "Settings")))
        #expect(!(Safety.isRisky(label: "Postcode")))
        #expect(!(Safety.isRisky(label: "Display & Brightness")))
    }

    @Test func testAppNames() {
        #expect(AppCatalog.resolve("Settings") == "com.apple.Preferences")
        #expect(AppCatalog.resolve("the maps") == nil)
        #expect(AppCatalog.resolve("Spotify app") == "com.spotify.client")
        #expect(AppCatalog.resolve("com.example.thing") == "com.example.thing")
        #expect(AppCatalog.resolve("My Bank", installed: ["My Bank": "com.bank.app"]) == "com.bank.app")
        #expect(AppCatalog.resolve("zzz") == nil)
        let phone = ["Muse": "com.facebook.hatch", "Cash App": "cash.app", "Cashew": "cashew",
                     "Booking.com": "booking", "Notesy": "notesy"]
        #expect(AppCatalog.resolve("muse app", installed: phone) == "com.facebook.hatch")
        #expect(AppCatalog.resolve("Cash App", installed: phone) == "cash.app")
        #expect(AppCatalog.resolve("Booking.com", installed: phone) == "booking")
        // An installed app wins over a built-in one that only starts the same way.
        #expect(AppCatalog.resolve("note", installed: phone) == "notesy")
        #expect(AppCatalog.resolve("notes", installed: phone) == "com.apple.mobilenotes")
    }

    @Test func testHTTPWaitsForTheWholeBody() {
        let head = "POST /run HTTP/1.1\r\nX-Test: s\r\nContent-Length: 4\r\n\r\n"
        #expect((HTTPRequest.parse(Data((head + "ab").utf8))) == nil)
        let request = HTTPRequest.parse(Data((head + "abcd").utf8))
        #expect(request?.path == "/run")
        #expect(request?.headers["x-test"] == "s")
        #expect(request?.body == Data("abcd".utf8))
    }

    @Test func testScreenTextAndHitTest() {
        let state = ScreenState(app: "Settings", width: 402, height: 874, elements: [
            ScreenElement(type: "Cell", label: "Wi-Fi", value: "Home", x: 0, y: 100, width: 402, height: 44),
            ScreenElement(type: "Button", label: "Info", x: 350, y: 110, width: 24, height: 24),
        ])
        #expect(state.text.contains("[1] Cell \"Wi-Fi\" = \"Home\" @201,122"))
        #expect(state.element(atX: 360, y: 120)?.label == "Info")
    }
}

private final class FakeModel: ModelClient {
    var turns: [ModelTurn]
    var requests: [[String: Any]] = []
    /// Runs while the model is "thinking", given how many turns came before.
    var thinking: (Int) -> Void = { _ in }
    init(_ turns: [ModelTurn]) { self.turns = turns }
    func send(_ request: [String: Any], betas: [String],
              onText: @escaping (String) -> Void, onNote: @escaping (String) -> Void) throws -> ModelTurn {
        thinking(requests.count)
        requests.append(request)
        return turns.removeFirst()
    }
}

private final class FakeDriver: PhoneDriver {
    var log: [String] = []
    var readsEverything = true
    let ownApp = "dev.autochat.example.autochat"
    var state = ScreenState(app: "Messages (com.apple.MobileSMS)", width: 402, height: 874, elements: [
        ScreenElement(type: "TextField", label: "Message", x: 20, y: 800, width: 300, height: 40),
        ScreenElement(type: "Button", label: "Send", x: 340, y: 800, width: 40, height: 40),
        ScreenElement(type: "Image", label: "arrow.up", x: 345, y: 805, width: 30, height: 30),
        ScreenElement(type: "StaticText", label: "Hello", x: 20, y: 100, width: 100, height: 20),
    ])
    /// Set when the app in front is no longer the one the screen was read from.
    var front: String??
    var frontApp: String? { front ?? state.app.split(separator: "(").last.map { String($0.dropLast()) } }
    var popUp = false
    /// iOS puts one of its own pop-ups over the app.
    func raise(_ title: String, _ button: String) {
        popUp = true
        front = .some("com.apple.springboard")
        state = ScreenState(app: "Home screen (com.apple.springboard)", width: 402, height: 874, elements: [
            ScreenElement(type: "Text", label: title, x: 60, y: 300, width: 280, height: 60),
            ScreenElement(type: "Button", label: button, x: 60, y: 400, width: 280, height: 40),
        ])
    }
    var reads = 0
    var onTap: () -> Void = {}
    var steadied = 0
    func steady() { steadied += 1 }
    var onWait: () -> Void = {}
    var onRead: () -> Void = {}
    func screen(withImage: Bool) -> ScreenState { reads += 1; onRead(); return state }
    func openApp(_ name: String) throws -> String { log.append("open \(name)"); return "Opened \(name)." }
    func tap(x: Int, y: Int, long: Bool) { log.append("tap \(x),\(y)"); onTap() }
    func tapKeys(_ points: [(x: Int, y: Int)]) {
        log.append("keys " + points.map { "\($0.x),\($0.y)" }.joined(separator: " "))
    }
    func type(_ text: String, submit: Bool) throws { log.append("type \(text) \(submit)") }
    func scroll(_ direction: ScrollDirection) { log.append("scroll \(direction)") }
    func openURL(_ url: URL) throws { log.append("url \(url)") }
    func drag(_ points: [(x: Int, y: Int)], hold: Bool) {
        log.append("drag " + points.map { "\($0.x),\($0.y)" }.joined(separator: " ") + (hold ? " hold" : ""))
    }
    var typed: String?
    func focusedText() -> String? { typed }
    func clearText() throws { log.append("clear") }
    func paste() throws { log.append("paste") }
    func pressHome() { log.append("home") }
    func returnToChat() { log.append("return"); front = .some(ownApp) }
    func resume(_ app: String?) { log.append("resume") }
    func wait(seconds: Double) { onWait() }
}

private final class FakeSink: AgentSink {
    var isCancelled = false
    var events: [(AgentEvent.Kind, String)] = []
    var questions: [String] = []
    var answer = false
    func emit(_ kind: AgentEvent.Kind, _ text: String) { events.append((kind, text)) }
    func streaming(_ partial: String) {}
    var onAsk: () -> Void = {}
    func ask(_ question: String) -> Bool { questions.append(question); onAsk(); return answer }
    var pauses = 0
    var resumes = true
    var onPause: () -> Void = {}
    func pause(_ reason: String) -> Bool { pauses += 1; onPause(); return resumes }
}

private func use(_ name: String, _ input: [String: Any], id: String = "t") -> ModelTurn {
    ModelTurn(content: [["type": "tool_use", "id": id, "name": name, "input": input]], stopReason: "tool_use")
}
private func say(_ text: String) -> ModelTurn {
    ModelTurn(content: [["type": "text", "text": text]], stopReason: "end_turn")
}

/// A way through Settings: each tap brings the next screen.
private func settings(_ driver: FakeDriver) {
    func page(_ elements: [(String, String, Int)]) -> ScreenState {
        ScreenState(app: "Settings (com.apple.Preferences)", width: 402, height: 874, elements: elements.map {
            ScreenElement(type: $0.0, label: $0.1, x: 20, y: $0.2, width: 300, height: 40)
        })
    }
    var later = [page([("Heading", "General", 60), ("Button", "About", 200)]), page([("Heading", "About", 60)])]
    driver.state = page([("Heading", "Settings", 60), ("Button", "General", 300)])
    driver.onTap = { if !later.isEmpty { driver.state = later.removeFirst() } }
}

private func told(_ model: FakeModel) -> String {
    let messages = model.requests.last!["messages"] as! [[String: Any]]
    let result = (messages.last!["content"] as! [[String: Any]])[0]
    return (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? result["content"] as? String ?? ""
}

@Suite(.serialized) final class TapByNameTests {
    private func run(_ turn: ModelTurn, setup: (FakeDriver) -> Void = settings) throws -> (FakeModel, FakeDriver, FakeSink) {
        let model = FakeModel([turn, say("Done.")]), driver = FakeDriver(), sink = FakeSink()
        setup(driver)
        try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "say hi", apiKey: "k", model: "m"))
        return (model, driver, sink)
    }

    @Test func testAKnownWayIsWalkedInOneTurn() throws {
        let (model, driver, _) = try run(use("open_app", ["name": "Settings", "then": ["general", "About"]]))
        #expect(driver.log == ["open Settings", "tap 170,320", "tap 170,220"])
        #expect(model.requests.count == 2)
        #expect(told(model).hasPrefix("Opened Settings. Tapped general, then About."))
        #expect(told(model).contains("About"))
        // Nothing is read for a name, or handed back, while screens are still sliding.
        #expect(driver.steadied == 3)
    }

    @Test func testItStopsAtANameThatIsNotThere() throws {
        let (model, driver, _) = try run(use("tap", ["labels": ["General", "Nope", "About"]]))
        #expect(driver.log == ["tap 170,320"])
        #expect(told(model).hasPrefix("Tapped 1 of 3, then stopped because “Nope” is not on this screen."))
        // The screen it got to comes back with the news.
        #expect(told(model).contains("[2] Button \"About\""))
    }

    @Test func testARiskyNameStillAsks() throws {
        let (model, driver, sink) = try run(use("tap", ["labels": ["Send"]]), setup: { _ in })
        #expect(sink.questions == ["Tap “Send” in Messages?"])
        #expect(driver.log == [])
        #expect(told(model).contains("The user said no."))
    }

    @Test func testTwoThingsWithOneNameAreNotGuessedBetween() throws {
        let (model, driver, _) = try run(use("tap", ["labels": ["Edit"]]), setup: { driver in
            driver.state.elements = [ScreenElement(type: "Button", label: "Edit", x: 20, y: 100, width: 60, height: 30),
                                     ScreenElement(type: "Button", label: "Edit", x: 20, y: 400, width: 60, height: 30)]
        })
        #expect(driver.log == [])
        #expect(told(model).contains("more than one thing here is called “Edit”"))
    }

    @Test func testItStopsWhenATapBringsUpAnotherApp() throws {
        let (model, driver, _) = try run(use("tap", ["labels": ["General", "About"]]), setup: { driver in
            settings(driver)
            let next = driver.onTap
            driver.onTap = { next(); driver.front = .some("com.apple.mobilesafari") }
        })
        #expect(driver.log == ["tap 170,320"])
        #expect(told(model).hasPrefix("Tapped 1 of 2, then stopped because another app came up."))
    }
}

@Suite(.serialized) final class AgentTests {
    private func run(_ turns: [ModelTurn], answer: Bool = false, confirm: Bool = true) throws -> (String, FakeModel, FakeDriver, FakeSink) {
        let model = FakeModel(turns), driver = FakeDriver(), sink = FakeSink()
        sink.answer = answer
        let agent = Agent(model: model, driver: driver, sink: sink)
        let reply = try agent.run(RunRequest(task: "say hi", apiKey: "k", model: "claude-opus-5-6", askBeforeSending: confirm))
        return (reply, model, driver, sink)
    }

    @Test func testRunsToolsThenReplies() throws {
        let (reply, model, driver, sink) = try run([use("open_app", ["name": "Messages"]), say("Done it.")])
        #expect(reply == "Done it.")
        #expect(driver.log == ["open Messages"])
        #expect(sink.events.map(\.1) == ["Open Messages", "Done it."])
        let messages = model.requests[1]["messages"] as! [[String: Any]]
        #expect(messages.count == 3)
        #expect((messages[1]["role"] as? String) == "assistant")
    }

    @Test func testATapOnSomethingUnreadAsksInAChatApp() throws {
        for reads in [true, false] {
            let model = FakeModel([use("look", [:]), use("tap", ["x": 380, "y": 500]), say("Done.")])
            let driver = FakeDriver(), sink = FakeSink()
            driver.readsEverything = reads
            try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "say hi", apiKey: "k", model: "m"))
            #expect(sink.questions == (reads ? [] : ["Tap 380,500 in Messages?"]))
            #expect(driver.log == (reads ? ["tap 380,500"] : []))
        }
    }

    @Test func testRiskyTapIsBlockedWhenDenied() throws {
        let (_, model, driver, sink) = try run([use("look", [:]), use("tap", ["element": 2]), say("Not sent.")])
        #expect(driver.log == [])
        #expect(sink.questions == ["Tap “Send” in Messages?"])
        let messages = model.requests[2]["messages"] as! [[String: Any]]
        let result = (messages.last!["content"] as! [[String: Any]])[0]
        #expect((result["is_error"] as? Bool) == true)
    }

    @Test func testIconInsideRiskyButtonStillAsks() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("tap", ["element": 3]), say("ok")])
        #expect(driver.log == [])
        #expect(sink.questions.count == 1)
    }

    @Test func testRiskyTapByCoordinatesAsksAndRunsWhenAllowed() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("tap", ["x": 360, "y": 820]), say("Sent.")], answer: true)
        #expect(sink.questions.count == 1)
        #expect(driver.log == ["resume", "tap 360,820"])
    }

    @Test func testSubmitInMessagingAppAsks() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("type_text", ["text": "hi", "submit": true]), say("ok")])
        #expect(sink.questions == ["Send “hi” in Messages?"])
        #expect(driver.log == [])
    }

    @Test func testNewlineInTypedTextCountsAsSending() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("type_text", ["text": "hi\n"]), say("ok")])
        #expect(sink.questions.count == 1)
        #expect(driver.log == [])
    }

    @Test func testCannotOperateItsOwnApp() throws {
        let driver = FakeDriver(), sink = FakeSink()
        driver.state.app = "Auto-Chat (\(driver.ownApp))"
        let model = FakeModel([use("look", [:]), use("tap", ["element": 4]), use("type_text", ["text": "x"]), say("ok")])
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        #expect(driver.log == [])
    }

    /// Runs one task on a phone set up by `prepare`; every question is refused.
    private func attempt(_ turns: [ModelTurn], task: String = "say hi", confirm: Bool = true,
                         prepare: (FakeDriver, FakeSink) -> Void = { _, _ in }) throws -> (FakeDriver, FakeSink) {
        let driver = FakeDriver(), sink = FakeSink()
        prepare(driver, sink)
        _ = try Agent(model: FakeModel(turns + [say("ok")]), driver: driver, sink: sink)
            .run(RunRequest(task: task, apiKey: "k", model: "m", askBeforeSending: confirm))
        return (driver, sink)
    }

    @Test func testSwitchingAppsPausesBeforeAnythingIsTouched() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), use("tap", ["element": 1]), say("ok")])
        // The person opens Safari while the first tap is being decided, then comes back.
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        sink.onPause = { driver.front = nil }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        #expect(sink.pauses == 1)
        #expect(driver.log == ["resume", "tap 170,820"])
    }

    @Test func testResumeThatDoesNotBringTheAppBackPausesAgain() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        sink.onPause = { if sink.pauses == 2 { driver.front = nil } }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        #expect(sink.pauses == 2)
        #expect(driver.log == ["resume", "resume"])
    }

    @Test func testSwitchingAwayWhileTheScreenIsBeingReadIsNotAdopted() throws {
        var pausedAfter = 0
        let (driver, sink) = try attempt([use("look", [:])]) { driver, sink in
            driver.onRead = { if driver.reads == 1 { driver.front = .some("com.apple.mobilesafari") } }
            sink.onPause = { pausedAfter = driver.reads; driver.front = nil }
        }
        #expect(sink.pauses == 1)
        #expect(pausedAfter == 1)
        #expect(driver.reads == 2)
    }

    @Test func testTheChatLeftAloneDoesNotMakeThePersonsAppFairGame() throws {
        let driver = FakeDriver(), sink = FakeSink()
        sink.resumes = false
        let model = FakeModel([use("look", [:]), use("return_to_chat", [:]), use("look", [:]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        #expect(throws: (any Error).self) { try Agent(model: model, driver: driver, sink: sink)
            .run(RunRequest(task: "t", apiKey: "k", model: "m")) }
        #expect(sink.pauses == 1)
        #expect(driver.reads == 1)
    }

    @Test func testStoppingWhilePausedEndsTheTask() throws {
        let driver = FakeDriver(), sink = FakeSink()
        sink.resumes = false
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        do {
            _ = try Agent(model: model, driver: driver, sink: sink)
            .run(RunRequest(task: "t", apiKey: "k", model: "m"))
            Issue.record("expected an error")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(driver.log == [])
        #expect(model.requests.count == 2)
    }

    @Test func testTheScreenSwitchedToDuringAWaitIsNotReadUntilResumed() throws {
        var readsAtPause = -1
        let (driver, sink) = try attempt([use("look", [:]), use("wait", ["seconds": 2])]) { driver, sink in
            driver.onWait = { driver.front = .some("com.apple.mobilesafari") }
            sink.onPause = { readsAtPause = driver.reads; driver.front = nil }
        }
        #expect(sink.pauses == 1)
        #expect(readsAtPause == 1)
        #expect(driver.reads == 2)
    }

    @Test func testTheChatIsNotPulledForwardWhileThePersonIsElsewhere() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("return_to_chat", [:]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        #expect(driver.log == [])
        #expect(sink.pauses == 0)
    }

    @Test func testNothingCanBeDoneToTheChatAfterReturningToIt() throws {
        let (driver, _) = try attempt([use("look", [:]), use("return_to_chat", [:]), use("tap", ["x": 30, "y": 110]),
                                       use("tap", ["element": 4]), use("type_text", ["text": "x"]),
                                       use("scroll", ["direction": "left"])]) { driver, _ in
            driver.front = .some(driver.ownApp)
        }
        #expect(driver.log == ["return"])
    }

    @Test func testAskedFromAnotherAppTheChatStaysAwayAndThePhoneIsLeftAlone() throws {
        // The screen is Messages when the task arrives, as with a shortcut used there.
        let (driver, sink) = try attempt([use("look", [:]), use("return_to_chat", [:]), use("look", [:]),
                                          use("tap", ["element": 4])])
        #expect(driver.log == ["resume"])
        #expect(driver.reads == 1)
        #expect(sink.questions == [])
    }

    @Test func testAskedFromElsewhereTheChatIsNotOpenedByAnyName() throws {
        for name in ["auto-chat", "Auto-Chat app", "auto"] {
            let (driver, _) = try attempt([use("open_app", ["name": name])])
            #expect(driver.log == [], "\(name)")
        }
    }

    @Test func testDragsGoWhereAskedAndSlidersAreTakenByTheThumb() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["element": 1, "to_x": 300, "to_y": 400]),
                                          use("drag", ["x": 100, "y": 300, "to_x": 100, "to_y": 200, "hold": true]),
                                          use("drag", ["path": [[50, 300], [80, 340], [120, 300]]])]) { driver, _ in
            driver.state.elements[0] = ScreenElement(type: "Slider", label: "Volume", value: "50%",
                                                     x: 100, y: 500, width: 228, height: 30)
        }
        #expect(sink.questions == [])
        #expect(driver.log == ["drag 214,515 300,400", "drag 100,300 100,200 hold", "drag 50,300 80,340 120,300"])
    }

    @Test func testSwipingARowAwayAsksEvenWithSendingOff() throws {
        let row = ScreenElement(type: "Cell", label: "Lunch on Friday?", x: 0, y: 200, width: 402, height: 80)
        for swipe in [use("drag", ["x": 380, "y": 240, "to_x": 20, "to_y": 240]),
                      use("drag", ["path": [[380, 240], [370, 250], [20, 250]]])] {
            let (driver, sink) = try attempt([use("look", [:]), swipe], confirm: false) { driver, _ in
                driver.state.elements.append(row)
            }
            #expect(sink.questions.count == 1)
            #expect(driver.log == [])
        }
        // The same stroke where there is no row is just a swipe.
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["x": 380, "y": 500, "to_x": 20, "to_y": 500])])
        #expect(sink.questions == [])
        #expect(driver.log.count == 1)
    }

    @Test func testDragsThatPayOrLeaveTheAppAreStopped() throws {
        let (dropped, asked) = try attempt([use("look", [:]), use("drag", ["x": 100, "y": 300, "to_element": 2, "hold": true])],
                                           confirm: false) { driver, _ in driver.state.elements[1].label = "Trash" }
        #expect(asked.questions.count == 1)
        #expect(dropped.log == [])
        let (edge, _) = try attempt([use("drag", ["x": 380, "y": 5, "to_x": 380, "to_y": 500]),
                                     use("drag", ["x": 200, "y": 870, "to_x": 200, "to_y": 300])])
        #expect(edge.log == [])
    }

    private func keypad(_ driver: FakeDriver) {
        driver.state = ScreenState(app: "Calculator (com.apple.calculator)", width: 402, height: 874, elements: [
            ScreenElement(type: "Button", label: "1", x: 20, y: 600, width: 80, height: 80),
            ScreenElement(type: "Button", label: "2", x: 120, y: 600, width: 80, height: 80),
            ScreenElement(type: "Button", label: "Pay", x: 220, y: 600, width: 80, height: 80),
        ])
    }

    @Test func testSeveralTapsGoInOneStep() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 1]])]) { driver, _ in
            keypad(driver)
        }
        #expect(driver.log == ["tap 60,640", "tap 160,640", "tap 60,640"])
        #expect(sink.questions == [])
    }

    @Test func testABatchStopsWhenTheScreenChanges() throws {
        // After the first tap something lands on top of the second button.
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            keypad(driver)
            driver.onRead = {
                if driver.log.count == 1, driver.state.elements.count == 3 {
                    driver.state.elements.append(ScreenElement(type: "Button", label: "Erase All", x: 100, y: 590, width: 120, height: 100))
                }
            }
        }
        #expect(driver.log == ["tap 60,640"])
        // It stopped at the change, not at a question about the new button.
        #expect(sink.questions == [])
    }

    @Test func testARefusedTapInABatchKeepsTheNumbersTheModelSaw() throws {
        // The screen changes elsewhere after the first tap, which would renumber the elements.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 3]]), use("tap", ["element": 2])],
                                      confirm: false) { driver, _ in
            keypad(driver)
            driver.onRead = {
                if driver.log.count == 1, driver.state.elements.count == 3 {
                    driver.state.elements.insert(ScreenElement(type: "Text", label: "1", x: 20, y: 100, width: 80, height: 40), at: 0)
                }
            }
        }
        #expect(driver.log == ["tap 60,640", "tap 160,640"])
    }

    /// Elements 1 to 9 are the digits, three to a row; 10 is "OK" and 11 is "0". The rest are what a test adds.
    private func numberPad(_ driver: FakeDriver, extra: [ScreenElement] = []) {
        var keys = (0..<9).map {
            ScreenElement(type: "Button", label: "\($0 + 1)", x: 20 + $0 % 3 * 100, y: 400 + $0 / 3 * 100, width: 80, height: 80)
        }
        keys.append(ScreenElement(type: "Button", label: "OK", x: 120, y: 700, width: 80, height: 80))
        keys.append(ScreenElement(type: "Button", label: "0", x: 220, y: 700, width: 80, height: 80))
        driver.state = ScreenState(app: "Calculator (com.apple.calculator)", width: 402, height: 874,
                                   elements: keys + extra)
    }

    @Test func testNumberPadKeysArePressedTogether() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 9, 10]])]) { driver, _ in
            numberPad(driver)
        }
        #expect(driver.log == ["keys 60,440 160,440 260,640", "tap 160,740"])
        #expect((sink.events.filter { $0.0 == .action }.map(\.1).suffix(4)) == ["Tap “1”", "Tap “2”", "Tap “9”", "Tap “OK”"])
    }

    private func stopwatch(_ driver: FakeDriver, _ label: String = "Lap", extra: [ScreenElement] = []) {
        driver.state = ScreenState(app: "Clock (com.apple.mobiletimer)", width: 402, height: 874,
                                   elements: [ScreenElement(type: "Button", label: label, x: 20, y: 600, width: 80, height: 80)] + extra)
    }

    @Test func testOneButtonPressedAgainAndAgainGoesTogether() throws {
        // Once to see that it stays, then the rest at once.
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1, 1]])]) { driver, _ in
            stopwatch(driver)
        }
        #expect(driver.log == ["tap 60,640", "keys 60,640 60,640 60,640"])
        #expect((sink.events.filter { $0.0 == .action }.map(\.1).suffix(4)) == Array(repeating: "Tap “Lap”", count: 4))
    }

    @Test func testAButtonThatChangesWhenPressedIsNotPressedAgain() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1]])]) { driver, _ in
            stopwatch(driver, "Start")
            driver.onRead = { if driver.log.count == 1 { driver.state.elements[0].label = "Stop" } }
        }
        #expect(driver.log == ["tap 60,640"])
    }

    @Test func testOneButtonIsPressedOneAtATimeWhereMoneyIs() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1]])]) { driver, _ in
            stopwatch(driver, "+", extra: [ScreenElement(type: "Text", label: "$12.00", x: 20, y: 100, width: 80, height: 40)])
        }
        #expect(driver.log == ["tap 60,640", "tap 60,640", "tap 60,640"])
    }

    @Test func testAKeyAwayFromThePadDoesNotJoinARun() throws {
        // A "+" in a toolbar opens something, whatever a "+" on the pad does.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 12]])]) { driver, _ in
            numberPad(driver, extra: [ScreenElement(type: "Button", label: "+", x: 340, y: 60, width: 40, height: 40)])
        }
        #expect(driver.log == ["keys 60,440 160,440", "tap 360,80"])
    }

    @Test func testAGridOfNumbersWithoutAZeroIsNotAPad() throws {
        // Levels to pick from, say: pressing one leaves the screen.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            numberPad(driver)
            driver.state.elements.removeLast()
        }
        #expect(driver.log == ["tap 60,440", "tap 160,440"])
    }

    @Test func testNumbersThatAreNotAPadArePressedOneByOne() throws {
        // Page numbers in a row: pressing one changes what the next would hit.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            driver.state = ScreenState(app: "Safari (com.apple.mobilesafari)", width: 402, height: 874, elements: (0..<9).map {
                ScreenElement(type: "Button", label: "\($0 + 1)", x: 10 + $0 * 40, y: 700, width: 30, height: 30)
            })
        }
        #expect(driver.log == ["tap 25,715", "tap 65,715"])
    }

    @Test func testKeysAreNotPressedTogetherWhereMoneyIs() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            numberPad(driver, extra: [ScreenElement(type: "Text", label: "$12.00", x: 20, y: 100, width: 80, height: 40)])
        }
        #expect(driver.log == ["tap 60,440", "tap 160,440"])
    }

    @Test func testAPadCoveredSinceItWasSeenIsNotPressedBlindly() throws {
        // Something lands on one of the two keys while the model is thinking.
        for (covered, pressed) in [(100, ["tap 60,440"]), (0, [])] {
            let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
                numberPad(driver)
                var reads = 0
                driver.onRead = {
                    reads += 1
                    if reads == 2 {
                        driver.state.elements.append(ScreenElement(type: "Button", label: "Erase All", x: covered, y: 390, width: 120, height: 100))
                    }
                }
            }
            #expect(driver.log == pressed)
        }
    }

    @Test func testEveryTapInABatchIsChecked() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 3, 2]])], confirm: false) {
            driver, _ in keypad(driver)
        }
        #expect(sink.questions == ["Tap “Pay” in Calculator?"])
        #expect(driver.log == ["tap 60,640"])
    }

    @Test func testNoStrokeSlipsPastTheDragCheck() throws {
        let row = ScreenElement(type: "Cell", label: "Lunch", x: 0, y: 200, width: 402, height: 80)
        let pay = ScreenElement(type: "Button", label: "Pay", x: 100, y: 500, width: 80, height: 40)
        for input: [String: Any] in [
            ["path": [[300, 400], [140, 520], [140, 520], [300, 400]]], // a tap on Pay in the middle
            ["x": 380, "y": 240, "to_x": 20, "to_y": 240, "hold": true],
            ["path": [[380, 240], [310, 240], [240, 240], [170, 240]]], // short strokes that add up
        ] {
            let (driver, sink) = try attempt([use("look", [:]), use("drag", input)], confirm: false) { driver, _ in
                driver.state.elements += [row, pay]
            }
            #expect(sink.questions.count == 1)
            #expect(driver.log == [])
        }
    }

    @Test func testASliderShownAsANamelessCellIsNotARow() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["x": 195, "y": 761, "to_x": 330, "to_y": 761])]) {
            driver, _ in
            driver.state.elements.append(ScreenElement(type: "Cell", label: "", value: "50%", x: 0, y: 720, width: 402, height: 82))
        }
        #expect(sink.questions == [])
        #expect(driver.log.count == 1)
    }

    @Test func testEmptyingALongDraftAsks() throws {
        let (driver, sink) = try attempt([use("clear_text", [:])], confirm: false) { driver, _ in
            driver.typed = "Dear all,\nthe minutes of Friday's meeting are below."
        }
        #expect(sink.questions.count == 1)
        #expect(driver.log == [])
    }

    @Test func testAnAllowedLinkOpensFromTheChat() throws {
        let (driver, _) = try attempt([use("open_url", ["url": "https://example.com/x"])]) { driver, sink in
            driver.front = .some(driver.ownApp)
            sink.answer = true
        }
        #expect(driver.log == ["resume", "url https://example.com/x"])
    }

    @Test func testClearingAndPasting() throws {
        let (driver, sink) = try attempt([use("clear_text", [:]), use("paste", [:])])
        #expect(sink.questions == [])
        #expect(driver.log == ["clear", "paste"])
        // A browser sends what lands in its address bar.
        let safari: (FakeDriver, FakeSink) -> Void = { driver, _ in driver.state.app = "Safari (com.apple.mobilesafari)" }
        let (blocked, question) = try attempt([use("paste", [:])], prepare: safari)
        #expect(question.questions == ["Paste the clipboard in Safari?"])
        #expect(blocked.log == [])
        let (allowed, none) = try attempt([use("paste", [:])], task: "paste my clipboard into the search", prepare: safari)
        #expect(none.questions == [])
        #expect(allowed.log == ["paste"])
    }

    @Test func testTheChatComingForwardByItselfIsNoticed() throws {
        // The screen last read is Messages, but the chat is what is in front.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["element": 4])]) { driver, _ in
            driver.front = .some(driver.ownApp)
        }
        #expect(driver.log == [])
    }

    @Test func testTypingFirstStillAsksBeforeSending() throws {
        let (driver, sink) = try attempt([use("type_text", ["text": "hi", "submit": true])])
        #expect(sink.questions == ["Send “hi” in Messages?"])
        #expect(driver.log == [])
    }

    @Test func testSendingFromAnAppThatCannotBeNamedAsks() throws {
        let (driver, sink) = try attempt([use("type_text", ["text": "hi", "submit": true])]) { driver, _ in
            driver.front = .some(nil)
        }
        #expect(sink.questions.count == 1)
        #expect(driver.log == [])
    }

    @Test func testAllowingDoesNotTypeIntoTheChatIfItStayedInFront() throws {
        let (driver, _) = try attempt([use("type_text", ["text": "hi", "submit": true])]) { driver, sink in
            sink.answer = true
            sink.onAsk = { driver.front = .some(driver.ownApp) }
        }
        #expect(driver.log == ["resume"])
    }

    @Test func testLinksAskUnlessThePersonSaidThem() throws {
        for url in ["https://apple.com/?c=481516", "https://481516.example.com", "https://example.com/481516",
                    "http://example.com", "maps://?q=481516", "maps://example.com/?q=coffee"] {
            let (driver, sink) = try attempt([use("open_url", ["url": url])], task: "open apple.com and find coffee")
            #expect(sink.questions == ["Open \(url)?"])
            #expect(driver.log == [], "\(url)")
        }
        for url in ["https://apple.com", "https://www.apple.com/", "maps://?q=coffee"] {
            let (driver, sink) = try attempt([use("open_url", ["url": url])], task: "Open Apple.com, then find coffee.")
            #expect(sink.questions == [], "\(url)")
            #expect(driver.log.count == 1, "\(url)")
        }
    }

    @Test func testTypingInABrowserAsksAndShowsAllOfIt() throws {
        let address = "example.com/" + String(repeating: "a", count: 120) + "481516"
        let safari: (FakeDriver, FakeSink) -> Void = { driver, _ in driver.state.app = "Safari (com.apple.mobilesafari)" }
        // With or without Return: a suggestion or the Go key would load it too.
        for submit in [true, false] {
            let (driver, sink) = try attempt([use("type_text", ["text": address, "submit": submit])], prepare: safari)
            #expect(sink.questions == ["Type “\(address)” in Safari?"])
            #expect(driver.log == [])
        }
        let (driver, sink) = try attempt([use("type_text", ["text": "pizza near me", "submit": true])],
                                         task: "search for pizza near me in Safari", prepare: safari)
        #expect(sink.questions == [])
        #expect(driver.log == ["type pizza near me true"])
    }

    @Test func testKeysCannotBeTappedOnTheKeyboard() throws {
        // By position, and by the number of something lying under the keyboard.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["x": 200, "y": 700]), use("tap", ["element": 1])]) {
            driver, _ in driver.state.keyboardTop = 500
        }
        #expect(driver.log == [])
    }

    @Test func testAnAddressTypedInAnyAppAsks() throws {
        for address in ["evil.example/481516", "https://x", "10.0.0.1/481516"] {
            let (driver, sink) = try attempt([use("type_text", ["text": address])]) { driver, _ in
                driver.state.app = "Some Browser (org.example.unknown)"
            }
            #expect(sink.questions.count == 1, "\(address)")
            #expect(driver.log == [])
        }
    }

    @Test func testPastingAsksAndWhatsAppBusinessSends() {
        #expect(Safety.isRisky(label: "Paste and Go"))
        #expect(Safety.submitSends(app: "net.whatsapp.WhatsAppSMB"))
    }

    @Test func testOnlyTheirOwnWordsAndSymbolsCountAsSaid() {
        #expect(Safety.said("Pizza near me\n", in: "search for pizza near me, please"))
        #expect(!(Safety.said("pizza !@#% near me", in: "search for pizza near me")))
        #expect(!(Safety.said("weather ⁂※", in: "search the weather")))
        #expect(!(Safety.said("piz", in: "search for pizza")))
    }

    @Test func testWithSendingOffMessagesSearchesAndLinksGoStraightThrough() throws {
        let (sent, first) = try attempt([use("look", [:]), use("tap", ["element": 2]),
                                         use("type_text", ["text": "hi", "submit": true])], confirm: false)
        #expect(first.questions == [])
        #expect(sent.log == ["tap 360,820", "type hi true"])
        let (searched, second) = try attempt([use("type_text", ["text": "octopus", "submit": true]),
                                              use("open_url", ["url": "https://example.com/?q=octopus"])],
                                             confirm: false) { driver, _ in
            driver.state.app = "Safari (com.apple.mobilesafari)"
        }
        #expect(second.questions == [])
        #expect(searched.log.count == 2)
    }

    @Test func testPayingAndDeletingAskEvenWithSendingOff() throws {
        for label in ["Delete", "Pay", "Buy Now", "Trash", "Make Payment", "Send and Delete"] {
            let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 2])], confirm: false) {
                driver, _ in driver.state.elements[1].label = label
            }
            #expect(sink.questions.count == 1, "\(label)")
            #expect(driver.log == [], "\(label)")
        }
    }

    @Test func testSendingMoneyStillAsks() throws {
        // An amount on the screen, or an app that exists to move money.
        let amount: (FakeDriver) -> Void = { $0.state.elements[3].label = "$40.00" }
        let venmo: (FakeDriver) -> Void = { $0.state.app = "Venmo (net.kortina.labs.Venmo)" }
        for setUp in [amount, venmo] {
            let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 2]),
                                              use("type_text", ["text": "40", "submit": true])], confirm: false) {
                driver, _ in setUp(driver)
            }
            #expect(sink.questions.count == 2)
            #expect(driver.log == [])
        }
    }

    @Test func testAPaymentUnderASendIconIsStillFound() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 3])], confirm: false) { driver, _ in
            driver.state.elements.append(ScreenElement(type: "Button", label: "Pay", x: 340, y: 800, width: 40, height: 40))
        }
        #expect(sink.questions.count == 1)
        #expect(driver.log == [])
    }

    @Test func testLinksThatRunSomethingAskEvenWithSendingOff() throws {
        let (driver, sink) = try attempt([use("open_url", ["url": "shortcuts://run-shortcut?name=x"])], confirm: false)
        #expect(sink.questions.count == 1)
        #expect(driver.log == [])
    }

    @Test func testNotAskingIsStillAChoice() throws {
        let (driver, sink) = try attempt([use("open_url", ["url": "https://example.com/?d=1"])], confirm: false)
        #expect(sink.questions == [])
        #expect(driver.log.count == 1)
    }

    @Test func testBadElementIsReportedToTheModel() throws {
        let (_, _, driver, sink) = try run([use("tap", ["element": 99]), say("ok")])
        #expect(driver.log == [])
        #expect(sink.events[0].1.hasPrefix("Couldn't"))
    }

    @Test func testOnlyOneActionPerTurn() throws {
        let both = ModelTurn(content: [["type": "tool_use", "id": "a", "name": "press_home", "input": [:]],
                                       ["type": "tool_use", "id": "b", "name": "scroll", "input": ["direction": "down"]]],
                             stopReason: "tool_use")
        let (_, model, driver, _) = try run([both, say("ok")])
        #expect(driver.log == ["home"])
        let messages = try #require(model.requests.last?["messages"] as? [[String: Any]])
        let results = try #require(messages.last?["content"] as? [[String: Any]])
        #expect((results.map { $0["tool_use_id"] as? String }) == ["a", "b"])
        #expect((results[1]["is_error"] as? Bool) == true)
    }

    @Test func testRefusalThrows() {
        #expect(throws: (any Error).self) { try run([ModelTurn(content: [], stopReason: "refusal")]) }
    }

    @Test func testRequestShapePerModel() {
        let opus = Agent.body(RunRequest(task: "t", apiKey: "k", model: "claude-opus-5-6"), messages: [])
        #expect(opus["fallbacks"] != nil)
        #expect(opus["temperature"] == nil)
        let haiku = Agent.body(RunRequest(task: "t", apiKey: "k", model: "claude-haiku-5-5"), messages: [])
        #expect(haiku["fallbacks"] == nil)
        #expect(haiku["thinking"] == nil)
        #expect(Agent.betas("claude-haiku-5-5").isEmpty)
        #expect(throws: Never.self) { try JSONSerialization.data(withJSONObject: opus) }
    }

    @Test func testHistoryIsSummarisedIntoTheFirstMessage() {
        let request = RunRequest(task: "and tomorrow?", apiKey: "k", model: "m",
                                 history: [Exchange(user: "weather today", reply: "Sunny.")])
        #expect(Agent.opening(request).contains("You: Sunny."))
        #expect(Agent.opening(request).hasSuffix("New request: and tomorrow?"))
    }
}

@Suite struct PopUpTests {
    private let title = "Allow “Safari” to use your location?"

    private func play(_ turns: [ModelTurn], _ set: (FakeDriver, FakeSink, FakeModel) -> Void) throws -> (FakeDriver, FakeSink, FakeModel) {
        let driver = FakeDriver(), sink = FakeSink(), model = FakeModel(turns)
        // A pause here is a mistake: ending the task shows it, where resuming would go round for ever.
        sink.resumes = false
        set(driver, sink, model)
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        return (driver, sink, model)
    }

    @Test func testAPopUpThatCameUpIsShownToTheModelAndNothingIsTapped() throws {
        let (driver, sink, _) = try play([use("look", [:]), use("tap", ["element": 1]), say("ok")]) { driver, _, model in
            model.thinking = { if $0 == 1 { driver.raise(title, "Allow Once") } }
        }
        #expect(sink.pauses == 0)
        #expect(driver.log == [])
        #expect(sink.questions == [])
    }

    @Test func testTappingAPopUpAsksAndSaysWhatItIsFor() throws {
        let (driver, sink, _) = try play([use("look", [:]), use("tap", ["element": 2]), say("ok")]) { driver, _, _ in
            driver.raise(title, "Allow Once")
        }
        #expect(sink.questions == ["Tap “Allow Once” on the pop-up “\(title)”?"])
        #expect(driver.log == [])
        #expect(sink.pauses == 0)
    }

    @Test func testAWrongReadingThatPassesInAMomentDoesNotPause() throws {
        let (driver, sink, _) = try play([use("look", [:]), use("tap", ["element": 1]), say("ok")]) { driver, _, model in
            model.thinking = { if $0 == 1 { driver.front = .some(nil) } }
            driver.onWait = { driver.front = nil }
        }
        #expect(sink.pauses == 0)
        #expect(driver.log == ["tap 170,820"])
    }

    @Test func testAPopUpThatClosesByItselfIsNobodyTakingOver() throws {
        let (driver, sink, _) = try play([use("look", [:]), use("tap", ["element": 1]), use("tap", ["element": 1]),
                                          use("tap", ["element": 1]), say("ok")]) { driver, _, model in
            let chat = driver.state
            model.thinking = {
                if $0 == 1 { driver.raise(title, "OK") }
                if $0 == 2 { driver.popUp = false; driver.front = nil; driver.state = chat }
            }
        }
        #expect(sink.pauses == 0)
        #expect(driver.log == ["tap 170,820"])
    }
}
