import Core
import Foundation
import Network

/// The engine: listens on 127.0.0.1 for the app's requests, runs the model and carries
/// out the steps on the screen the request asks for, a real iPhone or a simulated one.
/// It runs on this Mac, so it keeps going while the app is suspended.
public final class Engine: AgentSink {
    private let store = Store()
    private let iphone: RemotePhone?, simulator: RemotePhone?
    /// The screen of the task in hand.
    private var phone: RemotePhone?
    private let server: Server

    public init(iphone: RemotePhone?, simulator: RemotePhone?, secret: String, port: UInt16) throws {
        self.iphone = iphone
        self.simulator = simulator
        store.iphone = iphone != nil
        server = try Server(store: store, secret: secret, port: port)
    }

    /// Returns when the app asks the engine to quit.
    public func run() {
        while !store.quitting {
            if let request = store.takeRun() { execute(request) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        server.close()
    }

    private func execute(_ request: RunRequest) {
        emit(.user, request.task)
        phone = request.background == false ? iphone : request.background == true ? simulator : simulator ?? iphone
        guard let phone else {
            emit(.error, request.background == true
                ? "Your Mac has no simulated iPhone running. Run sh scripts/simulator.sh remote on it."
                : "Your Mac has no iPhone to operate. Plug it in, unlock it and run sh scripts/simulator.sh remote again, or choose In the background in Settings.")
            store.finishRun()
            return
        }
        // Only a server on this Mac may stand in for the provider's (used by tests).
        var base: URL?
        if let text = request.baseURL, let url = URL(string: text), ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            base = url
        }
        let client = APIClient(provider: request.provider, apiKey: request.apiKey, baseURL: base,
                               cancelled: { [store] in store.cancelled },
                               idle: { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) })
        do {
            try Agent(model: client, driver: phone, sink: self).run(request)
        } catch is CancellationError {
            emit(.error, Exchange.stopped)
        } catch {
            emit(.error, error.localizedDescription)
        }
        streaming("")
        store.finishRun()
    }

    // MARK: - AgentSink

    public var isCancelled: Bool { store.cancelled }
    public func emit(_ kind: AgentEvent.Kind, _ text: String) { store.add(kind, text) }
    public func streaming(_ partial: String) { store.setPartial(partial) }
    public func ask(_ question: String) -> Bool { hold(question, pause: false) }
    public func pause(_ reason: String) -> Bool { hold(reason, pause: true) }

    /// Puts the question in the chat and waits for the answer.
    private func hold(_ question: String, pause: Bool) -> Bool {
        store.ask(question, pause: pause)
        emit(.note, (pause ? "Paused. " : "Waiting for your OK: ") + question)
        // The Mac can't put a banner on that screen, so a question brings the chat forward.
        // A pause is not: they have just taken the screen for something else.
        if !pause { phone?.returnToChat() }
        let deadline = Date().addingTimeInterval(1800)
        var answer: Bool?
        while answer == nil, Date() < deadline, !store.cancelled {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            answer = store.answer
        }
        store.clearQuestion()
        if !pause { emit(.note, answer == true ? "Allowed." : "Not allowed.") }
        if pause, answer == true { emit(.note, "Carrying on.") }
        return answer == true
    }
}

/// Everything the engine's thread and the server queue both touch.
final class Store: @unchecked Sendable { // guarded by the lock
    private let lock = NSLock()
    private let boot = UUID().uuidString
    private var events: [AgentEvent] = []
    private var nextID = 1
    private var run = ""
    private var partial = ""
    private var approval = Approval()
    private var pending: RunRequest?
    private var busy = false
    private var stopRequested = false
    private var quit = false
    /// Set once, before the server starts.
    var iphone = false

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var cancelled: Bool { locked { stopRequested } }
    var quitting: Bool { locked { quit } }
    var answer: Bool? { locked { approval.answer } }

    func submit(_ request: RunRequest) -> Bool {
        locked {
            if busy { return false }
            busy = true; stopRequested = false; pending = request; run = UUID().uuidString
            return true
        }
    }
    func takeRun() -> RunRequest? { locked { defer { pending = nil }; return pending } }
    func finishRun() { locked { busy = false; stopRequested = false; partial = "" } }
    func stop() { locked { if busy { stopRequested = true } } }
    func requestQuit() { locked { quit = true; stopRequested = true } }

    func add(_ kind: AgentEvent.Kind, _ text: String) {
        locked {
            events.append(AgentEvent(id: nextID, run: run, kind: kind, text: text))
            nextID += 1
            if events.count > 300 { events.removeFirst(events.count - 300) }
        }
    }
    func setPartial(_ text: String) { locked { partial = text } }
    func ask(_ text: String, pause: Bool) { locked { approval.ask(text, pause: pause) } }
    func reply(_ allow: Bool, to question: Int) { locked { approval.reply(allow, to: question) } }
    func clearQuestion() { locked { approval.clear() } }

    func status(after: Int, boot seen: String?) -> EngineStatus {
        locked {
            let from = seen == boot ? after : 0
            return EngineStatus(boot: boot, state: approval.question != nil ? .asking : busy ? .running : .idle,
                                events: events.filter { $0.id > from }, partial: partial,
                                question: approval.question, questionID: approval.id, paused: approval.isPause,
                                iphone: iphone)
        }
    }
}

/// A loopback-only HTTP server. From another machine it is reached through `tailscale serve`,
/// which forwards to the loopback address.
final class Server: @unchecked Sendable { // `gate` is touched only on the queue
    private let listener: NWListener
    private let store: Store
    private let queue = DispatchQueue(label: "autochat.server")
    private var gate: Gate

    init(store: Store, secret: String, port: UInt16) throws {
        self.store = store
        gate = Gate(secret: secret)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.stateUpdateHandler = { state in
            if case .failed = state {
                FileHandle.standardError.write(Data("Port \(port) is taken. Is another engine running?\n".utf8))
                exit(1)
            }
        }
        listener.start(queue: queue)
    }

    func close() { listener.cancel() }

    private func read(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = soFar
            if let data { buffer.append(data) }
            if let request = HTTPRequest.parse(buffer) {
                let reply = self.gate.answer(request, route: self.route)
                // Another machine asks the time after missing an answer, so these show a shaky link.
                let status = String(decoding: reply.prefix(12).suffix(3), as: UTF8.self)
                if request.path == Wire.timePath || status == "403" { NSLog("autochat: %@ %@", request.path, status) }
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            } else if complete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private func route(_ path: String, _ body: Data) -> (Int, Data) {
        let ok = Data(#"{"ok":true}"#.utf8), no = Data(#"{"ok":false}"#.utf8)
        switch path {
        case Wire.statusPath:
            guard let query = try? JSONDecoder().decode(StatusQuery.self, from: body) else { return (400, no) }
            let status = store.status(after: query.after, boot: query.boot)
            return (200, (try? JSONEncoder().encode(status)) ?? no)
        case "/run":
            guard let run = try? JSONDecoder().decode(RunRequest.self, from: body) else { return (400, no) }
            return store.submit(run) ? (200, ok) : (409, no)
        case "/approve":
            guard let verdict = try? JSONDecoder().decode(Verdict.self, from: body) else { return (400, no) }
            store.reply(verdict.allow, to: verdict.question)
            return (200, ok)
        case "/stop":
            store.stop()
            return (200, ok)
        case "/quit":
            store.requestQuit()
            return (200, ok)
        default:
            return (400, no)
        }
    }
}
