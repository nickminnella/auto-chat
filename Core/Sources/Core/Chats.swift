import Foundation

/// One line in a chat.
public struct Line: Codable, Identifiable, Equatable {
    public var id: String
    public var kind: AgentEvent.Kind
    public var text: String
    public init(id: String, kind: AgentEvent.Kind, text: String) { self.id = id; self.kind = kind; self.text = text }
}

extension Exchange {
    /// What the engine reports for a task that was told to stop.
    public static let stopped = "Stopped."

    /// What was asked and answered, for the model to carry on from. A task that
    /// was stopped is told with what it had done, as the next request may change it.
    public static func list(_ lines: [Line]) -> [Exchange] {
        var all: [Exchange] = [], asked: String?, done: [String] = []
        for line in lines {
            switch line.kind {
            case .user: asked = line.text; done = []
            case .action: done.append(line.text)
            case .reply:
                if let question = asked { all.append(Exchange(user: question, reply: line.text)) }
                asked = nil
            case .error:
                if let question = asked, line.text == stopped {
                    let so = done.isEmpty ? "Nothing had been done." : "Done so far: " + done.joined(separator: "; ") + "."
                    all.append(Exchange(user: question, reply: "I was stopped before finishing. " + so))
                }
                asked = nil
            case .note: break
            }
        }
        return all
    }
}

public struct Chat: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var updated: Date
    public var lines: [Line] = []
    /// The tasks asked here, so their later lines come here too.
    public var runs: [String] = []

    /// The first thing asked.
    public var title: String { lines.first { $0.kind == .user }?.text ?? lines.first?.text ?? "New chat" }
}

/// Every chat kept on the phone, and which one is open.
public struct Chats: Codable, Equatable {
    static let maxChats = 100, maxLines = 200, maxRuns = 50

    private var all: [Chat]
    public private(set) var currentID: String

    public init(lines: [Line] = [], now: Date = Date()) {
        let first = Chat(updated: now, lines: lines)
        all = [first]
        currentID = first.id
    }

    public var current: Chat { all.first { $0.id == currentID } ?? Chat(updated: Date()) }

    /// Chats with something in them, the latest first.
    public var history: [Chat] { all.filter { !$0.lines.isEmpty }.sorted { $0.updated > $1.updated } }

    /// Puts a line in the chat its task was asked in, or else the open one.
    public mutating func add(_ line: Line, run: String, now: Date = Date()) {
        // Going from one Mac to another and back reads the first one's events again.
        guard !all.contains(where: { $0.lines.contains { $0.id == line.id } }) else { return }
        guard let index = all.firstIndex(where: { $0.runs.contains(run) })
                ?? all.firstIndex(where: { $0.id == currentID }) else { return }
        if !all[index].runs.contains(run) { all[index].runs = Array((all[index].runs + [run]).suffix(Self.maxRuns)) }
        all[index].lines = Array((all[index].lines + [line]).suffix(Self.maxLines))
        all[index].updated = now
    }

    public mutating func startNew(now: Date = Date()) {
        if current.lines.isEmpty { return }
        let chat = Chat(updated: now)
        all.append(chat)
        currentID = chat.id
        // The oldest make room.
        if all.count > Self.maxChats, let oldest = history.last?.id { all.removeAll { $0.id == oldest } }
    }

    public mutating func open(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        currentID = id
        all.removeAll { $0.lines.isEmpty && $0.id != id }
    }

    /// Deleting the open chat leaves an empty one.
    public mutating func delete(_ id: String, now: Date = Date()) {
        all.removeAll { $0.id == id }
        if id == currentID {
            let chat = all.first { $0.lines.isEmpty } ?? Chat(updated: now)
            if !all.contains(where: { $0.id == chat.id }) { all.append(chat) }
            currentID = chat.id
        }
    }
}
