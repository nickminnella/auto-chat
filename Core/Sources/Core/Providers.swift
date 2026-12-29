import Foundation

public struct ModelChoice: Identifiable, Equatable {
    public var id: String
    public var title: String
    public var blurb: String
}

/// Who runs the model. Each has its own key, which is only ever sent to that
/// company's fixed address.
public enum Provider: String, Codable, CaseIterable, Identifiable {
    case anthropic, openai, openrouter

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .anthropic: return "Claude"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter"
        }
    }
    /// Who receives what is on screen.
    public var recipient: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter and the company hosting the model"
        }
    }
    public var keySite: String {
        switch self {
        case .anthropic: return "platform.claude.com"
        case .openai: return "platform.openai.com"
        case .openrouter: return "openrouter.ai"
        }
    }
    public var keyPlaceholder: String {
        switch self {
        case .anthropic: return "sk-ant-…"
        case .openai: return "sk-…"
        case .openrouter: return "sk-or-…"
        }
    }
    /// The Keychain account the key is stored under.
    public var keyAccount: String { rawValue + "-api-key" }

    public var models: [ModelChoice] {
        switch self {
        case .anthropic:
            return [ModelChoice(id: "claude-opus-5-6", title: "Opus 5.6", blurb: "Smartest"),
                    ModelChoice(id: "claude-sonnet-5-6", title: "Sonnet 5.6", blurb: "Balanced"),
                    ModelChoice(id: "claude-haiku-5-5", title: "Haiku 5.5", blurb: "Fastest, cheapest")]
        case .openai:
            return [ModelChoice(id: "gpt-6.3-astra", title: "GPT-6.3 Astra", blurb: "Smartest"),
                    ModelChoice(id: "gpt-6.2-sol", title: "GPT-6.2 Sol", blurb: "Balanced"),
                    ModelChoice(id: "gpt-6-luna", title: "GPT-6 Luna", blurb: "Fastest, cheapest")]
        case .openrouter:
            return [ModelChoice(id: "anthropic/claude-sonnet-5.6", title: "Claude Sonnet 5.6", blurb: "Anthropic"),
                    ModelChoice(id: "openai/gpt-6.2-sol", title: "GPT-6.2 Sol", blurb: "OpenAI"),
                    ModelChoice(id: "google/gemini-4-hydrogen", title: "Gemini 4 Hydrogen", blurb: "Google")]
        }
    }
    public var defaultModel: String {
        switch self {
        case .anthropic: return "claude-opus-5-6"
        case .openai: return "gpt-6.2-sol"
        case .openrouter: return "anthropic/claude-sonnet-5.6"
        }
    }

    private var endpoint: (host: String, path: String) {
        switch self {
        case .anthropic: return ("https://api.anthropic.com", "v1/messages")
        case .openai: return ("https://api.openai.com", "v1/responses")
        case .openrouter: return ("https://openrouter.ai", "api/v1/chat/completions")
        }
    }

    /// `body` is the agent's request, which is in Anthropic's shape.
    /// `baseURL` stands in for the company's server in tests.
    func urlRequest(_ body: [String: Any], betas: [String], apiKey: String, baseURL: URL?) throws -> URLRequest {
        var http = URLRequest(url: (baseURL ?? URL(string: endpoint.host)!).appendingPathComponent(endpoint.path))
        http.httpMethod = "POST"
        http.timeoutInterval = 120
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        let sent: [String: Any]
        switch self {
        case .anthropic:
            http.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            http.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
            if !betas.isEmpty { http.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }
            sent = body
        case .openai:
            http.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
            sent = OpenAIWire.body(body)
        case .openrouter:
            http.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
            sent = OpenRouterWire.body(body)
        }
        http.httpBody = try JSONSerialization.data(withJSONObject: sent)
        return http
    }

    func accumulator() -> ResponseAccumulator {
        switch self {
        case .anthropic: return StreamAccumulator()
        case .openai: return OpenAIAccumulator()
        case .openrouter: return OpenRouterAccumulator()
        }
    }
}
