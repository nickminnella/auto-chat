import Core
import Foundation

/// One of our Rust programs that works a screen (../Phone, ../Sim), asked one line of JSON at a time.
final class Helper {
    private let path: String, arguments: [String]
    /// What to say when it can't start, given its own reason, and when it stops answering.
    private let unreachable: (String?) -> String, silent: String
    private var process: Process?
    private var requests = Pipe()
    private let lines = Lines()
    private var number = 0

    init(path: String, arguments: [String], silent: String, unreachable: @escaping (String?) -> String) {
        self.path = path
        self.arguments = arguments
        self.silent = silent
        self.unreachable = unreachable
    }

    deinit { process?.terminate() }

    /// Starts it, afresh if it was running, and returns what it says on being ready.
    @discardableResult
    func connect() throws -> [String: Any] {
        process?.terminate()
        lines.reset()
        let started = Process(), answers = Pipe()
        requests = Pipe()
        started.executableURL = URL(fileURLWithPath: path)
        started.arguments = arguments
        started.standardInput = requests
        started.standardOutput = answers
        lines.read(answers.fileHandleForReading)
        try started.run()
        process = started
        let hello = lines.next(within: 90)
        guard let hello, hello["ready"] as? Bool == true else {
            started.terminate()
            throw ModelError(unreachable(hello?["error"] as? String))
        }
        return hello
    }

    @discardableResult
    func ask(_ command: String, _ arguments: [String: Any] = [:], within seconds: Double = 30) throws -> [String: Any] {
        if process?.isRunning != true { try connect() }
        number += 1
        var request = arguments
        request["id"] = number
        request["cmd"] = command
        var line = try JSONSerialization.data(withJSONObject: request)
        line.append(0x0a)
        try requests.fileHandleForWriting.write(contentsOf: line)
        while let reply = lines.next(within: seconds) {
            // A late answer to an earlier request is not this one's.
            guard reply["id"] as? Int == number else { continue }
            if reply["ok"] as? Bool == true { return reply }
            throw ModelError(reply["error"] as? String ?? "The screen refused that.")
        }
        process?.terminate()
        throw ModelError(silent)
    }

    /// For the calls that have no way to fail: what went wrong is logged, and the next look shows it.
    func tell(_ command: String, _ arguments: [String: Any] = [:]) {
        do { try ask(command, arguments) } catch { NSLog("autochat: %@: %@", command, error.localizedDescription) }
    }
}

/// The helper's answers, read on a thread of their own so that waiting for one can give up.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private let arrived = DispatchSemaphore(value: 0)
    private var waiting: [[String: Any]] = []
    private var generation = 0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        waiting = []
        while arrived.wait(timeout: .now()) == .success {}
    }

    func read(_ handle: FileHandle) {
        let mine = generation
        Thread.detachNewThread { [self] in
            var buffer = Data()
            while true {
                let more = handle.availableData
                if more.isEmpty { return }
                buffer.append(more)
                while let end = buffer.firstIndex(of: 0x0a) {
                    let line = Data(buffer[buffer.startIndex..<end])
                    buffer.removeSubrange(buffer.startIndex...end)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    lock.lock()
                    if mine == generation { waiting.append(object); arrived.signal() }
                    lock.unlock()
                }
            }
        }
    }

    func next(within seconds: Double) -> [String: Any]? {
        guard arrived.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return waiting.isEmpty ? nil : waiting.removeFirst()
    }
}
