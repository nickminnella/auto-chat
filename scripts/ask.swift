// Gives a task to the engine in the simulator and follows it from Terminal.
// Built by scripts/simulator.sh together with Core and Shared/Secret.swift.
// AUTOCHAT_IPHONE=1 gives it to the real iPhone instead.
// AUTOCHAT_HOST reaches an engine on another Mac (see `simulator.sh remote`),
// and AUTOCHAT_CODE is the code that Mac printed.
import Foundation

@main
struct Ask {
    static let environment = ProcessInfo.processInfo.environment
    static let link: EngineLink = {
        guard let host = environment["AUTOCHAT_HOST"], !host.isEmpty else {
            return EngineLink(url: Wire.local, secret: Secret.value, remote: false)
        }
        guard let url = EngineAddress.url(host) else { fail("AUTOCHAT_HOST is not a name or address: \(host)") }
        return EngineLink(url: url, secret: environment["AUTOCHAT_CODE"] ?? Secret.value, remote: true)
    }()

    /// Nil unless our engine answered.
    static func call(_ path: String, _ body: Data = Data()) async -> (status: Int, body: Data)? {
        if case let .answered(status, body) = await link.call(path, body) { return (status, body) }
        return nil
    }

    /// Tries for a while: a busy Mac can be slow to answer, most of all just after starting.
    static func status(after: Int, boot: String) async -> EngineStatus? {
        guard let query = try? JSONEncoder().encode(StatusQuery(after: after, boot: boot)) else { return nil }
        for attempt in 0..<10 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            if let reply = await call(Wire.statusPath, query) {
                return try? JSONDecoder().decode(EngineStatus.self, from: reply.body)
            }
        }
        return nil
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let task = CommandLine.arguments.dropFirst().joined(separator: " ")
        if task.isEmpty { fail("usage: sh scripts/simulator.sh ask \"your task\"") }
        let chosen = environment["AUTOCHAT_PROVIDER"] ?? "anthropic"
        guard let provider = Provider(rawValue: chosen) else { fail("Unknown provider \(chosen).") }
        guard var seen = await status(after: 0, boot: "") else {
            fail(environment["AUTOCHAT_HOST"]?.isEmpty == false
                ? "That Mac's engine isn't answering. Check AUTOCHAT_CODE, Tailscale, and that simulator.sh remote is running there."
                : "The engine isn't answering. Start it first: sh scripts/simulator.sh start")
        }

        let variable = provider == .anthropic ? "ANTHROPIC_API_KEY" : chosen.uppercased() + "_API_KEY"
        var key = environment[variable] ?? ""
        var typed = [CChar](repeating: 0, count: 1024) // some keys are longer than getpass allows
        if key.isEmpty, readpassphrase("\(provider.title) API key (not shown): ", &typed, typed.count, RPP_ECHO_OFF) != nil {
            key = String(cString: typed)
        }
        if key.isEmpty { fail("No API key. Set \(variable).") }

        let request = RunRequest(task: task, provider: provider, apiKey: key,
                                 model: environment["AUTOCHAT_MODEL"] ?? provider.defaultModel,
                                 speak: false, baseURL: environment["AUTOCHAT_BASE_URL"],
                                 // The simulator, unless the real iPhone is asked for by name.
                                 background: environment["AUTOCHAT_IPHONE"] == nil)
        var last = seen.events.last?.id ?? 0
        guard let body = try? JSONEncoder().encode(request), await call("/run", body)?.status == 200 else {
            fail("The engine is busy with another task.")
        }

        // Ctrl-C stops the task too, not just this window.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { Task { _ = await call("/stop"); print("\nStopped."); exit(130) } }
        interrupt.resume()

        var answered = 0
        var failed = false
        while true {
            guard let now = await status(after: last, boot: seen.boot) else { fail("The engine stopped answering.") }
            seen = now
            for event in now.events where event.id > last {
                if event.kind != .user { print(event.text) }
                if event.kind == .error { failed = true }
                last = event.id
            }
            if let question = now.question, now.questionID != answered {
                answered = now.questionID
                print("\(question) \(now.paused ? "Resume" : "Allow")? [y/N] ", terminator: "")
                fflush(stdout)
                let yes = readLine()?.lowercased().hasPrefix("y") ?? false
                if let verdict = try? JSONEncoder().encode(Verdict(question: answered, allow: yes)) {
                    _ = await call("/approve", verdict)
                }
            }
            if now.state == .idle { break }
            try? await Task.sleep(for: .milliseconds(400))
        }
        if failed { exit(1) }
    }
}
