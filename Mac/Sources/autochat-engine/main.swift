import Core
import Foundation
import MacEngine

// autochat-engine [--simulator <udid> --sim-helper <path>] [--iphone <udid> --helper <path>] --chat <bundle id> [--port <n>]
// Give either screen, or both: each task says which one it is for.
var options: [String: String] = [:]
var rest = CommandLine.arguments.dropFirst()
while let name = rest.popFirst() {
    options[name] = rest.popFirst() ?? ""
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard let chat = options["--chat"], !chat.isEmpty else { fail("Say which app is auto-chat: --chat <bundle id>.") }
do {
    var simulator: RemotePhone?, iphone: RemotePhone?
    var booted: Simulator?
    if let udid = options["--simulator"] {
        guard ProcessInfo.processInfo.environment["DEVELOPER_DIR"] != nil else { fail("Set DEVELOPER_DIR.") }
        guard let helper = options["--sim-helper"] else { fail("Say where the simulator's helper is: --sim-helper <path>.") }
        booted = try Simulator(udid: udid, helper: helper)
        simulator = booted.map { RemotePhone(glass: $0, ownApp: chat) }
    }
    if let udid = options["--iphone"], let helper = options["--helper"] {
        do {
            iphone = RemotePhone(glass: try Device(udid: udid, helper: helper), ownApp: chat)
        } catch {
            // The simulated one still works without it.
            if simulator == nil { throw error }
            FileHandle.standardError.write(Data("autochat: no iPhone: \(error.localizedDescription)\n".utf8))
        }
    }
    guard simulator != nil || iphone != nil else {
        fail("Give --simulator <udid> with --sim-helper <path>, or --iphone <udid> with --helper <path>.")
    }
    // Before listening, so that "the engine is running" means it is ready for a task.
    booted?.waitUntilReady()
    let port = options["--port"].flatMap(UInt16.init) ?? Wire.port
    let engine = try Engine(iphone: iphone, simulator: simulator, secret: Secret.value, port: port)
    FileHandle.standardError.write(Data("autochat: listening on 127.0.0.1:\(port)\n".utf8))
    // The real iPhone is left as it is until there is a task for it.
    simulator?.returnToChat()
    engine.run()
} catch {
    fail(error.localizedDescription)
}
