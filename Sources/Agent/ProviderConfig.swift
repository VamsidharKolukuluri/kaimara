import Foundation
import Providers

public enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case demo, anthropic, openAICompatible, gemini, claudeCode

    public var label: String {
        switch self {
        case .demo: "Offline demo"
        case .anthropic: "Anthropic"
        case .openAICompatible: "OpenAI-compatible"
        case .gemini: "Google Gemini"
        case .claudeCode: "Claude (your plan)"
        }
    }
    public var needsAPIKey: Bool { self == .anthropic || self == .gemini }
}

/// A user-configurable provider entry. API keys are not stored here; they
/// live in the Keychain under `keychainAccount`.
public struct ProviderConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: ProviderKind
    public var name: String
    public var baseURL: String
    public var model: String
    public var suggestedModels: [String]
    /// OpenAI-compatible only: send `stream_options.include_usage`.
    public var includeUsage: Bool
    /// OpenAI-compatible only: whether a key is expected (false for local servers).
    public var usesAPIKey: Bool
    /// Model for inline autocomplete; nil picks a fast one for the provider.
    public var completionModel: String?

    /// Autocomplete wants speed over depth: a small, fast model where the
    /// provider has one. Nil when the provider is too slow to suggest while
    /// typing (the Claude Code CLI starts a process per request).
    public var autocompleteModel: String? {
        if let m = completionModel?.trimmingCharacters(in: .whitespaces), !m.isEmpty { return m }
        switch kind {
        case .anthropic: return "claude-haiku-5-5"
        case .gemini: return "gemini-2.5-flash"
        case .claudeCode: return nil
        case .demo, .openAICompatible: return model
        }
    }

    public var keychainAccount: String { "provider." + id }

    /// How the provider is reached: signing in with a plan, an API key,
    /// a model on this Mac, or the offline demo.
    public enum Group: String, CaseIterable, Sendable {
        case account, apiKey, local, demo
        public var title: String {
            switch self {
            case .account: "Sign in with your plan"
            case .apiKey: "API key"
            case .local: "On this Mac"
            case .demo: "Try it"
            }
        }
    }

    public var group: Group {
        switch kind {
        case .demo: .demo
        case .claudeCode: .account
        case .anthropic, .gemini: .apiKey
        case .openAICompatible: usesAPIKey ? .apiKey : .local
        }
    }

    /// The sign-in this provider needs, if it is reached through an account.
    public var account: AccountService? { kind == .claudeCode ? .claude : nil }

    public init(id: String, kind: ProviderKind, name: String, baseURL: String = "", model: String,
                suggestedModels: [String] = [], includeUsage: Bool = true, usesAPIKey: Bool = true) {
        self.id = id; self.kind = kind; self.name = name; self.baseURL = baseURL; self.model = model
        self.suggestedModels = suggestedModels; self.includeUsage = includeUsage; self.usesAPIKey = usesAPIKey
    }

    public static let defaults: [ProviderConfig] = [
        .init(id: "demo", kind: .demo, name: "Offline demo", model: "demo", suggestedModels: ["demo"], usesAPIKey: false),
        .init(id: "anthropic", kind: .anthropic, name: "Anthropic API", baseURL: "https://api.anthropic.com",
              model: "claude-opus-5-5", suggestedModels: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]),
        .init(id: "openai", kind: .openAICompatible, name: "OpenAI API", baseURL: "https://api.openai.com/v1",
              model: "gpt-4.1-mini", suggestedModels: ["gpt-4.1-mini", "gpt-4.1", "gpt-4o-mini"]),
        .init(id: "deepseek", kind: .openAICompatible, name: "DeepSeek", baseURL: "https://api.deepseek.com/v1",
              model: "deepseek-chat", suggestedModels: ["deepseek-chat", "deepseek-reasoner"]),
        .init(id: "openrouter", kind: .openAICompatible, name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1",
              model: "anthropic/claude-sonnet-5-5", suggestedModels: []),
        .init(id: "ollama", kind: .openAICompatible, name: "Ollama (local)", baseURL: "http://localhost:11434/v1",
              model: "llama3.2", suggestedModels: ["llama3.2", "qwen2.5-coder"], usesAPIKey: false),
        .init(id: "lmstudio", kind: .openAICompatible, name: "LM Studio (local)", baseURL: "http://localhost:1234/v1",
              model: "local-model", suggestedModels: [], usesAPIKey: false),
        .init(id: "gemini", kind: .gemini, name: "Gemini API", baseURL: "https://generativelanguage.googleapis.com",
              model: "gemini-2.5-flash", suggestedModels: ["gemini-2.5-flash", "gemini-2.5-pro"]),
        .init(id: "claude-code", kind: .claudeCode, name: "Claude", model: "default",
              suggestedModels: ["default", "sonnet", "opus"], usesAPIKey: false),
    ]

    /// Builds the provider. Throws when a required key or executable is missing.
    /// `readOnly` builds Claude Code in plan mode, so it cannot edit files (inline edits).
    public func makeProvider(secrets: SecretStore, workspace: URL, readOnly: Bool = false) throws -> ChatProvider {
        let key = secrets.secret(for: keychainAccount)
        switch kind {
        case .demo:
            return DemoProvider()
        case .anthropic:
            guard let key, !key.isEmpty else { throw ProviderError.missingAPIKey(name) }
            return AnthropicProvider(apiKey: key, baseURL: try url())
        case .openAICompatible:
            if usesAPIKey && (key ?? "").isEmpty { throw ProviderError.missingAPIKey(name) }
            return OpenAICompatibleProvider(providerID: id, baseURL: try url(), apiKey: key, includeUsage: includeUsage)
        case .gemini:
            guard let key, !key.isEmpty else { throw ProviderError.missingAPIKey(name) }
            return GeminiProvider(apiKey: key, baseURL: try url())
        case .claudeCode:
            guard let exe = ClaudeCodeProvider.locate() else {
                throw ProviderError.process("Claude Code isn't installed. Open Settings › Accounts to install it and sign in.")
            }
            return ClaudeCodeProvider(executable: exe, workspace: workspace, permissionMode: readOnly ? "plan" : "acceptEdits")
        }
    }

    private func url() throws -> URL {
        guard let u = URL(string: baseURL.trimmingCharacters(in: .whitespaces)), u.scheme != nil else {
            throw ProviderError.invalidResponse("invalid base URL '\(baseURL)'")
        }
        return u
    }
}
