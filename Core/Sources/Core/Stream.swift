import Foundation

public struct ModelTurn {
    /// Content blocks exactly as received, so they can be sent back unchanged.
    public var content: [[String: Any]]
    public var stopReason: String
    public init(content: [[String: Any]], stopReason: String) { self.content = content; self.stopReason = stopReason }

    public var text: String {
        content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct ModelError: LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Builds one assistant turn out of the Messages API's server-sent events.
public struct StreamAccumulator {
    private var blocks: [Int: [String: Any]] = [:]
    private var partialJSON: [Int: String] = [:]
    private var open: Set<Int> = []
    public private(set) var stopReason: String?
    public private(set) var error: ModelError?
    public private(set) var finished = false

    /// Called with each new piece of reply text.
    public var onText: (String) -> Void = { _ in }
    /// Called with a finished progress note (a thinking block that has visible text).
    public var onNote: (String) -> Void = { _ in }

    public init() {}

    public mutating func feed(line: String) {
        guard line.hasPrefix("data:") else { return }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let type = event["type"] as? String else { return }
        let index = event["index"] as? Int ?? 0
        switch type {
        case "content_block_start":
            blocks[index] = event["content_block"] as? [String: Any] ?? [:]
            open.insert(index)
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], var block = blocks[index] else { return }
            switch delta["type"] as? String {
            case "text_delta":
                let piece = delta["text"] as? String ?? ""
                block["text"] = (block["text"] as? String ?? "") + piece
                onText(piece)
            case "thinking_delta":
                block["thinking"] = (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
            case "signature_delta":
                block["signature"] = delta["signature"] as? String ?? ""
            case "input_json_delta":
                partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
            default: break
            }
            blocks[index] = block
        case "content_block_stop":
            open.remove(index)
            if blocks[index]?["type"] as? String == "tool_use" {
                let json = partialJSON[index] ?? ""
                let parsed = json.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                guard let parsed else { error = ModelError("The model sent a tool call that was cut off."); return }
                blocks[index]?["input"] = parsed
            }
            if blocks[index]?["type"] as? String == "thinking",
               let note = blocks[index]?["thinking"] as? String, !note.isEmpty {
                onNote(note.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case "message_delta":
            if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = reason }
        case "message_stop":
            finished = true
        case "error":
            let detail = event["error"] as? [String: Any]
            error = ModelError(detail?["message"] as? String ?? "The API reported an error.")
        default: break
        }
    }

    public func turn() throws -> ModelTurn {
        if let error { throw error }
        guard finished, let stopReason else { throw ModelError("The connection closed before the reply finished.") }
        let content = blocks.keys.sorted().filter { !open.contains($0) }.compactMap { blocks[$0] }
        return ModelTurn(content: content, stopReason: stopReason)
    }
}
