import Core
import Foundation

/// The app's side of the link, to the engine on this iPhone or in a simulator on a Mac.
struct EngineClient {
    let link: EngineLink

    static let phone = EngineClient(link: EngineLink(url: Wire.local, secret: Secret.value, remote: false))

    /// Nil until the address can be read. With no code, the Mac is taken to be
    /// the one this app was built on, which has the same secret.
    static func mac(address: String, code: String) -> EngineClient? {
        guard let url = EngineAddress.url(address) else { return nil }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return EngineClient(link: EngineLink(url: url, secret: code.isEmpty ? Secret.value : code, remote: true))
    }

    /// Nil unless the answer was sealed by our engine,
    /// so anything else holding the port counts as no engine at all.
    private func call(_ path: String, _ body: Data = Data()) async -> (status: Int, body: Data)? {
        if case let .answered(status, body) = await link.call(path, body) { return (status, body) }
        return nil
    }

    func status(after: Int, boot: String) async -> EngineStatus? {
        guard let query = try? JSONEncoder().encode(StatusQuery(after: after, boot: boot)),
              let reply = await call(Wire.statusPath, query) else { return nil }
        return try? JSONDecoder().decode(EngineStatus.self, from: reply.body)
    }

    /// Why a Mac gives no status, for the person to act on. Nil when it does.
    func macProblem() async -> String? {
        guard let query = try? JSONEncoder().encode(StatusQuery(after: .max, boot: "")) else { return nil }
        switch await link.call(Wire.statusPath, query) {
        case .answered: return nil
        case .refused: return "The Mac turned that down. Check the code, and that both run the same version of auto-chat."
        case .unreachable:
            return "Can't reach the Mac. Turn Tailscale on here and there, and run scripts/simulator.sh remote on the Mac."
        }
    }

    /// False when the engine is busy or gone. The API key is in this request.
    func run(_ run: RunRequest) async -> Bool {
        guard let body = try? JSONEncoder().encode(run) else { return false }
        return await call("/run", body)?.status == 200
    }

    func approve(_ verdict: Verdict) async { _ = await call("/approve", (try? JSONEncoder().encode(verdict)) ?? Data()) }
    func stop() async { _ = await call("/stop") }
    func quit() async { _ = await call("/quit") }
}
