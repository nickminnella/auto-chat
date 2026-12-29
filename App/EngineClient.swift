import Core
import Foundation

/// The app's side of the loopback link.
struct EngineClient {
    private static let channel = Channel(secret: Secret.value)
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        return URLSession(configuration: configuration)
    }()

    /// Sends a sealed request. Nil unless the answer was sealed by our engine,
    /// so anything else holding the port counts as no engine at all.
    private func call(_ path: String, _ body: Data = Data()) async -> (status: Int, body: Data)? {
        guard let sealed = try? Self.channel.seal(request: body, path: path) else { return nil }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(Wire.port)\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = sealed.data
        guard let (data, response) = try? await Self.session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode,
              let answer = Self.channel.open(response: data, status: status, to: sealed.id) else { return nil }
        return (status, answer)
    }

    func status(after: Int, boot: String) async -> EngineStatus? {
        guard let query = try? JSONEncoder().encode(StatusQuery(after: after, boot: boot)),
              let reply = await call("/status", query) else { return nil }
        return try? JSONDecoder().decode(EngineStatus.self, from: reply.body)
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
