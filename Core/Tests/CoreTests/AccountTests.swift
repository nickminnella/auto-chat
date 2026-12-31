import XCTest
@testable import Core

final class AccountTests: XCTestCase {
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

    func testUsernamesAreLowercasedAndTrimmed() {
        XCTAssertEqual(Account.username("  Sam.M_1 "), "sam.m_1")
    }

    func testUsernamesThatCannotBeAnAddressAreRefused() {
        for bad in ["", "ab", ".sam", "sam.", "sa..am", "sa am", "sam@x.com", "ñam", String(repeating: "a", count: 31)] {
            XCTAssertNil(Account.username(bad), bad)
        }
    }

    func testSendsOnlyTheNameAndPassword() async throws {
        let sent = Sent()
        let name = try await Account.enter(username: "Sam", password: "long enough", creating: false,
                                           at: url, transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
        XCTAssertEqual(name, "sam")
        XCTAssertEqual(sent.request?.url, url)
        XCTAssertEqual(sent.request?.httpMethod, "POST")
        let body = try XCTUnwrap(sent.request?.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(fields.keys.sorted(), ["email", "password", "returnSecureToken"])
        XCTAssertEqual(fields["email"] as? String, "sam@users.example.com")
    }

    func testAnAnswerWithoutATokenSignsNobodyIn() async {
        // A captive portal answers 200 to anything.
        let found = await problem(200, "<html>Welcome to the hotel</html>")
        XCTAssertEqual(found, .unreachable)
    }

    func testServiceErrorsBecomeProblemsAPersonCanActOn() async {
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
            XCTAssertEqual(found, expected, message)
        }
    }

    func testNoNetworkIsUnreachable() async {
        do {
            _ = try await Account.enter(username: "sam", password: "long enough", creating: false,
                                        at: url, transport: { _ in throw URLError(.notConnectedToInternet) })
            XCTFail("signed in with no network")
        } catch { XCTAssertEqual(error as? Account.Problem, .unreachable) }
    }

    func testBadInputIsNeverSent() async {
        for (name, password, creating, expected) in [
            ("n", "long enough", false, Account.Problem.username),
            ("sam", "", false, .wrong),
            ("sam", "short12", true, .shortPassword),
        ] {
            let sent = Sent()
            do {
                _ = try await Account.enter(username: name, password: password, creating: creating,
                                            at: url, transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
                XCTFail("\(name) \(password) was accepted")
            } catch { XCTAssertEqual(error as? Account.Problem, expected) }
            XCTAssertNil(sent.request)
        }
    }

    func testSigningInDoesNotHoldAnOldPasswordToTodaysLength() async throws {
        _ = try await Account.enter(username: "sam", password: "short12", creating: false,
                                    at: url, transport: transport(200, #"{"idToken":"t"}"#))
    }

    func testThePasswordIsNeverSentInTheClear() async {
        let sent = Sent()
        do {
            _ = try await Account.enter(username: "sam", password: "long enough", creating: false,
                                        at: URL(string: "http://accounts.example.invalid/in")!,
                                        transport: transport(200, #"{"idToken":"t"}"#, sent: sent))
            XCTFail("sent over plain http")
        } catch { XCTAssertEqual(error as? Account.Problem, .notSetUp) }
        XCTAssertNil(sent.request)
    }

    func testRevealsAHiddenAddress() {
        let mask: [UInt8] = [7, 200, 31]
        let hidden = Array("https://a.example.invalid/x".utf8).enumerated().map { $0.element ^ mask[$0.offset % mask.count] }
        XCTAssertEqual(Account.reveal(hidden, mask)?.absoluteString, "https://a.example.invalid/x")
        XCTAssertNil(Account.reveal([], []))
        XCTAssertNil(Account.reveal(hidden, []))
    }
}
