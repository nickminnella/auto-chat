import Foundation

/// What the app and the engine say to each other, over 127.0.0.1 or a tailnet.
public enum Wire {
    public static let port: UInt16 = 8765
    public static let local = URL(string: "http://127.0.0.1:\(port)")!
    public static let statusPath = "/status"
    public static let timePath = "/time"
}

/// The person's answer to a question, naming which question.
public struct Verdict: Codable, Equatable {
    public var question: Int
    public var allow: Bool
    public init(question: Int, allow: Bool) { self.question = question; self.allow = allow }
}

/// Asks for the events after the last one the app has seen.
public struct StatusQuery: Codable, Equatable {
    public var after: Int
    public var boot: String
    public init(after: Int, boot: String) { self.after = after; self.boot = boot }
}

public struct RunRequest: Codable, Equatable {
    public var task: String
    public var provider: Provider
    /// The key for that provider, and no other.
    public var apiKey: String
    public var model: String
    public var effort: String
    public var speak: Bool
    public var askBeforeSending: Bool
    public var history: [Exchange]
    /// Test override. The engine honours it only when it points at this phone.
    public var baseURL: String?
    /// True for the Mac's simulated iPhone, false for the real one. Nil lets the engine choose,
    /// and it takes over a real screen only when it has no other.
    public var background: Bool?

    public init(task: String, provider: Provider = .anthropic, apiKey: String, model: String, effort: String = "low",
                speak: Bool = true, askBeforeSending: Bool = true, history: [Exchange] = [], baseURL: String? = nil, background: Bool? = nil) {
        self.task = task; self.provider = provider; self.apiKey = apiKey; self.model = model; self.effort = effort
        self.speak = speak; self.askBeforeSending = askBeforeSending; self.history = history; self.baseURL = baseURL
        self.background = background
    }
}

public struct Exchange: Codable, Equatable {
    public var user: String
    public var reply: String
    public init(user: String, reply: String) { self.user = user; self.reply = reply }
}

public struct AgentEvent: Codable, Equatable, Identifiable {
    public enum Kind: String, Codable { case user, note, action, reply, error }
    public var id: Int
    public var run: String
    public var kind: Kind
    public var text: String
    public init(id: Int, run: String, kind: Kind, text: String) {
        self.id = id; self.run = run; self.kind = kind; self.text = text
    }
}

public struct EngineStatus: Codable, Equatable {
    public enum State: String, Codable { case idle, running, asking }
    /// Changes every time the engine starts, so event ids can be told apart.
    public var boot: String
    public var state: State
    public var events: [AgentEvent]
    /// Reply text that is still streaming in.
    public var partial: String
    /// Set while the engine waits for Allow or Don't.
    public var question: String?
    public var questionID: Int
    /// The question is Resume or Stop, not Allow or Don't.
    public var paused: Bool
    /// True when the engine has a real iPhone it can operate.
    public var iphone: Bool?
    public init(boot: String, state: State, events: [AgentEvent], partial: String, question: String?, questionID: Int,
                paused: Bool = false, iphone: Bool? = nil) {
        self.boot = boot; self.state = state; self.events = events; self.partial = partial
        self.question = question; self.questionID = questionID; self.paused = paused
        self.iphone = iphone
    }
}

/// Just enough HTTP/1.1 for the engine's server.
public struct HTTPRequest: Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    /// Returns nil until the whole request has arrived.
    public static func parse(_ data: Data) -> HTTPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2, let url = URLComponents(string: String(first[1])) else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let rest = data[end.upperBound...]
        guard length >= 0, rest.count >= length else { return nil }
        return HTTPRequest(method: String(first[0]), path: url.path, headers: headers,
                           body: Data(rest.prefix(length)))
    }

    public static func response(status: Int, body: Data) -> Data {
        let reason = status == 200 ? "OK" : status == 403 ? "Forbidden" : status == 409 ? "Conflict" : "Bad Request"
        var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        return out
    }
}
