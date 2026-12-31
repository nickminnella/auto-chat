import Foundation

/// Where an engine on another machine is. It is always spoken to over TLS.
public enum EngineAddress {
    /// Takes what a person types or pastes: an address or name, with or without a port or `https://`.
    public static func url(_ typed: String) -> URL? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") {
            // A bare IPv6 address needs brackets before a port can follow.
            if text.filter({ $0 == ":" }).count > 1, !text.hasPrefix("[") { text = "[\(text)]" }
            text = "https://" + text
        }
        guard !text.contains(" "), var parts = URLComponents(string: text), ["http", "https"].contains(parts.scheme),
              let host = parts.host, !host.isEmpty, ["", "/"].contains(parts.path) else { return nil }
        parts.scheme = "https"
        parts.path = ""
        if parts.port == nil { parts.port = Int(Wire.port) }
        return parts.url
    }
}

/// The Mac makes its own certificate, so no authority vouches for it. Nothing rests on that:
/// every request and answer is sealed with the shared secret, which is what proves who is there.
private final class OwnCertificate: NSObject, URLSessionDelegate, Sendable {
    private let host: String

    init(host: String) { self.host = host }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, space.host == host,
              let trust = space.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// The asking side of the link, to an engine on this phone or on a Mac across the tailnet.
public actor EngineLink {
    public enum Reply: Equatable {
        /// Sealed by our engine, as the answer to this request.
        case answered(status: Int, body: Data)
        /// Something is there, but it has another secret or will not take the request.
        case refused
        case unreachable
    }

    /// The bytes and HTTP status that came back.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    private let url: URL
    private let channel: Channel
    private let remote: Bool
    private let transport: Transport
    /// How far the other machine's clock is ahead of ours, once it has said.
    private var ahead: TimeInterval?

    public init(url: URL, secret: String, remote: Bool, transport: Transport? = nil) {
        self.url = url
        channel = Channel(secret: secret)
        self.remote = remote
        if let transport { self.transport = transport; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        let trust = remote ? url.host.map(OwnCertificate.init) : nil
        let session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
        self.transport = { request in
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    public func call(_ path: String, _ body: Data = Data()) async -> Reply {
        var offset: TimeInterval = 0
        if remote {
            // Only the poll goes by what was heard before. A request that does something asks
            // again, so it is not turned down as stale.
            if path == Wire.statusPath, let ahead {
                offset = ahead
            } else {
                let before = Channel.uptime()
                let reply = await send(Wire.timePath, Data(), offset: 0)
                guard case let .answered(200, data) = reply,
                      let there = try? JSONDecoder().decode(TimeInterval.self, from: data) else { return reply }
                offset = there - (before + Channel.uptime()) / 2
            }
        }
        let reply = await send(path, body, offset: offset)
        if case .answered = reply { ahead = offset } else { ahead = nil }
        return reply
    }

    private func send(_ path: String, _ body: Data, offset: TimeInterval) async -> Reply {
        guard let sealed = try? channel.seal(request: body, path: path, at: Channel.uptime() + offset),
              let target = URL(string: path, relativeTo: url)?.absoluteURL else { return .unreachable }
        var request = URLRequest(url: target, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = sealed.data
        guard let (data, status) = try? await transport(request) else { return .unreachable }
        guard let answer = channel.open(response: data, status: status, to: sealed.id) else { return .refused }
        return .answered(status: status, body: answer)
    }
}

/// The engine's side of the link: only a fresh request sealed with our secret is acted on,
/// and the answer is sealed to that request.
public struct Gate {
    private let channel: Channel
    private var replays: ReplayGuard

    public init(secret: String, started: TimeInterval = Channel.uptime()) {
        channel = Channel(secret: secret)
        replays = ReplayGuard(started: started)
    }

    public mutating func answer(_ request: HTTPRequest, now: TimeInterval = Channel.uptime(),
                                route: (String, Data) -> (Int, Data)) -> Data {
        let refused = HTTPRequest.response(status: 403, body: Data())
        guard request.method == "POST",
              let opened = channel.open(request: request.body, path: request.path) else { return refused }
        let status: Int, body: Data
        if request.path == Wire.timePath {
            // Another machine's clock is not ours, so it asks for ours before it stamps anything.
            // Telling the time changes nothing, so this one request need not be fresh.
            (status, body) = (200, (try? JSONEncoder().encode(now)) ?? Data())
        } else {
            guard replays.admit(id: opened.id, sent: opened.sent, now: now) else { return refused }
            (status, body) = route(request.path, opened.body)
        }
        let sealed = (try? channel.seal(response: body, status: status, to: opened.id)) ?? Data()
        return HTTPRequest.response(status: status, body: sealed)
    }
}
