import Foundation

public protocol ModelClient {
    /// Blocks until the whole turn has arrived. Throws if cancelled.
    func send(_ request: [String: Any], betas: [String],
              onText: @escaping (String) -> Void, onNote: @escaping (String) -> Void) throws -> ModelTurn
}

/// Builds one assistant turn out of a provider's server-sent events.
protocol ResponseAccumulator {
    var onText: (String) -> Void { get set }
    var onNote: (String) -> Void { get set }
    mutating func feed(line: String)
    func turn() throws -> ModelTurn
}

extension StreamAccumulator: ResponseAccumulator {}

/// The JSON of a `data:` line.
func eventPayload(_ line: String) -> [String: Any]? {
    guard line.hasPrefix("data:") else { return nil }
    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
    return (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
}

/// One provider's streaming API over URLSession.
public final class APIClient: NSObject, ModelClient, URLSessionDataDelegate {
    private let provider: Provider
    private let apiKey: String
    private let baseURL: URL?
    private let cancelled: () -> Bool
    /// Keeps the calling thread's run loop alive while it waits.
    private let idle: () -> Void

    private let lock = NSLock()
    private var accumulator: ResponseAccumulator
    private var buffer = Data()
    private var errorBody = Data()
    private var status = 0
    private var done = false
    private var transportError: Error?

    public init(provider: Provider, apiKey: String, baseURL: URL? = nil,
                cancelled: @escaping () -> Bool = { false },
                idle: @escaping () -> Void = { Thread.sleep(forTimeInterval: 0.03) }) {
        self.provider = provider; self.apiKey = apiKey; self.baseURL = baseURL
        self.cancelled = cancelled; self.idle = idle
        accumulator = provider.accumulator()
    }

    public func send(_ request: [String: Any], betas: [String],
                     onText: @escaping (String) -> Void, onNote: @escaping (String) -> Void) throws -> ModelTurn {
        var attempt = 0
        while true {
            do { return try once(request, betas: betas, onText: onText, onNote: onNote) }
            catch let error as Retryable {
                attempt += 1
                if attempt > 2 { throw ModelError(Self.scrub(error.message, key: apiKey)) }
                let until = Date().addingTimeInterval(Double(attempt) * 1.5)
                while Date() < until { if cancelled() { throw CancellationError() }; idle() }
            } catch let error as ModelError {
                // Errors are shown, spoken and saved in the chat.
                throw ModelError(Self.scrub(error.message, key: apiKey))
            }
        }
    }

    static func scrub(_ message: String, key: String) -> String {
        let cleaned = key.isEmpty ? message : message.replacingOccurrences(of: key, with: "…")
        return cleaned.replacingOccurrences(of: #"sk-[A-Za-z0-9_*\-]{6,}"#, with: "sk-…", options: .regularExpression)
    }

    private struct Retryable: Error { var message: String }

    private func once(_ request: [String: Any], betas: [String],
                      onText: @escaping (String) -> Void, onNote: @escaping (String) -> Void) throws -> ModelTurn {
        let http = try provider.urlRequest(request, betas: betas, apiKey: apiKey, baseURL: baseURL)

        lock.lock()
        accumulator = provider.accumulator()
        accumulator.onText = onText
        accumulator.onNote = onNote
        buffer = Data(); errorBody = Data(); status = 0; done = false; transportError = nil
        lock.unlock()

        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: http).resume()
        while true {
            lock.lock(); let finished = done; lock.unlock()
            if finished { break }
            if cancelled() { throw CancellationError() }
            idle()
        }

        lock.lock(); defer { lock.unlock() }
        if status != 0, status != 200 {
            let message = message(status: status, body: errorBody)
            if status == 429 || status >= 500 { throw Retryable(message: message) }
            throw ModelError(message)
        }
        if let transportError { throw ModelError("Network problem: \(transportError.localizedDescription)") }
        return try accumulator.turn()
    }

    private func message(status: Int, body: Data) -> String {
        if status == 401 { return "The API key was rejected. Check it in Settings." }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let detail = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
        return "\(provider.title) API: \(detail)"
    }

    /// Never follow a redirect: the request would take the key with it.
    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); status = (response as? HTTPURLResponse)?.statusCode ?? 0; lock.unlock()
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard status == 200 else { errorBody.append(data); return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            accumulator.feed(line: line.hasSuffix("\r") ? String(line.dropLast()) : line)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); transportError = error; done = true; lock.unlock()
    }
}
