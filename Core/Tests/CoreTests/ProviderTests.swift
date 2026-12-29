import XCTest
@testable import Core

private let png = "aGk="
/// What the agent hands to a client: a task, one tool call and its result with a picture.
private func conversation(_ assistant: [[String: Any]]) -> [[String: Any]] {
    [["role": "user", "content": "open maps"],
     ["role": "assistant", "content": assistant],
     ["role": "user", "content": [["type": "tool_result", "tool_use_id": "c1", "content": [
        ["type": "text", "text": "Opened."],
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": png]]]]]]]
}
private func agentBody(_ provider: Provider, _ messages: [[String: Any]]) -> [String: Any] {
    Agent.body(RunRequest(task: "t", provider: provider, apiKey: "k", model: provider.defaultModel), messages: messages)
}
private func sse(_ events: [[String: Any]]) -> [String] {
    events.map { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
}
private func read(_ provider: Provider, _ lines: [String]) throws -> ModelTurn {
    var accumulator = provider.accumulator()
    lines.forEach { accumulator.feed(line: $0) }
    return try accumulator.turn()
}

final class ProviderTests: XCTestCase {
    func testEachKeyGoesOnlyToItsOwnCompany() throws {
        let expected: [Provider: (String, String, String)] = [
            .anthropic: ("https://api.anthropic.com/v1/messages", "x-api-key", "secret-key"),
            .openai: ("https://api.openai.com/v1/responses", "Authorization", "Bearer secret-key"),
            .openrouter: ("https://openrouter.ai/api/v1/chat/completions", "Authorization", "Bearer secret-key"),
        ]
        for provider in Provider.allCases {
            let request = try provider.urlRequest(agentBody(provider, []), betas: [], apiKey: "secret-key", baseURL: nil)
            let (url, header, value) = try XCTUnwrap(expected[provider])
            XCTAssertEqual(request.url?.absoluteString, url)
            XCTAssertEqual(request.value(forHTTPHeaderField: header), value)
            XCTAssertEqual(request.allHTTPHeaderFields?.values.filter { $0.contains("secret-key") }.count, 1)
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("secret-key"))
        }
        XCTAssertEqual(Set(Provider.allCases.map(\.keyAccount)).count, 3)
        XCTAssertEqual(Provider.anthropic.keyAccount, "anthropic-api-key", "keys already saved must still be found")
    }

    func testRedirectsAreRefusedSoTheKeyCannotFollow() {
        let client = APIClient(provider: .openai, apiKey: "k")
        let url = URL(string: "https://elsewhere.example")!
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil)!
        var followed: URLRequest? = URLRequest(url: url)
        client.urlSession(.shared, task: URLSession.shared.dataTask(with: url), willPerformHTTPRedirection: response,
                          newRequest: URLRequest(url: url)) { followed = $0 }
        XCTAssertNil(followed)
    }

    func testKeyNeverShowsInAnErrorMessage() {
        let scrubbed = APIClient.scrub("Bad key sk-or-v1-abc123def456 (abc) secretvalue", key: "secretvalue")
        XCTAssertFalse(scrubbed.contains("secretvalue"))
        XCTAssertFalse(scrubbed.contains("abc123def456"))
    }

    func testOpenAIRequestStoresNothingAndReturnsThePicture() throws {
        let call: [String: Any] = ["type": "function_call", "call_id": "c1", "name": "open_app", "arguments": "{}"]
        let messages = conversation([["type": "tool_use", "id": "c1", "name": "open_app", "input": [:], "raw": call]])
        let body = OpenAIWire.body(agentBody(.openai, messages))
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["parallel_tool_calls"] as? Bool, false)
        XCTAssertNil(body["cache_control"])
        let tool = try XCTUnwrap((body["tools"] as? [[String: Any]])?.first)
        XCTAssertEqual(tool["strict"] as? Bool, false, "our tools have optional fields")
        XCTAssertNotNil(tool["parameters"])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 3)
        XCTAssertEqual(input[1]["type"] as? String, "function_call")
        XCTAssertEqual(input[2]["type"] as? String, "function_call_output")
        XCTAssertEqual(input[2]["call_id"] as? String, "c1")
        let output = try XCTUnwrap(input[2]["output"] as? [[String: Any]])
        XCTAssertEqual(output.map { $0["type"] as? String }, ["input_text", "input_image"])
        XCTAssertEqual(output[1]["image_url"] as? String, "data:image/jpeg;base64," + png)
    }

    func testOpenAIToolCallKeepsReasoningForTheNextRequest() throws {
        let turn = try read(.openai, sse([
            ["type": "response.output_item.done", "item": ["type": "reasoning", "id": "r1", "encrypted_content": "zzz", "summary": []]],
            ["type": "response.output_item.done", "item": ["type": "function_call", "call_id": "c9", "name": "tap", "arguments": "{\"element\":2}"]],
            ["type": "response.completed", "response": ["status": "completed"]],
        ]))
        XCTAssertEqual(turn.stopReason, "tool_use")
        let use = try XCTUnwrap(turn.content.first { $0["type"] as? String == "tool_use" })
        XCTAssertEqual(use["id"] as? String, "c9")
        XCTAssertEqual((use["input"] as? [String: Any])?["element"] as? Int, 2)
        let body = OpenAIWire.body(agentBody(.openai, [["role": "assistant", "content": turn.content]]))
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["reasoning", "function_call"])
        XCTAssertEqual(input[0]["encrypted_content"] as? String, "zzz")
    }

    func testOpenAITextRefusalAndFailures() throws {
        var accumulator = OpenAIAccumulator()
        var streamed = ""
        accumulator.onText = { streamed += $0 }
        sse([["type": "response.output_text.delta", "delta": "Hi"],
             ["type": "response.output_item.done", "item": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Hi"]]]],
             ["type": "response.completed", "response": [:]]]).forEach { accumulator.feed(line: $0) }
        XCTAssertEqual(streamed, "Hi")
        XCTAssertEqual(try accumulator.turn().text, "Hi")
        XCTAssertEqual(try accumulator.turn().stopReason, "end_turn")

        let refused = try read(.openai, sse([
            ["type": "response.output_item.done", "item": ["type": "message", "content": [["type": "refusal", "refusal": "no"]]]],
            ["type": "response.completed", "response": [:]]]))
        XCTAssertEqual(refused.stopReason, "refusal")
        let long = try read(.openai, sse([["type": "response.incomplete", "response": ["incomplete_details": ["reason": "max_output_tokens"]]]]))
        XCTAssertEqual(long.stopReason, "max_tokens")
        XCTAssertThrowsError(try read(.openai, sse([["type": "response.failed", "response": ["error": ["message": "boom"]]]])))
        XCTAssertThrowsError(try read(.openai, sse([["type": "error", "message": "boom"]])))
        XCTAssertThrowsError(try read(.openai, sse([["type": "response.output_text.delta", "delta": "cut"]])))
    }

    func testOpenRouterRequestSendsThePictureAfterTheToolResult() throws {
        let details: [[String: Any]] = [["type": "reasoning.encrypted", "data": "zzz", "index": 0]]
        let messages = conversation([["type": "reasoning_details", "details": details],
                                     ["type": "tool_use", "id": "c1", "name": "open_app", "input": ["name": "Maps"]]])
        let body = OpenRouterWire.body(agentBody(.openrouter, messages))
        XCTAssertEqual((body["provider"] as? [String: Any])?["data_collection"] as? String, "deny")
        XCTAssertNil(body["output_config"])
        let sent = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["role"] as? String }, ["system", "user", "assistant", "tool", "user"])
        XCTAssertEqual((sent[2]["reasoning_details"] as? [[String: Any]])?.first?["data"] as? String, "zzz")
        let call = try XCTUnwrap((sent[2]["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: Any])
        XCTAssertEqual(call["arguments"] as? String, #"{"name":"Maps"}"#)
        XCTAssertEqual(sent[3]["tool_call_id"] as? String, "c1")
        XCTAssertEqual(sent[3]["content"] as? String, "Opened.")
        let parts = try XCTUnwrap(sent[4]["content"] as? [[String: Any]])
        XCTAssertEqual((parts.last?["image_url"] as? [String: Any])?["url"] as? String, "data:image/jpeg;base64," + png)
    }

    func testOpenRouterPutsAStreamedCallBackTogether() throws {
        func chunk(_ delta: [String: Any], _ finish: String? = nil) -> [String: Any] {
            ["choices": [["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]]]
        }
        let turn = try read(.openrouter, [": OPENROUTER PROCESSING"] + sse([
            chunk(["reasoning_details": [["type": "reasoning.text", "index": 0, "text": "Let me "]]]),
            chunk(["reasoning_details": [["type": "reasoning.text", "index": 0, "text": "see.", "signature": "sig"]]]),
            chunk(["tool_calls": [["index": 0, "id": "c3", "type": "function", "function": ["name": "open_app", "arguments": "{\"na"]]]]),
            chunk(["tool_calls": [["index": 0, "function": ["arguments": "me\":\"Maps\"}"]]]]),
            chunk([:], "tool_calls"),
        ]) + ["data: [DONE]"])
        XCTAssertEqual(turn.stopReason, "tool_use")
        let use = try XCTUnwrap(turn.content.first { $0["type"] as? String == "tool_use" })
        XCTAssertEqual((use["input"] as? [String: Any])?["name"] as? String, "Maps")
        let details = try XCTUnwrap(turn.content.first { $0["type"] as? String == "reasoning_details" }?["details"] as? [[String: Any]])
        XCTAssertEqual(details.count, 1)
        XCTAssertEqual(details[0]["text"] as? String, "Let me see.")
        XCTAssertEqual(details[0]["signature"] as? String, "sig")
    }

    func testOpenRouterKeepsSeparateReasoningSeparate() throws {
        // Some hosts number every block 0.
        let pieces: [[String: Any]] = [
            ["type": "reasoning.encrypted", "index": 0, "data": "aaa"],
            ["type": "reasoning.encrypted", "index": 0, "data": "bbb"],
            ["type": "reasoning.text", "index": 0, "text": "one", "signature": "s1"],
            ["type": "reasoning.text", "index": 0, "text": "two ", "id": "x"],
            ["type": "reasoning.text", "index": 0, "text": "more", "id": "x"],
            ["type": "reasoning.text", "index": 0, "text": "other", "id": "y"],
        ]
        let turn = try read(.openrouter, sse(pieces.map { ["choices": [["delta": ["reasoning_details": [$0]]]]] }
            + [["choices": [["delta": [:], "finish_reason": "stop"]]]]))
        let details = try XCTUnwrap(turn.content.first?["details"] as? [[String: Any]])
        XCTAssertEqual(details.compactMap { $0["data"] as? String }, ["aaa", "bbb"])
        XCTAssertEqual(details.compactMap { $0["text"] as? String }, ["one", "two more", "other"])
    }

    func testOpenRouterEndingsAndErrors() throws {
        let text = try read(.openrouter, sse([["choices": [["delta": ["content": "Done"], "finish_reason": "stop"]]]]))
        XCTAssertEqual(text.text, "Done")
        XCTAssertEqual(text.stopReason, "end_turn")
        let long = try read(.openrouter, sse([["choices": [["delta": ["content": "a"], "finish_reason": "length"]]]]))
        XCTAssertEqual(long.stopReason, "max_tokens")
        XCTAssertThrowsError(try read(.openrouter, sse([["error": ["code": 502, "message": "Provider disconnected"],
                                                         "choices": [["delta": [:], "finish_reason": "error"]]]])))
        XCTAssertThrowsError(try read(.openrouter, sse([["choices": [["delta": ["content": "cut"]]]]])))
    }
}
