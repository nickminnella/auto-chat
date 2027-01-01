import Foundation
import Testing
@testable import Core

@Suite(.serialized) final class ChatsTests {
    private func line(_ text: String, _ kind: AgentEvent.Kind = .user) -> Line {
        Line(id: UUID().uuidString, kind: kind, text: text)
    }
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    @Test func testNewChatKeepsTheOldOneInHistory() {
        var chats = Chats(now: at(0))
        #expect(chats.history == [])
        chats.add(line("first"), run: "a", now: at(1))
        chats.startNew(now: at(2))
        #expect(chats.current.lines == [])
        chats.startNew(now: at(3)) // already on an empty one
        chats.add(line("second"), run: "b", now: at(4))
        #expect(chats.history.map(\.title) == ["second", "first"])
    }

    @Test func testLaterLinesOfATaskStayWithItsChat() {
        var chats = Chats(now: at(0))
        chats.add(line("first"), run: "a", now: at(1))
        let first = chats.currentID
        chats.startNew(now: at(2))
        chats.add(line("done", .reply), run: "a", now: at(3))
        #expect(chats.current.lines == [])
        chats.open(first)
        #expect(chats.current.lines.map(\.text) == ["first", "done"])
        #expect(chats.history.count == 1)
    }

    @Test func testDeletingTheOpenChatLeavesAnEmptyOne() {
        var chats = Chats(lines: [line("only")], now: at(0))
        chats.delete(chats.currentID)
        #expect(chats.history == [])
        #expect(chats.current.lines == [])
        chats.add(line("next"), run: "n")
        #expect(chats.history.map(\.title) == ["next"])
    }

    @Test func testTheOldestChatsAreDroppedAndTheStoreSurvivesSaving() throws {
        var chats = Chats(now: at(0))
        for i in 1...(Chats.maxChats + 5) {
            chats.add(line("chat \(i)"), run: "\(i)", now: at(Double(i)))
            chats.startNew(now: at(Double(i)))
        }
        #expect(chats.history.count <= Chats.maxChats)
        #expect(chats.history.first?.title == ("chat \(Chats.maxChats + 5)"))
        #expect(!(chats.history.contains { $0.title == "chat 1" }))
        #expect(try JSONDecoder().decode(Chats.self, from: JSONEncoder().encode(chats)) == chats)
    }

    @Test func testAnEventReadAgainIsNotAddedTwice() {
        var chats = Chats()
        let line = Line(id: "boot-1", kind: .reply, text: "Done.")
        chats.add(line, run: "a")
        chats.startNew()
        chats.add(line, run: "a")
        chats.add(line, run: "b")
        #expect(chats.history.flatMap(\.lines) == [line])
    }
}
