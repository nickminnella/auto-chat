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
    init(_ turns: [ModelTurn]) { self.turns = turns }
    func send(_ request: [String: Any], betas: [String],
              onText: @escaping (String) -> Void, onNote: @escaping (String) -> Void) throws -> ModelTurn {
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
    func screen(withImage: Bool) -> ScreenState { state }
    func openApp(_ name: String) throws -> String { log.append("open \(name)"); return "Opened \(name)." }
    func tap(x: Int, y: Int, long: Bool) { log.append("tap \(x),\(y)") }
    func type(_ text: String, submit: Bool) throws { log.append("type \(text) \(submit)") }
    func scroll(_ direction: ScrollDirection) { log.append("scroll \(direction)") }
    func openURL(_ url: URL) throws { log.append("url \(url)") }
    func pressHome() { log.append("home") }
    func returnToChat() { log.append("return"); front = .some(ownApp) }
    func resume() { log.append("resume") }
    func wait(seconds: Double) {}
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

    func testNothingCanBeDoneToTheChatAfterReturningToIt() throws {
        let (driver, _) = try attempt([use("look", [:]), use("return_to_chat", [:]), use("tap", ["x": 30, "y": 110]),
                                       use("tap", ["element": 4]), use("type_text", ["text": "x"]),
                                       use("scroll", ["direction": "left"])])
        XCTAssertEqual(driver.log, ["return"])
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
