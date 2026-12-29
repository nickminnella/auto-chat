import Foundation

/// OpenAI's Responses API, which its current models need for tool calls.
enum OpenAIWire {
    static func body(_ agent: [String: Any]) -> [String: Any] {
        var input: [[String: Any]] = []
        for message in agent["messages"] as? [[String: Any]] ?? [] {
            if let text = message["content"] as? String {
                input.append(["role": "user", "content": [["type": "input_text", "text": text]]])
                continue
            }
            for block in message["content"] as? [[String: Any]] ?? [] {
                if block["type"] as? String == "tool_result" {
                    input.append(["type": "function_call_output", "call_id": block["tool_use_id"] ?? "",
                                  "output": output(block["content"])])
                } else if let raw = block["raw"] {
                    // What the model produced, reasoning included, goes back unchanged.
                    input.append(raw as? [String: Any] ?? [:])
                }
            }
        }
        let tools = (agent["tools"] as? [[String: Any]] ?? []).map { tool -> [String: Any] in
            ["type": "function", "name": tool["name"] ?? "", "description": tool["description"] ?? "",
             "parameters": tool["input_schema"] ?? [:], "strict": false]
        }
        let effort = (agent["output_config"] as? [String: Any])?["effort"] as? String ?? "low"
        return ["model": agent["model"] ?? "", "instructions": agent["system"] ?? "", "input": input,
                "tools": tools, "parallel_tool_calls": false, "reasoning": ["effort": effort],
                // Screen contents are not to be kept on OpenAI's side for later retrieval.
                "store": false, "stream": true, "max_output_tokens": 16000]
    }

    private static func output(_ content: Any?) -> Any {
        guard let parts = content as? [[String: Any]] else { return content as? String ?? "" }
        return parts.compactMap { part -> [String: Any]? in
            if let text = part["text"] as? String { return ["type": "input_text", "text": text] }
            guard let source = part["source"] as? [String: Any], let data = source["data"] as? String else { return nil }
            return ["type": "input_image", "image_url": "data:\(source["media_type"] ?? "image/jpeg");base64,\(data)"]
        }
    }
}

struct OpenAIAccumulator: ResponseAccumulator {
    var onText: (String) -> Void = { _ in }
    var onNote: (String) -> Void = { _ in }
    private var items: [[String: Any]] = []
    private var finished = false
    private var cutOff: String?
    private var error: ModelError?

    mutating func feed(line: String) {
        guard let event = eventPayload(line), let type = event["type"] as? String else { return }
        let response = event["response"] as? [String: Any]
        switch type {
        case "response.output_text.delta":
            onText(event["delta"] as? String ?? "")
        case "response.output_item.done":
            if let item = event["item"] as? [String: Any] { items.append(item) }
        case "response.completed":
            finished = true
        case "response.incomplete":
            finished = true
            let reason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String
            cutOff = reason == "content_filter" ? "refusal" : "max_tokens"
        case "response.failed", "error":
            let detail = (response?["error"] ?? event["error"]) as? [String: Any]
            error = ModelError((detail?["message"] ?? event["message"]) as? String ?? "The API reported an error.")
        default: break
        }
    }

    func turn() throws -> ModelTurn {
        if let error { throw error }
        guard finished else { throw ModelError("The connection closed before the reply finished.") }
        var refused = false, called = false
        let content = try items.map { item -> [String: Any] in
            switch item["type"] as? String {
            case "message":
                let parts = item["content"] as? [[String: Any]] ?? []
                if parts.contains(where: { $0["type"] as? String == "refusal" }) { refused = true }
                let text = parts.compactMap { $0["type"] as? String == "output_text" ? $0["text"] as? String : nil }
                return ["type": "text", "text": text.joined(), "raw": item]
            case "function_call":
                let json = item["arguments"] as? String ?? ""
                guard let input = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                    if cutOff != nil { return ["type": "other"] }
                    throw ModelError("The model sent a tool call that was cut off.")
                }
                called = true
                return ["type": "tool_use", "id": item["call_id"] ?? "", "name": item["name"] ?? "",
                        "input": input, "raw": item]
            default:
                return ["type": "other", "raw": item]
            }
        }
        return ModelTurn(content: content, stopReason: cutOff ?? (refused ? "refusal" : called ? "tool_use" : "end_turn"))
    }
}
