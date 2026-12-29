import XCTest
@testable import Core

final class ChannelTests: XCTestCase {
    private let secret = "0123456789abcdef-shared-secret"
    private var channel: Channel { Channel(secret: secret) }
    /// Something else listening on the port: it does not have the secret.
    private let stranger = Channel(secret: "a-guess")
    private let body = Data(#"{"apiKey":"sk-ant-very-private","task":"text mum"}"#.utf8)

    func testEngineAndAppUnderstandEachOther() throws {
        let sent = try channel.seal(request: body, path: "/run")
        let got = try XCTUnwrap(channel.open(request: sent.data, path: "/run"))
        XCTAssertEqual(got.body, body)
        XCTAssertEqual(got.id, sent.id)
        let reply = try channel.seal(response: Data("ok".utf8), status: 200, to: got.id)
        XCTAssertEqual(channel.open(response: reply, status: 200, to: sent.id), Data("ok".utf8))
    }

    func testNeitherSecretNorKeyIsReadableOnTheWire() throws {
        let wire = try channel.seal(request: body, path: "/run").data
        for hidden in [secret, "sk-ant-very-private", "text mum"] {
            XCTAssertNil(wire.range(of: Data(hidden.utf8)), hidden)
        }
        XCTAssertNil(stranger.open(request: wire, path: "/run"))
    }

    func testStrangerCannotPoseAsTheEngine() throws {
        let sent = try channel.seal(request: body, path: "/status")
        let forged = try stranger.seal(response: Data("{}".utf8), status: 200, to: sent.id)
        XCTAssertNil(channel.open(response: forged, status: 200, to: sent.id))
        XCTAssertNil(channel.open(response: sent.data, status: 200, to: sent.id), "its own request played back")
        XCTAssertNil(channel.open(response: Data(#"{"state":"idle"}"#.utf8), status: 200, to: sent.id))
        XCTAssertNil(channel.open(response: Data(), status: 200, to: sent.id))
    }

    func testAnswerCannotBeReusedOrRelabelled() throws {
        let first = try channel.seal(request: Data(), path: "/run")
        let second = try channel.seal(request: Data(), path: "/run")
        let reply = try channel.seal(response: Data("busy".utf8), status: 409, to: first.id)
        XCTAssertNil(channel.open(response: reply, status: 409, to: second.id))
        XCTAssertNil(channel.open(response: reply, status: 200, to: first.id))
    }

    func testRequestOnlyWorksOnItsOwnPathAndUnchanged() throws {
        var wire = try channel.seal(request: Data(), path: "/stop").data
        XCTAssertNil(channel.open(request: wire, path: "/quit"))
        wire[wire.count - 1] ^= 1
        XCTAssertNil(channel.open(request: wire, path: "/stop"))
    }

    // Times are seconds of the phone's uptime, which changing the clock cannot move.
    func testEngineRefusesReplaysAndStaleRequests() {
        var replays = ReplayGuard(started: 1000)
        XCTAssertTrue(replays.admit(id: Data([1]), sent: 1100, now: 1100))
        XCTAssertFalse(replays.admit(id: Data([1]), sent: 1100, now: 1101), "seen")
        XCTAssertFalse(replays.admit(id: Data([2]), sent: 1094, now: 1100), "held back after the app gave up")
        XCTAssertFalse(replays.admit(id: Data([3]), sent: 1106, now: 1100), "from the future")
        var fresh = ReplayGuard(started: 1100)
        XCTAssertFalse(fresh.admit(id: Data([4]), sent: 1099, now: 1100), "sent before this engine started")
        // Forgetting old ids is safe: by then the time check refuses them.
        XCTAssertFalse(replays.admit(id: Data([1]), sent: 1100, now: 1140))
    }

    func testRequestsAreStampedWithUptime() throws {
        let sent = try XCTUnwrap(channel.open(request: channel.seal(request: Data(), path: "/run").data, path: "/run"))
        XCTAssertEqual(sent.sent, Channel.uptime(), accuracy: 1)
    }

    func testAnswerCountsOnlyForTheQuestionItWasGivenTo() {
        var approval = Approval()
        approval.ask("Open the page?")
        let first = approval.id
        approval.clear()
        approval.ask("Send the message?")
        approval.reply(true, to: first) // a held-back "Allow" for the first one
        XCTAssertNil(approval.answer)
        approval.reply(false, to: approval.id)
        approval.reply(true, to: approval.id)
        XCTAssertEqual(approval.answer, false, "the first answer stands")
    }
}
