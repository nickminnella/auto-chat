import Foundation
import Testing
@testable import Core

@Suite(.serialized) final class AccountTests {
    private let url = URL(string: "https://accounts.example.invalid/in?key=k")!

    private func transport(_ status: Int, _ body: String, sent: Sent? = nil) -> Account.Transport {
        { request in
            sent?.request = request
            return (Data(body.utf8), status)
        }
    }

    private final class Sent: @unchecked Sendable { var request: URLRequest? }

    private func problem(_ status: Int, _ body: String) async -> Account.Problem? {
        do {
            _ = try await Account.enter(username: "sam", password: "long enough", creating: false,
                                        at: url, transport: transport(status, body))
            return nil
        } catch { return error as? Account.Problem }
    }

    @Test func testUsernamesAreLowercasedAndTrimmed() {
        #expect(Account.username("  Sam.M_1 ") == "sam.m_1")
    }

    @Test func testUsernamesThatCannotBeAnAddressAreRefused() {
        for bad in ["", "ab", ".sam", "sam.", "sa..am", "sa am", "sam@x.com", "ñam", String(repeating: "a", count: 31)] {
            #expect(Account.username(bad) == nil, "\(bad)")
        }
    }

    @Test func testSendsOnlyTheNameAndPassword() async throws {
        let sent = Sent()
        let name = try await Account.enter(username: "Sam", password: "long enough", creating: false,
                                           at: url, transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
        #expect(name == "sam")
        #expect(sent.request?.url == url)
        #expect(sent.request?.httpMethod == "POST")
        let body = try #require(sent.request?.httpBody)
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(fields.keys.sorted() == ["email", "password", "returnSecureToken"])
        #expect((fields["email"] as? String) == "sam@users.example.com")
    }

    @Test func testAnAnswerWithoutATokenSignsNobodyIn() async {
        // A captive portal answers 200 to anything.
        let found = await problem(200, "<html>Welcome to the hotel</html>")
        #expect(found == .unreachable)
    }

    @Test func testServiceErrorsBecomeProblemsAPersonCanActOn() async {
        let cases: [(String, Account.Problem)] = [
            ("INVALID_LOGIN_CREDENTIALS", .wrong), ("EMAIL_NOT_FOUND", .wrong), ("INVALID_PASSWORD", .wrong),
            ("EMAIL_EXISTS", .taken), ("USER_DISABLED", .disabled),
            ("TOO_MANY_ATTEMPTS_TRY_LATER : Try again later.", .slowDown),
            ("WEAK_PASSWORD : Password should be at least 6 characters", .shortPassword),
            ("ADMIN_ONLY_OPERATION", .closed), ("OPERATION_NOT_ALLOWED", .notSetUp),
            ("API key not valid. Please pass a valid API key.", .notSetUp),
            ("SOMETHING_NEW", .refused("SOMETHING_NEW")),
        ]
        for (message, expected) in cases {
            let found = await problem(400, #"{"error":{"code":400,"message":"\#(message)"}}"#)
            #expect(found == expected, "\(message)")
        }
    }

    @Test func testNoNetworkIsUnreachable() async {
        do {
            _ = try await Account.enter(username: "sam", password: "long enough", creating: false,
                                        at: url, transport: { _ in throw URLError(.notConnectedToInternet) })
            Issue.record("signed in with no network")
        } catch { #expect((error as? Account.Problem) == .unreachable) }
    }

    @Test func testBadInputIsNeverSent() async {
        for (name, password, creating, expected) in [
            ("n", "long enough", false, Account.Problem.username),
            ("sam", "", false, .wrong),
            ("sam", "short12", true, .shortPassword),
        ] {
            let sent = Sent()
            do {
                _ = try await Account.enter(username: name, password: password, creating: creating,
                                            at: url, transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
                Issue.record("\(name) \(password) was accepted")
            } catch { #expect((error as? Account.Problem) == expected) }
            #expect(sent.request == nil)
        }
    }

    @Test func testSigningInDoesNotHoldAnOldPasswordToTodaysLength() async throws {
        _ = try await Account.enter(username: "sam", password: "short12", creating: false,
                                    at: url, transport: transport(200, #"{"idToken":"t"}"#))
    }

    @Test func testThePasswordIsNeverSentInTheClear() async {
        let sent = Sent()
        do {
            _ = try await Account.enter(username: "sam", password: "long enough", creating: false,
                                        at: URL(string: "http://accounts.example.invalid/in")!,
                                        transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
            Issue.record("sent over plain http")
        } catch { #expect((error as? Account.Problem) == .notSetUp) }
        #expect(sent.request == nil)
    }

    @Test func testRevealsAHiddenAddress() {
        let mask: [UInt8] = [7, 200, 31]
        let hidden = Array("https://a.example.invalid/x".utf8).enumerated().map { $0.element ^ mask[$0.offset % mask.count] }
        #expect(Account.reveal(hidden, mask)?.absoluteString == "https://a.example.invalid/x")
        #expect(Account.reveal([], []) == nil)
        #expect(Account.reveal(hidden, []) == nil)
    }
}
