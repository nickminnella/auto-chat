import Foundation
import Testing
@testable import Core

@Suite(.serialized) final class ChannelTests {
    private let secret = "0123456789abcdef-shared-secret"
    private var channel: Channel { Channel(secret: secret) }
    /// Something else listening on the port: it does not have the secret.
    private let stranger = Channel(secret: "a-guess")
    private let body = Data(#"{"apiKey":"sk-ant-very-private","task":"text mum"}"#.utf8)

    @Test func testEngineAndAppUnderstandEachOther() throws {
        let sent = try channel.seal(request: body, path: "/run")
        let got = try #require(channel.open(request: sent.data, path: "/run"))
        #expect(got.body == body)
        #expect(got.id == sent.id)
        let reply = try channel.seal(response: Data("ok".utf8), status: 200, to: got.id)
        #expect(channel.open(response: reply, status: 200, to: sent.id) == Data("ok".utf8))
    }

    @Test func testNeitherSecretNorKeyIsReadableOnTheWire() throws {
        let wire = try channel.seal(request: body, path: "/run").data
        for hidden in [secret, "sk-ant-very-private", "text mum"] {
            #expect(wire.range(of: Data(hidden.utf8)) == nil, "\(hidden)")
        }
        #expect(stranger.open(request: wire, path: "/run") == nil)
    }

    @Test func testStrangerCannotPoseAsTheEngine() throws {
        let sent = try channel.seal(request: body, path: "/status")
        let forged = try stranger.seal(response: Data("{}".utf8), status: 200, to: sent.id)
        #expect(channel.open(response: forged, status: 200, to: sent.id) == nil)
        #expect(channel.open(response: sent.data, status: 200, to: sent.id) == nil, "its own request played back")
        #expect(channel.open(response: Data(#"{"state":"idle"}"#.utf8), status: 200, to: sent.id) == nil)
        #expect(channel.open(response: Data(), status: 200, to: sent.id) == nil)
    }

    @Test func testAnswerCannotBeReusedOrRelabelled() throws {
        let first = try channel.seal(request: Data(), path: "/run")
        let second = try channel.seal(request: Data(), path: "/run")
        let reply = try channel.seal(response: Data("busy".utf8), status: 409, to: first.id)
        #expect(channel.open(response: reply, status: 409, to: second.id) == nil)
        #expect(channel.open(response: reply, status: 200, to: first.id) == nil)
    }

    @Test func testRequestOnlyWorksOnItsOwnPathAndUnchanged() throws {
        var wire = try channel.seal(request: Data(), path: "/stop").data
        #expect(channel.open(request: wire, path: "/quit") == nil)
        wire[wire.count - 1] ^= 1
        #expect(channel.open(request: wire, path: "/stop") == nil)
    }

    // Times are seconds of the phone's uptime, which changing the clock cannot move.
    @Test func testEngineRefusesReplaysAndStaleRequests() {
        var replays = ReplayGuard(started: 1000)
        #expect(replays.admit(id: Data([1]), sent: 1100, now: 1100) == true)
        #expect(replays.admit(id: Data([1]), sent: 1100, now: 1101) == false, "seen")
        #expect(replays.admit(id: Data([2]), sent: 1094, now: 1100) == false, "held back after the app gave up")
        #expect(replays.admit(id: Data([3]), sent: 1106, now: 1100) == false, "from the future")
        var fresh = ReplayGuard(started: 1100)
        #expect(fresh.admit(id: Data([4]), sent: 1099, now: 1100) == false, "sent before this engine started")
        // Forgetting old ids is safe: by then the time check refuses them.
        #expect(replays.admit(id: Data([1]), sent: 1100, now: 1140) == false)
    }

    @Test func testRequestsAreStampedWithUptime() throws {
        let sent = try #require(channel.open(request: channel.seal(request: Data(), path: "/run").data, path: "/run"))
        #expect(abs(sent.sent - Channel.uptime()) <= 1)
    }

    @Test func testAnswerCountsOnlyForTheQuestionItWasGivenTo() {
        var approval = Approval()
        approval.ask("Open the page?")
        let first = approval.id
        approval.clear()
        approval.ask("Send the message?")
        approval.reply(true, to: first) // a held-back "Allow" for the first one
        #expect(approval.answer == nil)
        approval.reply(false, to: approval.id)
        approval.reply(true, to: approval.id)
        #expect(approval.answer == false, "the first answer stands")
    }
}
