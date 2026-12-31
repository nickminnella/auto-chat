import Foundation

/// Username and password sign-in. The service only knows e-mail addresses, so a
/// username is sent as one at a domain that receives no mail. Where the service
/// is does not belong here: the app keeps that in a file of its own, out of git.
public enum Account {
    /// The bytes and HTTP status that came back.
    public typealias Transport = EngineLink.Transport

    public enum Problem: Error, Equatable {
        case username, shortPassword, wrong, taken, closed, disabled, slowDown, unreachable, notSetUp
        case refused(String)

        public var message: String {
            switch self {
            case .username: "Usernames are 3 to 30 letters or digits. Dots, dashes and underscores can go in between."
            case .shortPassword: "Choose a password of at least \(Account.shortest) characters."
            case .wrong: "That username and password don't match."
            case .taken: "That username is taken."
            case .closed: "New accounts are turned off."
            case .disabled: "This account has been turned off."
            case .slowDown: "Too many tries. Wait a few minutes."
            case .unreachable: "Couldn't reach the sign-in service. Check your connection."
            case .notSetUp: "Sign-in isn't set up properly for this build."
            case let .refused(why): "Sign-in was refused: \(why)"
            }
        }
    }

    /// For new accounts. One already made is let in with whatever it has.
    static let shortest = 8

    /// The name as it is stored, or nil if it can't be one.
    public static func username(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pattern = "^[a-z0-9]([._-]?[a-z0-9])*$"
        guard (3...30).contains(name.count), name.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return name
    }

    /// An address stored XORed with a mask, so that it can't be read off the source or the app's strings.
    /// That hides it from a glance and no more: whoever has the app can work it out.
    public static func reveal(_ hidden: [UInt8], _ mask: [UInt8]) -> URL? {
        guard !hidden.isEmpty, !mask.isEmpty else { return nil }
        let plain = hidden.enumerated().map { $0.element ^ mask[$0.offset % mask.count] }
        return URL(string: String(decoding: plain, as: UTF8.self))
    }

    /// Signs in, or with `creating` makes the account first. Returns the username.
    public static func enter(username typed: String, password: String, creating: Bool, at url: URL,
                             transport: Transport? = nil) async throws -> String {
        guard let name = username(typed) else { throw Problem.username }
        if creating, password.count < shortest { throw Problem.shortPassword }
        guard !password.isEmpty else { throw Problem.wrong }
        // The password goes in this request: under TLS, or no further than this device.
        guard url.scheme == "https" || ["127.0.0.1", "localhost"].contains(url.host ?? "") else { throw Problem.notSetUp }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "email": name + "@users.example.com", "password": password, "returnSecureToken": true,
        ] as [String: Any])

        let data: Data, status: Int
        do {
            (data, status) = try await (transport ?? send)(request)
        } catch {
            throw Problem.unreachable
        }
        let answer = try? JSONDecoder().decode(Answer.self, from: data)
        // A token is what proves it was the service that said yes.
        if status == 200, answer?.idToken?.isEmpty == false { return name }
        guard let message = answer?.error?.message else { throw Problem.unreachable }
        throw problem(message)
    }

    private struct Answer: Decodable {
        struct Failure: Decodable { var message: String }
        var idToken: String?
        var error: Failure?
    }

    private static func problem(_ message: String) -> Problem {
        if message.hasPrefix("API key not valid") { return .notSetUp }
        // Some codes are followed by " : " and an explanation.
        switch message.prefix(while: { $0 != " " }) {
        case "INVALID_LOGIN_CREDENTIALS", "EMAIL_NOT_FOUND", "INVALID_PASSWORD": return .wrong
        case "EMAIL_EXISTS": return .taken
        case "ADMIN_ONLY_OPERATION": return .closed
        case "USER_DISABLED": return .disabled
        case "TOO_MANY_ATTEMPTS_TRY_LATER": return .slowDown
        case "WEAK_PASSWORD": return .shortPassword
        case "OPERATION_NOT_ALLOWED", "PASSWORD_LOGIN_DISABLED", "CONFIGURATION_NOT_FOUND": return .notSetUp
        default: return .refused(message)
        }
    }

    private static let send: Transport = { request in
        // Ephemeral: nothing about the sign-in is cached on disk.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
