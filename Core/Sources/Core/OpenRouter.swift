import Foundation

/// OpenRouter's Chat Completions API.
enum OpenRouterWire {
    static func body(_ agent: [String: Any]) -> [String: Any] {
        var messages: [[String: Any]] = [["role": "system", "content": agent["system"] ?? ""]]
        for message in agent["messages"] as? [[String: Any]] ?? [] {
            let role = message["role"] as? String ?? "user"
            if let text = message["content"] as? String {
                messages.append(["role": role, "content": text])
                continue
            }
            let blocks = message["content"] as? [[String: Any]] ?? []
            if role == "assistant" { messages.append(assistant(blocks)) } else { messages += results(blocks) }
        }
        let tools = (agent["tools"] as? [[String: Any]] ?? []).map { tool -> [String: Any] in
            ["type": "function", "function": ["name": tool["name"] ?? "", "description": tool["description"] ?? "",
                                              "parameters": tool["input_schema"] ?? [:]]]
        }
        let effort = (agent["output_config"] as? [String: Any])?["effort"] as? String ?? "low"
        return ["model": agent["model"] ?? "", "messages": messages, "tools": tools, "parallel_tool_calls": false,
                "reasoning": ["effort": effort], "stream": true, "max_tokens": 16000,
                // Screen contents do not go to hosts that collect them for training.
                "provider": ["data_collection": "deny"]]
    }

    private static func assistant(_ blocks: [[String: Any]]) -> [String: Any] {
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        var message: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text as Any]
        let calls = blocks.filter { $0["type"] as? String == "tool_use" }.map { use -> [String: Any] in
            let input = (try? JSONSerialization.data(withJSONObject: use["input"] ?? [:], options: .sortedKeys)) ?? Data("{}".utf8)
            return ["id": use["id"] ?? "", "type": "function",
                    "function": ["name": use["name"] ?? "", "arguments": String(decoding: input, as: UTF8.self)]]
        }
        if !calls.isEmpty { message["tool_calls"] = calls }
        let details = blocks.flatMap { $0["details"] as? [[String: Any]] ?? [] }
        if !details.isEmpty { message["reasoning_details"] = details }
        return message
    }

    /// A tool message carries text only, so pictures follow in a message of their own.
    private static func results(_ blocks: [[String: Any]]) -> [[String: Any]] {
        var messages: [[String: Any]] = [], pictures: [[String: Any]] = []
        for block in blocks where block["type"] as? String == "tool_result" {
            let parts = block["content"] as? [[String: Any]] ?? []
            let text = block["content"] as? String ?? parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            messages.append(["role": "tool", "tool_call_id": block["tool_use_id"] ?? "", "content": text])
            for case let source? in parts.map({ $0["source"] as? [String: Any] }) {
                let url = "data:\(source["media_type"] ?? "image/jpeg");base64,\(source["data"] ?? "")"
                pictures.append(["type": "image_url", "image_url": ["url": url]])
            }
        }
        if !pictures.isEmpty {
            messages.append(["role": "user", "content": [["type": "text", "text": "The screen now:"]] + pictures])
        }
        return messages
    }
}

struct OpenRouterAccumulator: ResponseAccumulator {
    var onText: (String) -> Void = { _ in }
    var onNote: (String) -> Void = { _ in }
    private var text = ""
    private var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    private var details: [[String: Any]] = []
    private var finish: String?
    private var refused = false
    private var error: ModelError?

    mutating func feed(line: String) {
        guard let event = eventPayload(line) else { return }
        if let detail = event["error"] as? [String: Any] {
            error = ModelError(detail["message"] as? String ?? "The API reported an error.")
        }
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return }
        let delta = choice["delta"] as? [String: Any] ?? [:]
        if let piece = delta["content"] as? String, !piece.isEmpty { text += piece; onText(piece) }
        if let refusal = delta["refusal"] as? String, !refusal.isEmpty { refused = true }
        for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let index = call["index"] as? Int ?? 0
            let function = call["function"] as? [String: Any]
            var soFar = calls[index] ?? ("", "", "")
            if let id = call["id"] as? String, !id.isEmpty { soFar.id = id }
            if let name = function?["name"] as? String, !name.isEmpty { soFar.name = name }
            soFar.arguments += function?["arguments"] as? String ?? ""
            calls[index] = soFar
        }
        for piece in delta["reasoning_details"] as? [[String: Any]] ?? [] { add(piece) }
        if let reason = choice["finish_reason"] as? String { finish = reason }
    }

    /// Reasoning arrives in pieces and has to be sent back whole. Pieces belong
    /// together only if they follow each other and nothing marks them as separate;
    /// encrypted blocks are always whole, and a signature ends one.
    private mutating func add(_ piece: [String: Any]) {
        guard let at = details.indices.last, piece["type"] as? String != "reasoning.encrypted",
              details[at]["type"] as? String == piece["type"] as? String,
              details[at]["index"] as? Int == piece["index"] as? Int,
              piece["id"] as? String == nil || details[at]["id"] as? String == piece["id"] as? String,
              details[at]["signature"] as? String == nil
        else { details.append(piece); return }
        for (key, value) in piece where !(value is NSNull) {
            if ["text", "summary"].contains(key), let more = value as? String {
                details[at][key] = (details[at][key] as? String ?? "") + more
            } else {
                details[at][key] = value
            }
        }
    }

    func turn() throws -> ModelTurn {
        if let error { throw error }
        guard let finish else { throw ModelError("The connection closed before the reply finished.") }
        if finish == "error" { throw ModelError("The API reported an error.") }
        let cutOff = finish == "length" ? "max_tokens" : finish == "content_filter" || refused ? "refusal" : nil
        var content: [[String: Any]] = details.isEmpty ? [] : [["type": "reasoning_details", "details": details]]
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        var called = false
        for index in calls.keys.sorted() {
            guard let call = calls[index] else { continue }
            let json = call.arguments.isEmpty ? "{}" : call.arguments
            guard let input = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                if cutOff != nil { continue }
                throw ModelError("The model sent a tool call that was cut off.")
            }
            called = true
            content.append(["type": "tool_use", "id": call.id.isEmpty ? "call_\(index)" : call.id,
                            "name": call.name, "input": input])
        }
        return ModelTurn(content: content, stopReason: cutOff ?? (called ? "tool_use" : "end_turn"))
    }
}
