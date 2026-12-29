import Core
import Observation
import SwiftUI
import UIKit

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    struct Asked: Equatable { var id: Int; var text: String; var paused: Bool }
    enum Engine: Equatable { case offline, starting, ready, busy, asking }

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

    private let client = EngineClient()
    private let defaults = UserDefaults.standard
    private var poller: Task<Void, Never>?
    private var boot = ""
    private var lastEvent = 0
    private var transcript: URL { Rearm.documents.appendingPathComponent("chats.json") }

    init() {
        provider = defaults.string(forKey: "provider").flatMap(Provider.init) ?? .anthropic
        models = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { each in
            UserDefaults.standard.string(forKey: Self.modelKey(each)).map { (each, $0) }
        })
        thinkHarder = defaults.bool(forKey: "thinkHarder")
        speak = defaults.object(forKey: "speak") as? Bool ?? true
        askBeforeSending = defaults.object(forKey: "confirmRisky") as? Bool ?? true
        boot = defaults.string(forKey: "boot") ?? ""
        lastEvent = defaults.integer(forKey: "lastEvent")
        load()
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
        Rearm.securePairing()
        poller?.cancel()
        poller = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .milliseconds(isWorking ? 250 : 800))
            }
        }
    }

    func stopPolling() { poller?.cancel() }

    @discardableResult
    func refresh() async -> Bool {
        guard let status = await client.status(after: lastEvent, boot: boot) else {
            if engine != .starting { engine = .offline; partial = ""; question = nil }
            return false
        }
        if status.boot != boot { boot = status.boot; lastEvent = 0; defaults.set(boot, forKey: "boot") }
        let new = status.events.filter { $0.id > lastEvent }
        if let last = new.last {
            for event in new {
                chats.add(Line(id: "\(boot)-\(event.id)", kind: event.kind, text: event.text), run: event.run)
            }
            lastEvent = last.id
            defaults.set(lastEvent, forKey: "lastEvent")
            save()
        }
        partial = status.partial
        question = status.question.map { Asked(id: status.questionID, text: $0, paused: status.paused) }
        switch status.state {
        case .idle: engine = .ready
        case .running: engine = .busy
        case .asking: engine = .asking
        }
        return true
    }

    /// Re-arms if needed, opens the engine and waits for it to answer.
    @discardableResult
    func startEngine() async -> Bool {
        if await refresh() { return true }
        engine = .starting
        notice = nil
        var armError: String?
        if Rearm.isSetUp, await Rearm.tunnelIsUp() { armError = await rearm() }
        guard await UIApplication.shared.open(URL(string: "autochat-engine://start")!) else {
            engine = .offline
            notice = "The engine isn't installed. On a Mac, run scripts/setup-phone.sh once."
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
        await client.quit()
        engine = .offline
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
                          effort: thinkHarder ? "medium" : "low", speak: speak, askBeforeSending: askBeforeSending,
                          history: Array(exchanges.suffix(4)))
    }

    func send(_ text: String) async {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !isWorking else { return }
        guard !apiKey.isEmpty else { notice = "Add your \(provider.title) API key in Settings first."; return }
        notice = nil
        guard await startEngine() else { return }
        if await client.run(request(for: task)) {
            engine = .busy
        } else {
            notice = "The engine is busy or stopped answering."
        }
    }

    func stop() async { await client.stop() }

    func answer(_ allow: Bool, to asked: Asked) async {
        question = nil
        await client.approve(Verdict(question: asked.id, allow: allow))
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
