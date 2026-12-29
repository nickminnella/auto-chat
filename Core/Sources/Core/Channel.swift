import CryptoKit
import Foundation

/// Seals everything the app and the engine say to each other, with keys made
/// from the secret both were built with. The secret itself is never sent, so
/// whatever else might be listening on the port can neither read a request
/// (which carries the API key) nor make up an answer.
public struct Channel {
    private let key: SymmetricKey

    /// Part of the key. Change it whenever a request changes meaning, so an app and
    /// an engine from different builds cannot talk: an older engine once sent
    /// whatever key it was given to Anthropic.
    private static let version = "autochat channel 2"

    public init(secret: String) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(secret.utf8)),
                                     info: Data(Channel.version.utf8), outputByteCount: 32)
    }

    /// Seconds on a clock both processes share and that setting the time cannot move.
    public static func uptime() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    /// The id is the seal's random nonce; the answer has to be sealed to it.
    public func seal(request body: Data, path: String, at time: TimeInterval = Channel.uptime()) throws -> (data: Data, id: Data) {
        var stamp = time.bitPattern.bigEndian
        var plain = Data(bytes: &stamp, count: 8)
        plain.append(body)
        let box = try ChaChaPoly.seal(plain, using: key, authenticating: Data("request \(path)".utf8))
        return (box.combined, Data(box.nonce))
    }

    /// Nil unless it was sealed with our secret, for this path, and is unchanged.
    public func open(request data: Data, path: String) -> (body: Data, id: Data, sent: TimeInterval)? {
        guard let box = try? ChaChaPoly.SealedBox(combined: data),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: Data("request \(path)".utf8)),
              plain.count >= 8 else { return nil }
        let bits = plain.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (Data(plain.dropFirst(8)), Data(box.nonce), TimeInterval(bitPattern: bits))
    }

    public func seal(response body: Data, status: Int, to id: Data) throws -> Data {
        try ChaChaPoly.seal(body, using: key, authenticating: label(status, id)).combined
    }

    /// Nil unless our engine sealed it, as the answer to this request, with this status.
    public func open(response data: Data, status: Int, to id: Data) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: data) else { return nil }
        return try? ChaChaPoly.open(box, using: key, authenticating: label(status, id))
    }

    private func label(_ status: Int, _ id: Data) -> Data {
        Data("response \(status) ".utf8) + id
    }
}

/// The engine's memory of what it has already acted on, so a captured request
/// cannot be played back later.
public struct ReplayGuard {
    /// Just over the app's 4 second timeout, which limits how long something in
    /// the middle can hold a request back.
    static let window: TimeInterval = 5
    private let started: TimeInterval
    private var seen: [Data: TimeInterval] = [:]

    public init(started: TimeInterval = Channel.uptime()) { self.started = started }

    public mutating func admit(id: Data, sent: TimeInterval, now: TimeInterval = Channel.uptime()) -> Bool {
        guard sent >= started, abs(now - sent) <= Self.window, seen[id] == nil else { return false }
        seen = seen.filter { now - $0.value <= Self.window }
        seen[id] = sent
        return true
    }
}
