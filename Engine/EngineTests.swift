import AVFoundation
import Core
import Network
import UserNotifications
import XCTest

/// The engine is a UI test that never ends: the only kind of process iOS lets
/// tap and type in other apps. It listens on 127.0.0.1 for the app's requests,
/// runs the model, and carries out the steps itself, so it keeps working while the
/// app is suspended behind whatever is being controlled.
final class AutoEngine: XCTestCase, UNUserNotificationCenterDelegate, AgentSink {
    private let store = Store()
    private var server: Server?
    private let driver = PhoneControl()
    private let voice = Voice()

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
        XCTestTweaks.apply()
    }

    /// A tap that misses or an app that will not open must not end the engine.
    override func record(_ issue: XCTIssue) {
        NSLog("AutoEngine ignored: %@", issue.compactDescription)
    }

    func testEngine() throws {
        let server = try Server(store: store) { [voice] in voice.stop() }
        self.server = server
        setUpNotifications()
        NSLog("AutoEngine: listening on 127.0.0.1:%d", Int(Wire.port))
        // Opening the engine brought it to the front; go back to the chat.
        driver.returnToChat()
        while !store.quitting {
            if let request = store.takeRun() { execute(request) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        server.close()
    }

    private func execute(_ request: RunRequest) {
        voice.stop()
        emit(.user, request.task)
        // Only a server on this phone may stand in for the provider's (used by tests).
        var base: URL?
        if let text = request.baseURL, let url = URL(string: text), ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            base = url
        }
        let client = APIClient(provider: request.provider, apiKey: request.apiKey, baseURL: base,
                               cancelled: { [store] in store.cancelled },
                               idle: { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) })
        var spoken: String
        do {
            spoken = try Agent(model: client, driver: driver, sink: self).run(request)
        } catch is CancellationError {
            emit(.error, Exchange.stopped)
            spoken = ""
        } catch {
            spoken = error.localizedDescription
            emit(.error, spoken)
        }
        streaming("")
        if !spoken.isEmpty {
            // Over another app there is no chat to draw in, so draw a banner.
            if !driver.chatIsFront { notify(title: "auto-chat", body: spoken) }
            if request.speak { voice.say(spoken) }
        }
        store.finishRun()
    }

    // MARK: - AgentSink

    var isCancelled: Bool { store.cancelled }

    func emit(_ kind: AgentEvent.Kind, _ text: String) { store.add(kind, text) }

    func streaming(_ partial: String) { store.setPartial(partial) }

    func ask(_ question: String) -> Bool { hold(question, pause: false) }

    func pause(_ reason: String) -> Bool { hold(reason, pause: true) }

    /// Puts the question in the chat and in a banner, and waits for the answer.
    private func hold(_ question: String, pause: Bool) -> Bool {
        store.ask(question, pause: pause)
        emit(.note, (pause ? "Paused. " : "Waiting for your OK: ") + question)
        notify(title: pause ? "auto-chat paused" : "Allow this?", body: question,
               category: pause ? "PAUSE" : "ASK", id: "ask", question: store.questionID)
        // Someone who has taken their phone back may be a while.
        var patience: TimeInterval = pause ? 1800 : 120
        #if targetEnvironment(simulator)
        patience = 1800 // whoever asked is elsewhere, and no banner from here reaches them
        #endif
        let deadline = Date().addingTimeInterval(patience)
        var answer: Bool?
        while answer == nil, Date() < deadline, !store.cancelled {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            answer = store.answer
        }
        store.clearQuestion()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["ask"])
        if !pause { emit(.note, answer == true ? "Allowed." : "Not allowed.") }
        if pause, answer == true { emit(.note, "Carrying on.") }
        // Let the banner leave before touching the screen again.
        driver.wait(seconds: 0.6)
        return answer == true
    }

    // MARK: - Notifications

    private func setUpNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let allow = UNNotificationAction(identifier: "ALLOW", title: "Allow", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: "DENY", title: "Don't", options: [.destructive])
        let resume = UNNotificationAction(identifier: "ALLOW", title: "Resume", options: [.authenticationRequired])
        let stop = UNNotificationAction(identifier: "DENY", title: "Stop", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "ASK", actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: "PAUSE", actions: [resume, stop], intentIdentifiers: []),
        ])
        // A simulator is watched from Terminal, and nobody is there to answer the prompt.
        #if !targetEnvironment(simulator)
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    private func notify(title: String, body: String, category: String = "", id: String = "reply", question: Int = 0) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.userInfo = ["question": question]
        content.interruptionLevel = .active
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let asked = response.notification.request.content.userInfo["question"] as? Int ?? 0
        if response.actionIdentifier == "ALLOW" { store.reply(true, to: asked) }
        if response.actionIdentifier == "DENY" { store.reply(false, to: asked) }
        // Tapping the banner itself shows the question in the chat.
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            DispatchQueue.main.async { [driver] in driver.returnToChat() }
        }
        completionHandler()
    }
}

/// Speaks with the voice chosen for iOS accessibility (Spoken Content / VoiceOver).
final class Voice: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable { // used from the engine's thread
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Music is turned down only while there is something to say.
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { release() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { release() }

    /// On a phone this shares the app's audio session. While the app has the
    /// microphone open (live mode), it reads replies itself and the session is its.
    private var appIsListening: Bool { AVAudioSession.sharedInstance().category == .playAndRecord }

    private func release() {
        if !synthesizer.isSpeaking, !appIsListening {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func say(_ text: String) {
        guard !appIsListening else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.prefersAssistiveTechnologySettings = true
        synthesizer.speak(utterance)
    }

    func stop() {
        DispatchQueue.main.async { [synthesizer] in synthesizer.stopSpeaking(at: .immediate) }
    }
}

/// Everything the test thread and the server queue both touch.
final class Store {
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

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var cancelled: Bool { locked { stopRequested } }
    var quitting: Bool { locked { quit } }
    var answer: Bool? { locked { approval.answer } }
    var questionID: Int { locked { approval.id } }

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
                                question: approval.question, questionID: approval.id, paused: approval.isPause)
        }
    }
}

/// A loopback-only HTTP server. From another machine it is reached through `tailscale serve`,
/// which forwards to the loopback address.
final class Server {
    private let listener: NWListener
    private let store: Store
    private let onStop: () -> Void
    private let queue = DispatchQueue(label: "autochat.server")
    private var gate = Gate(secret: Secret.value) // touched only on the queue

    init(store: Store, onStop: @escaping () -> Void) throws {
        self.store = store
        self.onStop = onStop
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Wire.port)!)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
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
                if request.path == Wire.timePath || status == "403" { NSLog("AutoEngine: %@ %@", request.path, status) }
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
            store.stop(); onStop()
            return (200, ok)
        case "/quit":
            store.requestQuit(); onStop()
            return (200, ok)
        default:
            return (400, no)
        }
    }
}
