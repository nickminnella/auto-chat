import XCTest
@testable import Core

final class ChatsTests: XCTestCase {
    private func line(_ text: String, _ kind: AgentEvent.Kind = .user) -> Line {
        Line(id: UUID().uuidString, kind: kind, text: text)
    }
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    func testNewChatKeepsTheOldOneInHistory() {
        var chats = Chats(now: at(0))
        XCTAssertEqual(chats.history, [])
        chats.add(line("first"), run: "a", now: at(1))
        chats.startNew(now: at(2))
        XCTAssertEqual(chats.current.lines, [])
        chats.startNew(now: at(3)) // already on an empty one
        chats.add(line("second"), run: "b", now: at(4))
        XCTAssertEqual(chats.history.map(\.title), ["second", "first"])
    }

    func testLaterLinesOfATaskStayWithItsChat() {
        var chats = Chats(now: at(0))
        chats.add(line("first"), run: "a", now: at(1))
        let first = chats.currentID
        chats.startNew(now: at(2))
        chats.add(line("done", .reply), run: "a", now: at(3))
        XCTAssertEqual(chats.current.lines, [])
        chats.open(first)
        XCTAssertEqual(chats.current.lines.map(\.text), ["first", "done"])
        XCTAssertEqual(chats.history.count, 1)
    }

    func testDeletingTheOpenChatLeavesAnEmptyOne() {
        var chats = Chats(lines: [line("only")], now: at(0))
        chats.delete(chats.currentID)
        XCTAssertEqual(chats.history, [])
        XCTAssertEqual(chats.current.lines, [])
        chats.add(line("next"), run: "n")
        XCTAssertEqual(chats.history.map(\.title), ["next"])
    }

    func testTheOldestChatsAreDroppedAndTheStoreSurvivesSaving() throws {
        var chats = Chats(now: at(0))
        for i in 1...(Chats.maxChats + 5) {
            chats.add(line("chat \(i)"), run: "\(i)", now: at(Double(i)))
            chats.startNew(now: at(Double(i)))
        }
        XCTAssertLessThanOrEqual(chats.history.count, Chats.maxChats)
        XCTAssertEqual(chats.history.first?.title, "chat \(Chats.maxChats + 5)")
        XCTAssertFalse(chats.history.contains { $0.title == "chat 1" })
        XCTAssertEqual(try JSONDecoder().decode(Chats.self, from: JSONEncoder().encode(chats)), chats)
    }

    func testAnEventReadAgainIsNotAddedTwice() {
        var chats = Chats()
        let line = Line(id: "boot-1", kind: .reply, text: "Done.")
        chats.add(line, run: "a")
        chats.startNew()
        chats.add(line, run: "a")
        chats.add(line, run: "b")
        XCTAssertEqual(chats.history.flatMap(\.lines), [line])
    }
}
