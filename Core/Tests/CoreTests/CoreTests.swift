import XCTest
@testable import Core

final class StreamTests: XCTestCase {
    func testBuildsTextToolAndThinkingBlocks() throws {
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
        XCTAssertEqual(turn.stopReason, "tool_use")
        XCTAssertEqual(turn.content.count, 3)
        XCTAssertEqual(turn.content[0]["signature"] as? String, "sig")
        XCTAssertEqual((turn.content[2]["input"] as? [String: Any])?["element"] as? Int, 3)
        XCTAssertEqual(text, "Hi")
        XCTAssertEqual(notes, ["Opening Settings."])
    }

    func testCutOffStreamThrows() {
        var s = StreamAccumulator()
        s.feed(line: #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        XCTAssertThrowsError(try s.turn())
    }

    func testErrorEventThrows() {
        var s = StreamAccumulator()
        s.feed(line: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        XCTAssertThrowsError(try s.turn()) { XCTAssertEqual($0 as? ModelError, ModelError("Overloaded")) }
    }
}

final class HelperTests: XCTestCase {
    func testRiskyWordsMatchWholeWordsOnly() {
        XCTAssertTrue(Safety.isRisky(label: "Send"))
        XCTAssertTrue(Safety.isRisky(label: "Delete Note"))
        XCTAssertTrue(Safety.isRisky(label: "Place Order · $12"))
        XCTAssertFalse(Safety.isRisky(label: "Settings"))
        XCTAssertFalse(Safety.isRisky(label: "Postcode"))
        XCTAssertFalse(Safety.isRisky(label: "Display & Brightness"))
    }

    func testAppNames() {
        XCTAssertEqual(AppCatalog.resolve("Settings"), "com.apple.Preferences")
        XCTAssertEqual(AppCatalog.resolve("the maps"), nil)
        XCTAssertEqual(AppCatalog.resolve("Spotify app"), "com.spotify.client")
        XCTAssertEqual(AppCatalog.resolve("com.example.thing"), "com.example.thing")
        XCTAssertEqual(AppCatalog.resolve("My Bank", installed: ["My Bank": "com.bank.app"]), "com.bank.app")
        XCTAssertNil(AppCatalog.resolve("zzz"))
        let phone = ["Muse": "com.facebook.hatch", "Cash App": "cash.app", "Cashew": "cashew",
                     "Booking.com": "booking", "Notesy": "notesy"]
        XCTAssertEqual(AppCatalog.resolve("muse app", installed: phone), "com.facebook.hatch")
        XCTAssertEqual(AppCatalog.resolve("Cash App", installed: phone), "cash.app")
        XCTAssertEqual(AppCatalog.resolve("Booking.com", installed: phone), "booking")
        // An installed app wins over a built-in one that only starts the same way.
        XCTAssertEqual(AppCatalog.resolve("note", installed: phone), "notesy")
        XCTAssertEqual(AppCatalog.resolve("notes", installed: phone), "com.apple.mobilenotes")
    }

    func testHTTPWaitsForTheWholeBody() {
        let head = "POST /run HTTP/1.1\r\nX-Test: s\r\nContent-Length: 4\r\n\r\n"
        XCTAssertNil(HTTPRequest.parse(Data((head + "ab").utf8)))
        let request = HTTPRequest.parse(Data((head + "abcd").utf8))
        XCTAssertEqual(request?.path, "/run")
        XCTAssertEqual(request?.headers["x-test"], "s")
        XCTAssertEqual(request?.body, Data("abcd".utf8))
    }

    func testScreenTextAndHitTest() {
        let state = ScreenState(app: "Settings", width: 402, height: 874, elements: [
            ScreenElement(type: "Cell", label: "Wi-Fi", value: "Home", x: 0, y: 100, width: 402, height: 44),
            ScreenElement(type: "Button", label: "Info", x: 350, y: 110, width: 24, height: 24),
        ])
        XCTAssertTrue(state.text.contains("[1] Cell \"Wi-Fi\" = \"Home\" @201,122"))
        XCTAssertEqual(state.element(atX: 360, y: 120)?.label, "Info")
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
    var reads = 0
    var onWait: () -> Void = {}
    var onRead: () -> Void = {}
    func screen(withImage: Bool) -> ScreenState { reads += 1; onRead(); return state }
    func openApp(_ name: String) throws -> String { log.append("open \(name)"); return "Opened \(name)." }
    func tap(x: Int, y: Int, long: Bool) { log.append("tap \(x),\(y)") }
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

final class AgentTests: XCTestCase {
    private func run(_ turns: [ModelTurn], answer: Bool = false, confirm: Bool = true) throws -> (String, FakeModel, FakeDriver, FakeSink) {
        let model = FakeModel(turns), driver = FakeDriver(), sink = FakeSink()
        sink.answer = answer
        let agent = Agent(model: model, driver: driver, sink: sink)
        let reply = try agent.run(RunRequest(task: "say hi", apiKey: "k", model: "claude-opus-5-6", askBeforeSending: confirm))
        return (reply, model, driver, sink)
    }

    func testRunsToolsThenReplies() throws {
        let (reply, model, driver, sink) = try run([use("open_app", ["name": "Messages"]), say("Done it.")])
        XCTAssertEqual(reply, "Done it.")
        XCTAssertEqual(driver.log, ["open Messages"])
        XCTAssertEqual(sink.events.map(\.1), ["Open Messages", "Done it."])
        let messages = model.requests[1]["messages"] as! [[String: Any]]
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages[1]["role"] as? String, "assistant")
    }

    func testRiskyTapIsBlockedWhenDenied() throws {
        let (_, model, driver, sink) = try run([use("look", [:]), use("tap", ["element": 2]), say("Not sent.")])
        XCTAssertEqual(driver.log, [])
        XCTAssertEqual(sink.questions, ["Tap “Send” in Messages?"])
        let messages = model.requests[2]["messages"] as! [[String: Any]]
        let result = (messages.last!["content"] as! [[String: Any]])[0]
        XCTAssertEqual(result["is_error"] as? Bool, true)
    }

    func testIconInsideRiskyButtonStillAsks() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("tap", ["element": 3]), say("ok")])
        XCTAssertEqual(driver.log, [])
        XCTAssertEqual(sink.questions.count, 1)
    }

    func testRiskyTapByCoordinatesAsksAndRunsWhenAllowed() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("tap", ["x": 360, "y": 820]), say("Sent.")], answer: true)
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, ["resume", "tap 360,820"])
    }

    func testSubmitInMessagingAppAsks() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("type_text", ["text": "hi", "submit": true]), say("ok")])
        XCTAssertEqual(sink.questions, ["Send “hi” in Messages?"])
        XCTAssertEqual(driver.log, [])
    }

    func testNewlineInTypedTextCountsAsSending() throws {
        let (_, _, driver, sink) = try run([use("look", [:]), use("type_text", ["text": "hi\n"]), say("ok")])
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, [])
    }

    func testCannotOperateItsOwnApp() throws {
        let driver = FakeDriver(), sink = FakeSink()
        driver.state.app = "Auto-Chat (\(driver.ownApp))"
        let model = FakeModel([use("look", [:]), use("tap", ["element": 4]), use("type_text", ["text": "x"]), say("ok")])
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        XCTAssertEqual(driver.log, [])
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

    func testSwitchingAppsPausesBeforeAnythingIsTouched() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), use("tap", ["element": 1]), say("ok")])
        // The person opens Safari while the first tap is being decided, then comes back.
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        sink.onPause = { driver.front = nil }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        XCTAssertEqual(sink.pauses, 1)
        XCTAssertEqual(driver.log, ["resume", "tap 170,820"])
    }

    func testResumeThatDoesNotBringTheAppBackPausesAgain() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        sink.onPause = { if sink.pauses == 2 { driver.front = nil } }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        XCTAssertEqual(sink.pauses, 2)
        XCTAssertEqual(driver.log, ["resume", "resume"])
    }

    func testSwitchingAwayWhileTheScreenIsBeingReadIsNotAdopted() throws {
        var pausedAfter = 0
        let (driver, sink) = try attempt([use("look", [:])]) { driver, sink in
            driver.onRead = { if driver.reads == 1 { driver.front = .some("com.apple.mobilesafari") } }
            sink.onPause = { pausedAfter = driver.reads; driver.front = nil }
        }
        XCTAssertEqual(sink.pauses, 1)
        XCTAssertEqual(pausedAfter, 1)
        XCTAssertEqual(driver.reads, 2)
    }

    func testTheChatLeftAloneDoesNotMakeThePersonsAppFairGame() throws {
        let driver = FakeDriver(), sink = FakeSink()
        sink.resumes = false
        let model = FakeModel([use("look", [:]), use("return_to_chat", [:]), use("look", [:]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        XCTAssertThrowsError(try Agent(model: model, driver: driver, sink: sink)
            .run(RunRequest(task: "t", apiKey: "k", model: "m")))
        XCTAssertEqual(sink.pauses, 1)
        XCTAssertEqual(driver.reads, 1)
    }

    func testStoppingWhilePausedEndsTheTask() throws {
        let driver = FakeDriver(), sink = FakeSink()
        sink.resumes = false
        let model = FakeModel([use("look", [:]), use("tap", ["element": 1]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        XCTAssertThrowsError(try Agent(model: model, driver: driver, sink: sink)
            .run(RunRequest(task: "t", apiKey: "k", model: "m"))) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(driver.log, [])
        XCTAssertEqual(model.requests.count, 2)
    }

    func testTheScreenSwitchedToDuringAWaitIsNotReadUntilResumed() throws {
        var readsAtPause = -1
        let (driver, sink) = try attempt([use("look", [:]), use("wait", ["seconds": 2])]) { driver, sink in
            driver.onWait = { driver.front = .some("com.apple.mobilesafari") }
            sink.onPause = { readsAtPause = driver.reads; driver.front = nil }
        }
        XCTAssertEqual(sink.pauses, 1)
        XCTAssertEqual(readsAtPause, 1)
        XCTAssertEqual(driver.reads, 2)
    }

    func testTheChatIsNotPulledForwardWhileThePersonIsElsewhere() throws {
        let driver = FakeDriver(), sink = FakeSink()
        let model = FakeModel([use("look", [:]), use("return_to_chat", [:]), say("ok")])
        model.thinking = { if $0 == 1 { driver.front = .some("com.apple.mobilesafari") } }
        _ = try Agent(model: model, driver: driver, sink: sink).run(RunRequest(task: "t", apiKey: "k", model: "m"))
        XCTAssertEqual(driver.log, [])
        XCTAssertEqual(sink.pauses, 0)
    }

    func testNothingCanBeDoneToTheChatAfterReturningToIt() throws {
        let (driver, _) = try attempt([use("look", [:]), use("return_to_chat", [:]), use("tap", ["x": 30, "y": 110]),
                                       use("tap", ["element": 4]), use("type_text", ["text": "x"]),
                                       use("scroll", ["direction": "left"])]) { driver, _ in
            driver.front = .some(driver.ownApp)
        }
        XCTAssertEqual(driver.log, ["return"])
    }

    func testAskedFromAnotherAppTheChatStaysAwayAndThePhoneIsLeftAlone() throws {
        // The screen is Messages when the task arrives, as with a shortcut used there.
        let (driver, sink) = try attempt([use("look", [:]), use("return_to_chat", [:]), use("look", [:]),
                                          use("tap", ["element": 4])])
        XCTAssertEqual(driver.log, ["resume"])
        XCTAssertEqual(driver.reads, 1)
        XCTAssertEqual(sink.questions, [])
    }

    func testAskedFromElsewhereTheChatIsNotOpenedByAnyName() throws {
        for name in ["auto-chat", "Auto-Chat app", "auto"] {
            let (driver, _) = try attempt([use("open_app", ["name": name])])
            XCTAssertEqual(driver.log, [], name)
        }
    }

    func testDragsGoWhereAskedAndSlidersAreTakenByTheThumb() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["element": 1, "to_x": 300, "to_y": 400]),
                                          use("drag", ["x": 100, "y": 300, "to_x": 100, "to_y": 200, "hold": true]),
                                          use("drag", ["path": [[50, 300], [80, 340], [120, 300]]])]) { driver, _ in
            driver.state.elements[0] = ScreenElement(type: "Slider", label: "Volume", value: "50%",
                                                     x: 100, y: 500, width: 228, height: 30)
        }
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log, ["drag 214,515 300,400", "drag 100,300 100,200 hold", "drag 50,300 80,340 120,300"])
    }

    func testSwipingARowAwayAsksEvenWithSendingOff() throws {
        let row = ScreenElement(type: "Cell", label: "Lunch on Friday?", x: 0, y: 200, width: 402, height: 80)
        for swipe in [use("drag", ["x": 380, "y": 240, "to_x": 20, "to_y": 240]),
                      use("drag", ["path": [[380, 240], [370, 250], [20, 250]]])] {
            let (driver, sink) = try attempt([use("look", [:]), swipe], confirm: false) { driver, _ in
                driver.state.elements.append(row)
            }
            XCTAssertEqual(sink.questions.count, 1)
            XCTAssertEqual(driver.log, [])
        }
        // The same stroke where there is no row is just a swipe.
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["x": 380, "y": 500, "to_x": 20, "to_y": 500])])
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log.count, 1)
    }

    func testDragsThatPayOrLeaveTheAppAreStopped() throws {
        let (dropped, asked) = try attempt([use("look", [:]), use("drag", ["x": 100, "y": 300, "to_element": 2, "hold": true])],
                                           confirm: false) { driver, _ in driver.state.elements[1].label = "Trash" }
        XCTAssertEqual(asked.questions.count, 1)
        XCTAssertEqual(dropped.log, [])
        let (edge, _) = try attempt([use("drag", ["x": 380, "y": 5, "to_x": 380, "to_y": 500]),
                                     use("drag", ["x": 200, "y": 870, "to_x": 200, "to_y": 300])])
        XCTAssertEqual(edge.log, [])
    }

    private func keypad(_ driver: FakeDriver) {
        driver.state = ScreenState(app: "Calculator (com.apple.calculator)", width: 402, height: 874, elements: [
            ScreenElement(type: "Button", label: "1", x: 20, y: 600, width: 80, height: 80),
            ScreenElement(type: "Button", label: "2", x: 120, y: 600, width: 80, height: 80),
            ScreenElement(type: "Button", label: "Pay", x: 220, y: 600, width: 80, height: 80),
        ])
    }

    func testSeveralTapsGoInOneStep() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 1]])]) { driver, _ in
            keypad(driver)
        }
        XCTAssertEqual(driver.log, ["tap 60,640", "tap 160,640", "tap 60,640"])
        XCTAssertEqual(sink.questions, [])
    }

    func testABatchStopsWhenTheScreenChanges() throws {
        // After the first tap something lands on top of the second button.
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            keypad(driver)
            driver.onRead = {
                if driver.log.count == 1, driver.state.elements.count == 3 {
                    driver.state.elements.append(ScreenElement(type: "Button", label: "Erase All", x: 100, y: 590, width: 120, height: 100))
                }
            }
        }
        XCTAssertEqual(driver.log, ["tap 60,640"])
        // It stopped at the change, not at a question about the new button.
        XCTAssertEqual(sink.questions, [])
    }

    func testARefusedTapInABatchKeepsTheNumbersTheModelSaw() throws {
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
        XCTAssertEqual(driver.log, ["tap 60,640", "tap 160,640"])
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

    func testNumberPadKeysArePressedTogether() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 9, 10]])]) { driver, _ in
            numberPad(driver)
        }
        XCTAssertEqual(driver.log, ["keys 60,440 160,440 260,640", "tap 160,740"])
        XCTAssertEqual(sink.events.filter { $0.0 == .action }.map(\.1).suffix(4),
                       ["Tap “1”", "Tap “2”", "Tap “9”", "Tap “OK”"])
    }

    private func stopwatch(_ driver: FakeDriver, _ label: String = "Lap", extra: [ScreenElement] = []) {
        driver.state = ScreenState(app: "Clock (com.apple.mobiletimer)", width: 402, height: 874,
                                   elements: [ScreenElement(type: "Button", label: label, x: 20, y: 600, width: 80, height: 80)] + extra)
    }

    func testOneButtonPressedAgainAndAgainGoesTogether() throws {
        // Once to see that it stays, then the rest at once.
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1, 1]])]) { driver, _ in
            stopwatch(driver)
        }
        XCTAssertEqual(driver.log, ["tap 60,640", "keys 60,640 60,640 60,640"])
        XCTAssertEqual(sink.events.filter { $0.0 == .action }.map(\.1).suffix(4), Array(repeating: "Tap “Lap”", count: 4))
    }

    func testAButtonThatChangesWhenPressedIsNotPressedAgain() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1]])]) { driver, _ in
            stopwatch(driver, "Start")
            driver.onRead = { if driver.log.count == 1 { driver.state.elements[0].label = "Stop" } }
        }
        XCTAssertEqual(driver.log, ["tap 60,640"])
    }

    func testOneButtonIsPressedOneAtATimeWhereMoneyIs() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 1, 1]])]) { driver, _ in
            stopwatch(driver, "+", extra: [ScreenElement(type: "Text", label: "$12.00", x: 20, y: 100, width: 80, height: 40)])
        }
        XCTAssertEqual(driver.log, ["tap 60,640", "tap 60,640", "tap 60,640"])
    }

    func testAKeyAwayFromThePadDoesNotJoinARun() throws {
        // A "+" in a toolbar opens something, whatever a "+" on the pad does.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2, 12]])]) { driver, _ in
            numberPad(driver, extra: [ScreenElement(type: "Button", label: "+", x: 340, y: 60, width: 40, height: 40)])
        }
        XCTAssertEqual(driver.log, ["keys 60,440 160,440", "tap 360,80"])
    }

    func testAGridOfNumbersWithoutAZeroIsNotAPad() throws {
        // Levels to pick from, say: pressing one leaves the screen.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            numberPad(driver)
            driver.state.elements.removeLast()
        }
        XCTAssertEqual(driver.log, ["tap 60,440", "tap 160,440"])
    }

    func testNumbersThatAreNotAPadArePressedOneByOne() throws {
        // Page numbers in a row: pressing one changes what the next would hit.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            driver.state = ScreenState(app: "Safari (com.apple.mobilesafari)", width: 402, height: 874, elements: (0..<9).map {
                ScreenElement(type: "Button", label: "\($0 + 1)", x: 10 + $0 * 40, y: 700, width: 30, height: 30)
            })
        }
        XCTAssertEqual(driver.log, ["tap 25,715", "tap 65,715"])
    }

    func testKeysAreNotPressedTogetherWhereMoneyIs() throws {
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["elements": [1, 2]])]) { driver, _ in
            numberPad(driver, extra: [ScreenElement(type: "Text", label: "$12.00", x: 20, y: 100, width: 80, height: 40)])
        }
        XCTAssertEqual(driver.log, ["tap 60,440", "tap 160,440"])
    }

    func testAPadCoveredSinceItWasSeenIsNotPressedBlindly() throws {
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
            XCTAssertEqual(driver.log, pressed)
        }
    }

    func testEveryTapInABatchIsChecked() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["elements": [1, 3, 2]])], confirm: false) {
            driver, _ in keypad(driver)
        }
        XCTAssertEqual(sink.questions, ["Tap “Pay” in Calculator?"])
        XCTAssertEqual(driver.log, ["tap 60,640"])
    }

    func testNoStrokeSlipsPastTheDragCheck() throws {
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
            XCTAssertEqual(sink.questions.count, 1)
            XCTAssertEqual(driver.log, [])
        }
    }

    func testASliderShownAsANamelessCellIsNotARow() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("drag", ["x": 195, "y": 761, "to_x": 330, "to_y": 761])]) {
            driver, _ in
            driver.state.elements.append(ScreenElement(type: "Cell", label: "", value: "50%", x: 0, y: 720, width: 402, height: 82))
        }
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log.count, 1)
    }

    func testEmptyingALongDraftAsks() throws {
        let (driver, sink) = try attempt([use("clear_text", [:])], confirm: false) { driver, _ in
            driver.typed = "Dear all,\nthe minutes of Friday's meeting are below."
        }
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, [])
    }

    func testAnAllowedLinkOpensFromTheChat() throws {
        let (driver, _) = try attempt([use("open_url", ["url": "https://example.com/x"])]) { driver, sink in
            driver.front = .some(driver.ownApp)
            sink.answer = true
        }
        XCTAssertEqual(driver.log, ["resume", "url https://example.com/x"])
    }

    func testClearingAndPasting() throws {
        let (driver, sink) = try attempt([use("clear_text", [:]), use("paste", [:])])
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log, ["clear", "paste"])
        // A browser sends what lands in its address bar.
        let safari: (FakeDriver, FakeSink) -> Void = { driver, _ in driver.state.app = "Safari (com.apple.mobilesafari)" }
        let (blocked, question) = try attempt([use("paste", [:])], prepare: safari)
        XCTAssertEqual(question.questions, ["Paste the clipboard in Safari?"])
        XCTAssertEqual(blocked.log, [])
        let (allowed, none) = try attempt([use("paste", [:])], task: "paste my clipboard into the search", prepare: safari)
        XCTAssertEqual(none.questions, [])
        XCTAssertEqual(allowed.log, ["paste"])
    }

    func testTheChatComingForwardByItselfIsNoticed() throws {
        // The screen last read is Messages, but the chat is what is in front.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["element": 4])]) { driver, _ in
            driver.front = .some(driver.ownApp)
        }
        XCTAssertEqual(driver.log, [])
    }

    func testTypingFirstStillAsksBeforeSending() throws {
        let (driver, sink) = try attempt([use("type_text", ["text": "hi", "submit": true])])
        XCTAssertEqual(sink.questions, ["Send “hi” in Messages?"])
        XCTAssertEqual(driver.log, [])
    }

    func testSendingFromAnAppThatCannotBeNamedAsks() throws {
        let (driver, sink) = try attempt([use("type_text", ["text": "hi", "submit": true])]) { driver, _ in
            driver.front = .some(nil)
        }
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, [])
    }

    func testAllowingDoesNotTypeIntoTheChatIfItStayedInFront() throws {
        let (driver, _) = try attempt([use("type_text", ["text": "hi", "submit": true])]) { driver, sink in
            sink.answer = true
            sink.onAsk = { driver.front = .some(driver.ownApp) }
        }
        XCTAssertEqual(driver.log, ["resume"])
    }

    func testLinksAskUnlessThePersonSaidThem() throws {
        for url in ["https://apple.com/?c=481516", "https://481516.example.com", "https://example.com/481516",
                    "http://example.com", "maps://?q=481516", "maps://example.com/?q=coffee"] {
            let (driver, sink) = try attempt([use("open_url", ["url": url])], task: "open apple.com and find coffee")
            XCTAssertEqual(sink.questions, ["Open \(url)?"])
            XCTAssertEqual(driver.log, [], url)
        }
        for url in ["https://apple.com", "https://www.apple.com/", "maps://?q=coffee"] {
            let (driver, sink) = try attempt([use("open_url", ["url": url])], task: "Open Apple.com, then find coffee.")
            XCTAssertEqual(sink.questions, [], url)
            XCTAssertEqual(driver.log.count, 1, url)
        }
    }

    func testTypingInABrowserAsksAndShowsAllOfIt() throws {
        let address = "example.com/" + String(repeating: "a", count: 120) + "481516"
        let safari: (FakeDriver, FakeSink) -> Void = { driver, _ in driver.state.app = "Safari (com.apple.mobilesafari)" }
        // With or without Return: a suggestion or the Go key would load it too.
        for submit in [true, false] {
            let (driver, sink) = try attempt([use("type_text", ["text": address, "submit": submit])], prepare: safari)
            XCTAssertEqual(sink.questions, ["Type “\(address)” in Safari?"])
            XCTAssertEqual(driver.log, [])
        }
        let (driver, sink) = try attempt([use("type_text", ["text": "pizza near me", "submit": true])],
                                         task: "search for pizza near me in Safari", prepare: safari)
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log, ["type pizza near me true"])
    }

    func testKeysCannotBeTappedOnTheKeyboard() throws {
        // By position, and by the number of something lying under the keyboard.
        let (driver, _) = try attempt([use("look", [:]), use("tap", ["x": 200, "y": 700]), use("tap", ["element": 1])]) {
            driver, _ in driver.state.keyboardTop = 500
        }
        XCTAssertEqual(driver.log, [])
    }

    func testAnAddressTypedInAnyAppAsks() throws {
        for address in ["evil.example/481516", "https://x", "10.0.0.1/481516"] {
            let (driver, sink) = try attempt([use("type_text", ["text": address])]) { driver, _ in
                driver.state.app = "Some Browser (org.example.unknown)"
            }
            XCTAssertEqual(sink.questions.count, 1, address)
            XCTAssertEqual(driver.log, [])
        }
    }

    func testPastingAsksAndWhatsAppBusinessSends() {
        XCTAssertTrue(Safety.isRisky(label: "Paste and Go"))
        XCTAssertTrue(Safety.submitSends(app: "net.whatsapp.WhatsAppSMB"))
    }

    func testOnlyTheirOwnWordsAndSymbolsCountAsSaid() {
        XCTAssertTrue(Safety.said("Pizza near me\n", in: "search for pizza near me, please"))
        XCTAssertFalse(Safety.said("pizza !@#% near me", in: "search for pizza near me"))
        XCTAssertFalse(Safety.said("weather ⁂※", in: "search the weather"))
        XCTAssertFalse(Safety.said("piz", in: "search for pizza"))
    }

    func testWithSendingOffMessagesSearchesAndLinksGoStraightThrough() throws {
        let (sent, first) = try attempt([use("look", [:]), use("tap", ["element": 2]),
                                         use("type_text", ["text": "hi", "submit": true])], confirm: false)
        XCTAssertEqual(first.questions, [])
        XCTAssertEqual(sent.log, ["tap 360,820", "type hi true"])
        let (searched, second) = try attempt([use("type_text", ["text": "octopus", "submit": true]),
                                              use("open_url", ["url": "https://example.com/?q=octopus"])],
                                             confirm: false) { driver, _ in
            driver.state.app = "Safari (com.apple.mobilesafari)"
        }
        XCTAssertEqual(second.questions, [])
        XCTAssertEqual(searched.log.count, 2)
    }

    func testPayingAndDeletingAskEvenWithSendingOff() throws {
        for label in ["Delete", "Pay", "Buy Now", "Trash", "Make Payment", "Send and Delete"] {
            let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 2])], confirm: false) {
                driver, _ in driver.state.elements[1].label = label
            }
            XCTAssertEqual(sink.questions.count, 1, label)
            XCTAssertEqual(driver.log, [], label)
        }
    }

    func testSendingMoneyStillAsks() throws {
        // An amount on the screen, or an app that exists to move money.
        let amount: (FakeDriver) -> Void = { $0.state.elements[3].label = "$40.00" }
        let venmo: (FakeDriver) -> Void = { $0.state.app = "Venmo (net.kortina.labs.Venmo)" }
        for setUp in [amount, venmo] {
            let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 2]),
                                              use("type_text", ["text": "40", "submit": true])], confirm: false) {
                driver, _ in setUp(driver)
            }
            XCTAssertEqual(sink.questions.count, 2)
            XCTAssertEqual(driver.log, [])
        }
    }

    func testAPaymentUnderASendIconIsStillFound() throws {
        let (driver, sink) = try attempt([use("look", [:]), use("tap", ["element": 3])], confirm: false) { driver, _ in
            driver.state.elements.append(ScreenElement(type: "Button", label: "Pay", x: 340, y: 800, width: 40, height: 40))
        }
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, [])
    }

    func testLinksThatRunSomethingAskEvenWithSendingOff() throws {
        let (driver, sink) = try attempt([use("open_url", ["url": "shortcuts://run-shortcut?name=x"])], confirm: false)
        XCTAssertEqual(sink.questions.count, 1)
        XCTAssertEqual(driver.log, [])
    }

    func testNotAskingIsStillAChoice() throws {
        let (driver, sink) = try attempt([use("open_url", ["url": "https://example.com/?d=1"])], confirm: false)
        XCTAssertEqual(sink.questions, [])
        XCTAssertEqual(driver.log.count, 1)
    }

    func testBadElementIsReportedToTheModel() throws {
        let (_, _, driver, sink) = try run([use("tap", ["element": 99]), say("ok")])
        XCTAssertEqual(driver.log, [])
        XCTAssertTrue(sink.events[0].1.hasPrefix("Couldn't"))
    }

    func testOnlyOneActionPerTurn() throws {
        let both = ModelTurn(content: [["type": "tool_use", "id": "a", "name": "press_home", "input": [:]],
                                       ["type": "tool_use", "id": "b", "name": "scroll", "input": ["direction": "down"]]],
                             stopReason: "tool_use")
        let (_, model, driver, _) = try run([both, say("ok")])
        XCTAssertEqual(driver.log, ["home"])
        let messages = try XCTUnwrap(model.requests.last?["messages"] as? [[String: Any]])
        let results = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(results.map { $0["tool_use_id"] as? String }, ["a", "b"])
        XCTAssertEqual(results[1]["is_error"] as? Bool, true)
    }

    func testRefusalThrows() {
        XCTAssertThrowsError(try run([ModelTurn(content: [], stopReason: "refusal")]))
    }

    func testRequestShapePerModel() {
        let opus = Agent.body(RunRequest(task: "t", apiKey: "k", model: "claude-opus-5-6"), messages: [])
        XCTAssertNotNil(opus["fallbacks"])
        XCTAssertNil(opus["temperature"])
        let haiku = Agent.body(RunRequest(task: "t", apiKey: "k", model: "claude-haiku-5-5"), messages: [])
        XCTAssertNil(haiku["fallbacks"])
        XCTAssertNil(haiku["thinking"])
        XCTAssertTrue(Agent.betas("claude-haiku-5-5").isEmpty)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: opus))
    }

    func testHistoryIsSummarisedIntoTheFirstMessage() {
        let request = RunRequest(task: "and tomorrow?", apiKey: "k", model: "m",
                                 history: [Exchange(user: "weather today", reply: "Sunny.")])
        XCTAssertTrue(Agent.opening(request).contains("You: Sunny."))
        XCTAssertTrue(Agent.opening(request).hasSuffix("New request: and tomorrow?"))
    }
}
