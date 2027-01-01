import Foundation
import Testing
@testable import Core

@Suite(.serialized) final class LinkTests {
    private let secret = "0123456789abcdef-shared-secret"

    /// An engine reached without a network, on a clock `skew` seconds from ours, as another machine's is.
    private final class Engine: @unchecked Sendable { // one call at a time in these tests
        private var gate: Gate
        var skew: TimeInterval
        private(set) var asked: [String] = []
        var down = false

        init(secret: String, skew: TimeInterval) {
            self.skew = skew
            gate = Gate(secret: secret, started: Channel.uptime() + skew - 60)
        }

        /// A new engine on a clock that started over.
        func restart(secret: String, skew: TimeInterval) {
            self.skew = skew
            gate = Gate(secret: secret, started: Channel.uptime() + skew - 60)
        }

        func link(secret: String, remote: Bool = true) -> EngineLink {
            EngineLink(url: Wire.local, secret: secret, remote: remote) { [self] request in
                if down { throw URLError(.cannotConnectToHost) }
                let http = HTTPRequest(method: "POST", path: request.url!.path, headers: [:], body: request.httpBody!)
                let out = gate.answer(http, now: Channel.uptime() + skew) { path, body in
                    asked.append(path)
                    return (path == "/run" ? 409 : 200, body)
                }
                let end = out.range(of: Data("\r\n\r\n".utf8))!
                let status = Int(String(decoding: out.prefix(12).suffix(3), as: UTF8.self))!
                return (Data(out[end.upperBound...]), status)
            }
        }
    }

    @Test func testAnotherMachinesClockIsAskedForFirst() async {
        for skew in [-90_000.0, 90_000] {
            let engine = Engine(secret: secret, skew: skew)
            let link = engine.link(secret: secret)
            let status = await link.call("/status", Data("a".utf8))
            #expect(status == .answered(status: 200, body: Data("a".utf8)))
            let run = await link.call("/run", Data("b".utf8))
            #expect(run == .answered(status: 409, body: Data("b".utf8)), "the engine's own status comes through")
            #expect(engine.asked == ["/status", "/run"], "the time is not handed to the router")
        }
    }

    @Test func testWithoutAskingAnotherMachineRefuses() async {
        let engine = Engine(secret: secret, skew: 90_000)
        let reply = await engine.link(secret: secret, remote: false).call("/status")
        #expect(reply == .refused)
        #expect(engine.asked == [])
    }

    @Test func testARestartedMacIsFoundAgain() async {
        let engine = Engine(secret: secret, skew: 500)
        let link = engine.link(secret: secret)
        _ = await link.call("/status")
        engine.restart(secret: secret, skew: 40)
        let stale = await link.call("/status")
        #expect(stale == .refused)
        let again = await link.call("/status")
        #expect(again == .answered(status: 200, body: Data()))
    }

    @Test func testWrongCodeAndNoEngineAreToldApart() async {
        let engine = Engine(secret: secret, skew: 0)
        let stranger = await engine.link(secret: "a-guess").call("/run")
        #expect(stranger == .refused)
        #expect(engine.asked == [])
        engine.down = true
        let nobody = await engine.link(secret: secret).call("/status")
        #expect(nobody == .unreachable)
    }

    @Test func testTheTimeIsOnlyToldToSomeoneWithTheSecret() throws {
        var gate = Gate(secret: secret)
        let guess = try Channel(secret: "a-guess").seal(request: Data(), path: Wire.timePath)
        let http = HTTPRequest(method: "POST", path: Wire.timePath, headers: [:], body: guess.data)
        let out = gate.answer(http) { _, _ in (200, Data()) }
        #expect(String(decoding: out, as: UTF8.self).hasPrefix("HTTP/1.1 403"))
    }

    @Test func testAddressesAsPeopleTypeThem() {
        let expected = [
            "192.0.2.10": "https://192.0.2.10:8765",
            " my-mac/ ": "https://my-mac:8765",
            "192.0.2.10:9000": "https://192.0.2.10:9000",
            "2001:db8::1": "https://[2001:db8::1]:8765",
            // Never in the clear, and never port 443 unless asked: that may be something else's.
            "http://192.0.2.10": "https://192.0.2.10:8765",
            "https://192.0.2.10": "https://192.0.2.10:8765",
        ]
        for (typed, url) in expected { #expect(EngineAddress.url(typed)?.absoluteString == url, "\(typed)") }
        for bad in ["", "   ", "ftp://my-mac", "my mac", "http://", "my-mac/path"] {
            #expect(EngineAddress.url(bad) == nil, "\(bad)")
        }
    }
}
