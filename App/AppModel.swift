import AVFoundation
import Core
import Observation
import SwiftUI
import UIKit
import UserNotifications

/// Shows a banner even while iOS still counts the app as in front, as it can for a moment on leaving.
private final class Banners: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Banners()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    struct Asked: Equatable { var id: Int; var text: String; var paused: Bool }
    enum Engine: Equatable { case offline, ready, busy, asking }

    /// A simulator is on the Mac itself, so its engine needs no address or code.
    static let simulated: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }()

    /// Who is signed in; empty when nobody is.
    private(set) var user = Keychain.read(account: Keychain.user)
    private(set) var engine: Engine = .offline
    private(set) var chats = Chats()
    var lines: [Line] { chats.current.lines }
    private(set) var partial = ""
    private(set) var question: Asked?
    /// Something the person needs to do, shown above the input bar.
    var notice: String?
    /// Nil until the Mac has said whether it has a real iPhone to operate.
    private(set) var macHasIPhone: Bool?

    var provider: Provider { didSet { defaults.set(provider.rawValue, forKey: "provider") } }
    private var keys = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, Keychain.read($0)) })
    private var models: [Provider: String]

    /// The key and model of the selected provider.
    var apiKey: String { key(for: provider) }
    var model: String { model(for: provider) }

    func key(for provider: Provider) -> String { keys[provider] ?? "" }
    func setKey(_ value: String, for provider: Provider) {
        guard value != key(for: provider) else { return }
        keys[provider] = value
        Keychain.write(value.trimmingCharacters(in: .whitespacesAndNewlines), for: provider)
    }
    func model(for provider: Provider) -> String { models[provider] ?? provider.defaultModel }
    func setModel(_ value: String, for provider: Provider) {
        models[provider] = value
        defaults.set(value, forKey: Self.modelKey(provider))
    }
    /// Claude keeps the name its choice was first saved under.
    private static func modelKey(_ provider: Provider) -> String {
        provider == .anthropic ? "model" : "model." + provider.rawValue
    }
    var thinkHarder: Bool { didSet { defaults.set(thinkHarder, forKey: "thinkHarder") } }
    var speak: Bool { didSet { defaults.set(speak, forKey: "speak") } }
    /// A spoken conversation: the microphone stays open and replies are read out.
    var liveMode: Bool {
        didSet {
            defaults.set(liveMode, forKey: "liveMode")
            listeningPaused = false
            if liveMode { Task { await startLive() } } else { stopLive() }
        }
    }
    let voice = LiveVoice()
    /// What is being said to it now.
    private(set) var hearing = ""
    /// While they type or change settings, what is said is not for auto-chat.
    var muted = false { didSet { if muted != oldValue { forgetHeard() } } }
    private var talk = LiveTalk()
    private var clock: Task<Void, Never>?
    private var lastBusy = Date()
    /// Nothing heard from this engine yet, so its events are not news to read out.
    private var fresh = true
    /// Saved under the name of the switch it replaced, so that choice carries over.
    var askBeforeSending: Bool { didSet { defaults.set(askBeforeSending, forKey: "confirmRisky") } }

    /// Tasks run on a simulated iPhone on the Mac, so this screen is left alone.
    var onMac: Bool { didSet { defaults.set(onMac, forKey: "onMac") } }
    /// Tasks are carried out on the screen this app is on.
    var operatesThisScreen: Bool { Self.simulated || !onMac }
    var macAddress: String { didSet { defaults.set(macAddress, forKey: "macAddress"); connect() } }
    var macCode: String {
        didSet {
            Keychain.write(macCode.trimmingCharacters(in: .whitespacesAndNewlines), account: Keychain.macCode)
            connect()
        }
    }

    /// Nil while the Mac's address can't be read.
    private var client: EngineClient?
    private let defaults = UserDefaults.standard
    private var poller: Task<Void, Never>?
    private var background = UIBackgroundTaskIdentifier.invalid
    private var boot = ""
    private var lastEvent = 0
    /// Polls in a row that got no answer.
    private var missed = 0
    /// A task is on its way to the engine, which does not call itself busy yet.
    private(set) var sending = false
    /// How often they have said stop, so that nothing said before it still happens.
    private var stops = 0
    /// Said while a task was being stopped to make way, and not yet sent.
    private var waiting: [String] = []
    /// The last question read out.
    private var voiced = ""
    /// A task being replaced stops without a word about it.
    private var stopQuietly = false
    /// They paused listening, and only they start it again.
    private var listeningPaused = false
    /// Each engine's place in its events is kept apart, so switching repeats nothing.
    private var suffix: String { Self.simulated ? "" : ".mac" }
    private var transcript: URL { URL.documentsDirectory.appendingPathComponent("chats.json") }
    private let speaker = AVSpeechSynthesizer()
    private let standby = Standby()

    init() {
        provider = defaults.string(forKey: "provider").flatMap(Provider.init) ?? .anthropic
        models = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { each in
            UserDefaults.standard.string(forKey: Self.modelKey(each)).map { (each, $0) }
        })
        thinkHarder = defaults.bool(forKey: "thinkHarder")
        speak = defaults.object(forKey: "speak") as? Bool ?? true
        liveMode = defaults.bool(forKey: "liveMode")
        askBeforeSending = defaults.object(forKey: "confirmRisky") as? Bool ?? true
        onMac = defaults.bool(forKey: "onMac")
        macAddress = defaults.string(forKey: "macAddress") ?? ""
        macCode = Keychain.read(account: Keychain.macCode)
        UNUserNotificationCenter.current().delegate = Banners.shared
        connect()
        load()
        voice.heard = { [weak self] in self?.heard($0) }
        voice.finished = { [weak self] in
            // Its own words may still be in the transcript, unless they have started on theirs.
            guard let self, talk.heard.isEmpty else { return }
            talk.forget()
            voice.restart()
        }
    }

    /// Points at the engine the settings ask for, forgetting what the last one was doing.
    private func connect() {
        client = Self.simulated ? .local : EngineClient.mac(address: macAddress, code: macCode)
        // Its banners come from here: a Mac cannot put one on this screen.
        if client != nil, !Self.simulated {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        macHasIPhone = nil
        fresh = true
        forgetHeard()
        missed = 0
        engine = .offline
        partial = ""
        question = nil
        notice = nil
        boot = defaults.string(forKey: "boot" + suffix) ?? ""
        lastEvent = defaults.integer(forKey: "lastEvent" + suffix)
    }

    private func load() {
        if let data = try? Data(contentsOf: transcript) {
            if let saved = try? JSONDecoder().decode(Chats.self, from: data) {
                chats = saved
            } else {
                // Set aside rather than written over by the next save.
                let aside = URL.documentsDirectory.appendingPathComponent("chats.damaged.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: transcript, to: aside)
            }
            return
        }
        // The single chat of earlier versions becomes the first one.
        let old = URL.documentsDirectory.appendingPathComponent("chat.json")
        guard let lines = try? JSONDecoder().decode([Line].self, from: Data(contentsOf: old)) else { return }
        chats = Chats(lines: lines)
        // Kept until the new file is written, then removed so that deleting a chat really does.
        if save() { try? FileManager.default.removeItem(at: old) }
    }

    var isWorking: Bool { engine == .busy || engine == .asking }

    // MARK: - Engine

    func startPolling() {
        endBackground()
        standby.stop(after: speaker)
        Task { await startLive() }
        poller?.cancel()
        poller = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .milliseconds(isWorking ? 250 : 800))
                // Left behind with a task: over once that has ended and the answer has been read.
                if standby.running, standby.expired || engine == .ready && !sending && !speaker.isSpeaking { stopPolling() }
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        endBackground()
        standby.stop(after: speaker)
    }

    /// A task on the Mac carries on by itself, and nothing there can speak or put a banner on
    /// this phone, so the app keeps watching until it ends.
    func enterBackground() {
        // A task that takes another app to the front is still talked to there.
        // Leaving with nothing going on closes the microphone.
        if voice.running {
            if isWorking || sending { return }
            stopLive()
        }
        guard !Self.simulated, isWorking || sending else { return stopPolling() }
        if standby.start() { return }
        background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.stopPolling() }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    /// `quietly` is for a caller that will say what it finds itself.
    @discardableResult
    func refresh(quietly: Bool = false) async -> Bool {
        guard let client else { return false }
        let status = await client.status(after: lastEvent, boot: boot)
        // Settings may have pointed somewhere else while this was on its way.
        guard client.link === self.client?.link else { return false }
        guard let status else {
            missed += 1
            // Over a network one lost answer means little, and showing it would flicker the screen.
            if Self.simulated || missed >= 3 { engine = .offline; partial = ""; question = nil }
            return false
        }
        missed = 0
        macHasIPhone = status.iphone
        if status.boot != boot { boot = status.boot; lastEvent = 0; defaults.set(boot, forKey: "boot" + suffix) }
        let new = status.events.filter { $0.id > lastEvent }
        if let last = new.last {
            for event in new {
                chats.add(Line(id: "\(boot)-\(event.id)", kind: event.kind, text: event.text), run: event.run)
            }
            lastEvent = last.id
            defaults.set(lastEvent, forKey: "lastEvent" + suffix)
            save()
        }
        if voice.running, !fresh {
            for event in new where event.kind == .reply || event.kind == .error {
                if stopQuietly, event.text == Exchange.stopped { continue }
                voice.say(event.text)
            }
            // Once each: a status sent before their answer arrived still has the question.
            if let asked = status.question, voiced != "\(boot)-\(status.questionID)" {
                voiced = "\(boot)-\(status.questionID)"
                voice.say(status.paused ? "Paused. \(asked) You can also just tell me to." : "I need your OK. \(asked) Tap Allow, or tell me not to.")
            }
        } else if speak, !fresh, !quietly, !muted {
            // One voice at a time: the newest answer is the one worth hearing.
            if let said = new.last(where: { $0.kind == .reply }) {
                speaker.stopSpeaking(at: .immediate)
                if standby.running { standby.turnOthersDown() }
                speaker.speak(Speaking.utterance(said.text))
            }
        }
        fresh = false
        let away = !Self.simulated && !quietly && UIApplication.shared.applicationState != .active
        if away {
            if let asked = status.question, question?.id != status.questionID { banner("Open auto-chat to answer", asked) }
            if let said = new.last(where: { $0.kind == .reply || $0.kind == .error }) { banner("auto-chat", said.text) }
        }
        partial = status.partial
        question = status.question.map { Asked(id: status.questionID, text: $0, paused: status.paused) }
        switch status.state {
        case .idle: engine = .ready
        case .running: engine = .busy
        case .asking: engine = .asking
        }
        if background != .invalid, engine == .ready, !sending { stopPolling() }
        return true
    }

    private func banner(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "mac", content: content, trigger: nil))
    }

    /// For Siri: waits a moment for the Mac, so a short answer is heard without opening the app.
    func outcome(until deadline: Date) async -> String {
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
            guard await refresh(quietly: true) else { continue }
            if let question { return "I need your OK. Open auto-chat to answer: \(question.text)" }
            if engine == .ready {
                let answer = lines.reversed().prefix { $0.kind != .user }.first { $0.kind == .reply || $0.kind == .error }
                return answer?.text ?? "Done."
            }
        }
        return "Still working on it. Open auto-chat to see how it goes."
    }

    /// The engine is started on the Mac, so from here it can only be looked for.
    @discardableResult
    func findEngine() async -> Bool {
        if await refresh() { return true }
        guard !Self.simulated else {
            notice = "Start the engine on your Mac: sh scripts/simulator.sh"
            return false
        }
        guard let client else { notice = "Add your Mac's Tailscale address in Settings."; return false }
        notice = await client.macProblem()
        return await refresh()
    }

    // MARK: - Signing in

    var signInIsSetUp: Bool { Account.reveal(Endpoint.signIn, Endpoint.mask) != nil }

    /// Nil when that worked, otherwise why not. The password is not kept.
    func signIn(_ username: String, _ password: String, creating: Bool) async -> String? {
        guard let url = Account.reveal(creating ? Endpoint.signUp : Endpoint.signIn, Endpoint.mask) else {
            return Account.Problem.notSetUp.message
        }
        do {
            user = try await Account.enter(username: username, password: password, creating: creating, at: url)
            Keychain.write(user, account: Keychain.user)
            Task { await startLive() }
            return nil
        } catch {
            return (error as? Account.Problem)?.message ?? error.localizedDescription
        }
    }

    func signOut() {
        stopLive()
        user = ""
        Keychain.write("", account: Keychain.user)
    }

    // MARK: - Chat

    func request(for task: String) -> RunRequest {
        let chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return RunRequest(task: task, provider: provider, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                          model: chosen.isEmpty ? provider.defaultModel : chosen,
                          // A Mac would say it out loud over there, to nobody, so replies are
                          // read out here instead.
                          effort: thinkHarder ? "medium" : "low", speak: false,
                          askBeforeSending: askBeforeSending, history: Array(Exchange.list(lines).suffix(4)),
                          // The app in a simulator can only mean the simulator.
                          background: Self.simulated || onMac)
    }

    func send(_ text: String) async {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !isWorking else { return }
        guard !apiKey.isEmpty else { notice = "Add your \(provider.title) API key in Settings first."; return }
        notice = nil
        sending = true
        let since = stops
        stopQuietly = false
        defer { sending = false }
        // Settings can point elsewhere while this waits, and a task meant for one engine must not reach another.
        let target = client?.link
        guard await findEngine(), client?.link === target, stops == since else { return }
        if await run(task) {
            engine = .busy
            // Said while it was on its way, when there was nothing there to stop.
            if stops != since { await client?.stop() }
        } else {
            notice = "The engine is busy or stopped answering."
        }
    }

    /// False when the engine is busy or gone.
    func run(_ task: String) async -> Bool {
        await client?.run(request(for: task)) ?? false
    }

    /// They want it all to stop, what they said before included.
    func stop() async {
        stops += 1
        waiting = []
        await client?.stop()
    }

    func answer(_ allow: Bool, to asked: Asked) async {
        question = nil
        await client?.approve(Verdict(question: asked.id, allow: allow))
    }

    // MARK: - Live mode

    private var doing: LiveTalk.Doing {
        switch engine {
        case .asking: return question?.paused == true ? .paused : .asking
        case .busy: return .working
        default: return sending || !waiting.isEmpty ? .working : .idle
        }
    }

    /// Opens the microphone, if live mode is on and the app is in front.
    func startLive() async {
        guard liveMode, !listeningPaused, !user.isEmpty,
              UIApplication.shared.applicationState != .background else { return }
        await voice.start()
        guard voice.running, liveMode else { return voice.stop() }
        lastBusy = Date()
        clock?.cancel()
        clock = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                tick()
            }
        }
    }

    /// The mic button.
    func toggleListening() {
        listeningPaused = voice.running
        if voice.running { stopLive() } else { Task { await startLive() } }
    }

    func stopLive() {
        clock?.cancel()
        clock = nil
        voice.stop()
        forgetHeard()
    }

    private func forgetHeard() {
        talk.forget()
        hearing = ""
        voice.restart()
    }

    private func heard(_ text: String) {
        guard !muted else { return }
        // Behind an app that is making sound, what is heard is as likely that sound.
        let noisy = UIApplication.shared.applicationState == .background
            && AVAudioSession.sharedInstance().isOtherAudioPlaying
        act(talk.hear(text, at: Date(), saying: voice.saying, doing: doing, onlyStop: noisy))
    }

    private func tick() {
        act(talk.tick(at: Date(), doing: doing))
        // Behind another app, the microphone closes a minute after there is nothing left to follow up.
        // Talk alone does not put it off, or a room with people in it never would.
        if doing != .idle || voice.saying != nil { lastBusy = Date() }
        let idle = Date().timeIntervalSince(lastBusy)
        if UIApplication.shared.applicationState == .background, idle > (talk.heard.isEmpty ? 60 : 75) {
            stopLive()
            stopPolling()
        }
    }

    private func act(_ moves: [LiveTalk.Move]) {
        for move in moves {
            switch move {
            case .hush: voice.hush()
            case .interrupt: Task { stopQuietly = true; await client?.stop() }
            // What stops it going through is said, as they may not be looking.
            case .send(let text): Task { await follow(text); if let notice { voice.say(notice) } }
            case .stop: Task { stopQuietly = false; await stop() }
            case .answer(let yes): if let question { Task { await answer(yes, to: question) } }
            case .tapToAllow: voice.say("To allow that, tap Allow.")
            case .stillPaused: voice.say("Still paused. Tell me to carry on, or to stop.")
            case .restart: voice.restart()
            }
        }
        hearing = talk.heard
    }

    /// A request that may come while a task runs: that one is stopped, and this
    /// is the next, which is told what it had done.
    func follow(_ text: String) async {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if !isWorking, !sending, waiting.isEmpty { return await send(words) }
        notice = nil
        stopQuietly = true
        waiting.append(words)
        let since = stops, mine = waiting.count
        // A step under way, such as a wait, is finished first.
        for _ in 0..<60 {
            // Said more since, or said stop: that call takes it from here.
            guard stops == since, waiting.count == mine else { return }
            await refresh(quietly: true)
            if !sending {
                guard stops == since, waiting.count == mine else { return }
                if !isWorking {
                    let all = waiting.joined(separator: ". ")
                    waiting = []
                    return await send(all)
                }
                // Again each time: one sent before the task arrived found nothing to stop.
                await client?.stop()
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        waiting = []
        notice = "Couldn't pass that on: “\(words)”"
    }

    func newChat() {
        chats.startNew()
        save()
    }

    func openChat(_ id: String) {
        chats.open(id)
        save()
    }

    func deleteChat(_ id: String) {
        chats.delete(id)
        save()
    }

    @discardableResult
    private func save() -> Bool {
        (try? JSONEncoder().encode(chats).write(to: transcript, options: .atomic)) != nil
    }
}
