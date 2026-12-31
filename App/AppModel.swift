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
    enum Engine: Equatable { case offline, starting, ready, busy, asking }

    /// Who is signed in; empty when nobody is.
    private(set) var user = Keychain.read(account: Keychain.user)
    private(set) var engine: Engine = .offline
    private(set) var chats = Chats()
    var lines: [Line] { chats.current.lines }
    private(set) var partial = ""
    private(set) var question: Asked?
    /// Something the person needs to do, shown above the input bar.
    var notice: String?
    private(set) var rearming = false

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
    /// Saved under the name of the switch it replaced, so that choice carries over.
    var askBeforeSending: Bool { didSet { defaults.set(askBeforeSending, forKey: "confirmRisky") } }

    /// Tasks run on a simulated iPhone on a Mac, so this screen is left alone.
    var onMac: Bool {
        didSet {
            defaults.set(onMac, forKey: "onMac")
            connect()
            if onMac { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        }
    }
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
    /// Each engine's place in its events is kept apart, so switching repeats nothing.
    private var suffix: String { onMac ? ".mac" : "" }
    private var transcript: URL { Rearm.documents.appendingPathComponent("chats.json") }

    init() {
        provider = defaults.string(forKey: "provider").flatMap(Provider.init) ?? .anthropic
        models = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { each in
            UserDefaults.standard.string(forKey: Self.modelKey(each)).map { (each, $0) }
        })
        thinkHarder = defaults.bool(forKey: "thinkHarder")
        speak = defaults.object(forKey: "speak") as? Bool ?? true
        askBeforeSending = defaults.object(forKey: "confirmRisky") as? Bool ?? true
        onMac = defaults.bool(forKey: "onMac")
        macAddress = defaults.string(forKey: "macAddress") ?? ""
        macCode = Keychain.read(account: Keychain.macCode)
        UNUserNotificationCenter.current().delegate = Banners.shared
        connect()
        load()
    }

    /// Points at the engine the settings ask for, forgetting what the last one was doing.
    private func connect() {
        client = onMac ? EngineClient.mac(address: macAddress, code: macCode) : .phone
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
                let aside = Rearm.documents.appendingPathComponent("chats.damaged.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: transcript, to: aside)
            }
            return
        }
        // The single chat of earlier versions becomes the first one.
        let old = Rearm.documents.appendingPathComponent("chat.json")
        guard let lines = try? JSONDecoder().decode([Line].self, from: Data(contentsOf: old)) else { return }
        chats = Chats(lines: lines)
        // Kept until the new file is written, then removed so that deleting a chat really does.
        if save() { try? FileManager.default.removeItem(at: old) }
    }

    var isWorking: Bool { engine == .busy || engine == .asking }

    // MARK: - Engine

    func startPolling() {
        endBackground()
        Rearm.securePairing()
        poller?.cancel()
        poller = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .milliseconds(isWorking ? 250 : 800))
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        endBackground()
    }

    /// A task on the Mac carries on by itself, and nothing there can put a banner on this
    /// phone. iOS allows about half a minute more to watch for one after the app is left.
    func enterBackground() {
        guard onMac, isWorking || sending else { return stopPolling() }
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
            if engine != .starting, !onMac || missed >= 3 { engine = .offline; partial = ""; question = nil }
            return false
        }
        missed = 0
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
        // The engine on this phone puts up its own banners.
        let away = onMac && !quietly && UIApplication.shared.applicationState != .active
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

    /// Re-arms if needed, starts the engine and waits for it to answer.
    /// A Mac's engine is started on the Mac, so there it only looks.
    @discardableResult
    func startEngine() async -> Bool {
        if await refresh() { return true }
        if onMac {
            guard let client else { notice = "Add your Mac's Tailscale address in Settings."; return false }
            notice = await client.macProblem()
            return await refresh()
        }
        engine = .starting
        notice = nil
        var armError: String?
        if Rearm.isSetUp, await Rearm.tunnelIsUp() { armError = await rearm() }
        if let problem = EngineLoader.start() {
            engine = .offline
            notice = armError ?? problem
            return false
        }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            if await refresh() { return true }
        }
        engine = .offline
        notice = armError ?? "The engine didn't start. After a restart, connect LocalDevVPN and tap Start again."
        return false
    }

    /// Nil when the developer image is mounted.
    @discardableResult
    func rearm() async -> String? {
        guard Rearm.isSetUp else { return "Phone setup is missing. Run scripts/setup-phone.sh once." }
        rearming = true
        defer { rearming = false }
        let result = await Rearm.arm()
        return result.hasPrefix("error: ") ? "Couldn't re-arm: " + result.dropFirst(7) : nil
    }

    func quitEngine() async {
        await client?.quit()
        engine = .offline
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
            return nil
        } catch {
            return (error as? Account.Problem)?.message ?? error.localizedDescription
        }
    }

    func signOut() {
        user = ""
        Keychain.write("", account: Keychain.user)
    }

    // MARK: - Chat

    func request(for task: String) -> RunRequest {
        var exchanges: [Exchange] = []
        var asked: String?
        for line in lines {
            if line.kind == .user { asked = line.text }
            if line.kind == .reply, let question = asked { exchanges.append(Exchange(user: question, reply: line.text)); asked = nil }
        }
        let chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return RunRequest(task: task, provider: provider, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                          model: chosen.isEmpty ? provider.defaultModel : chosen,
                          // A Mac would say it out loud over there, to nobody.
                          effort: thinkHarder ? "medium" : "low", speak: speak && !onMac, askBeforeSending: askBeforeSending,
                          history: Array(exchanges.suffix(4)))
    }

    func send(_ text: String) async {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !isWorking else { return }
        guard !apiKey.isEmpty else { notice = "Add your \(provider.title) API key in Settings first."; return }
        notice = nil
        sending = true
        defer { sending = false }
        // Settings can point elsewhere while this waits, and a task meant for one engine must not reach another.
        let target = client?.link
        guard await startEngine(), client?.link === target else { return }
        if await run(task) {
            engine = .busy
        } else {
            notice = "The engine is busy or stopped answering."
        }
    }

    /// False when the engine is busy or gone.
    func run(_ task: String) async -> Bool {
        await client?.run(request(for: task)) ?? false
    }

    func stop() async { await client?.stop() }

    func answer(_ allow: Bool, to asked: Asked) async {
        question = nil
        await client?.approve(Verdict(question: asked.id, allow: allow))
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
