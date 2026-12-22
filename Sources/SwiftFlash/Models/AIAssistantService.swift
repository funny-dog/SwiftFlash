import Combine
import Foundation

// MARK: - AI assistant settings (inline completion etc.)

/// Settings for editor AI features. The provider (gateway URL + API key) is shared with the
/// commit-message AI (`CommitMessageSettingsStore`), so e.g. a Zed-configured workbuddy gateway
/// powers commits and inline completion alike.
@MainActor
final class AIAssistantSettings: ObservableObject {
    static let shared = AIAssistantSettings()

    private enum Keys {
        static let inlineEnabled = "swiftflash.ai.inlineCompletion.enabled"
        static let inlineModel = "swiftflash.ai.inlineCompletion.model"
        static let chatModel = "swiftflash.ai.chat.model"
        static let chatEnabled = "swiftflash.ai.chat.enabled"
        static let commitEnabled = "swiftflash.ai.commit.enabled"
    }

    private let defaults: UserDefaults

    @Published var inlineCompletionEnabled: Bool {
        didSet { defaults.set(inlineCompletionEnabled, forKey: Keys.inlineEnabled) }
    }

    /// Empty means "use the provider's configured model".
    @Published var inlineCompletionModel: String {
        didSet { defaults.set(inlineCompletionModel, forKey: Keys.inlineModel) }
    }

    /// Model override for chat / explain / edit. Empty means "use the provider's configured model".
    @Published var chatModel: String {
        didSet { defaults.set(chatModel, forKey: Keys.chatModel) }
    }

    @Published var chatEnabled: Bool {
        didSet { defaults.set(chatEnabled, forKey: Keys.chatEnabled) }
    }

    @Published var commitEnabled: Bool {
        didSet { defaults.set(commitEnabled, forKey: Keys.commitEnabled) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        chatEnabled = defaults.object(forKey: Keys.chatEnabled) as? Bool ?? true
        commitEnabled = defaults.object(forKey: Keys.commitEnabled) as? Bool ?? true
        chatModel = defaults.string(forKey: Keys.chatModel) ?? ""
        inlineCompletionEnabled = defaults.object(forKey: Keys.inlineEnabled) as? Bool ?? true
        inlineCompletionModel = defaults.string(forKey: Keys.inlineModel) ?? ""
    }

    /// Provider config for inline completion, with the optional model override applied.
    func resolvedInlineConfig() -> CommitMessageAIConfig? {
        resolvedConfig(modelOverride: inlineCompletionModel)
    }

    /// Provider config for chat / explain / edit, with the optional model override applied.
    func resolvedChatConfig() -> CommitMessageAIConfig? {
        resolvedConfig(modelOverride: chatModel)
    }

    private func resolvedConfig(modelOverride: String) -> CommitMessageAIConfig? {
        guard let base = CommitMessageSettingsStore.shared.resolvedConfig() else { return nil }
        let override = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !override.isEmpty else { return base }
        return CommitMessageAIConfig(
            sourceLabel: base.sourceLabel,
            providerName: base.providerName,
            apiURL: base.apiURL,
            model: override,
            apiKeyEnvVar: base.apiKeyEnvVar
        )
    }
}

// MARK: - Model & balance info

struct AIModelInfo: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let rate: String?
}

struct AIBalanceInfo: Equatable, Sendable {
    let label: String
}

// MARK: - Chat client

enum AIChatClient {
    private static let maxResponseBytes = 1_000_000

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Single-shot OpenAI-compatible chat completion. Cancellable via task cancellation.
    static func complete(
        config: CommitMessageAIConfig,
        system: String,
        user: String,
        maxTokens: Int,
        temperature: Double = 0,
        timeout: TimeInterval = 15
    ) async throws -> String {
        try await chat(
            config: config,
            messages: [["role": "system", "content": system], ["role": "user", "content": user]],
            maxTokens: maxTokens,
            temperature: temperature,
            timeout: timeout
        )
    }

    /// Multi-turn OpenAI-compatible chat completion. Cancellable via task cancellation.
    static func chat(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0,
        timeout: TimeInterval = 15
    ) async throws -> String {
        guard let endpointURL = CommitMessageGenerator.completionsEndpointURL(from: config.apiURL) else {
            throw CommitMessageGeneratorError.invalidEndpointURL
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        if CommitMessageGenerator.isLoopbackHost(endpointURL.host) {
            sessionConfig.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: sessionConfig, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = CommitMessageGenerator.resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": config.model,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, data.count <= maxResponseBytes else {
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            var message = ""
            if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let err = json["error"] as? [String: Any],
               let m = err["message"] as? String {
                message = m
            }
            throw CommitMessageGeneratorError.httpError(
                statusCode: http.statusCode,
                message: CommitMessageGenerator.redactSecrets(in: message)
            )
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw CommitMessageGeneratorError.emptyResponse
        }
        return content
    }

    /// Derives the OpenAI-compatible `/models` endpoint URL from `apiURL`.
    static func modelsEndpointURL(from apiURL: String) -> URL? {
        guard let completionsURL = CommitMessageGenerator.completionsEndpointURL(from: apiURL),
              var components = URLComponents(url: completionsURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let suffix = "/chat/completions"
        if components.path.hasSuffix(suffix) {
            components.path = String(components.path.dropLast(suffix.count)) + "/models"
        } else {
            components.path = components.path + "/models"
        }
        return components.url
    }

    /// Fetches available models from an OpenAI-compatible `/models` endpoint.
    static func fetchModels(
        config: CommitMessageAIConfig,
        timeout: TimeInterval = 8
    ) async throws -> [AIModelInfo] {
        guard let endpointURL = modelsEndpointURL(from: config.apiURL) else {
            throw CommitMessageGeneratorError.invalidEndpointURL
        }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        if CommitMessageGenerator.isLoopbackHost(endpointURL.host) {
            sessionConfig.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: sessionConfig, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        if let apiKey = CommitMessageGenerator.resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= maxResponseBytes,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else {
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }

        return list.compactMap { item in
            guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else { return nil }
            let rawDisplay = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawDisplay?.isEmpty == false) ? rawDisplay! : id
            let rawRate = (item["rate"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rate = (rawRate?.isEmpty == false) ? rawRate : nil
            return AIModelInfo(id: id, displayName: displayName, rate: rate)
        }
    }

    /// Queries documented public balance/credits endpoints only (DeepSeek, OpenRouter).
    /// Returns nil when the provider has no documented balance endpoint or the request fails.
    static func fetchBalance(
        config: CommitMessageAIConfig,
        timeout: TimeInterval = 8
    ) async -> AIBalanceInfo? {
        guard let baseURL = URL(string: config.apiURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = baseURL.host?.lowercased(),
              let apiKey = CommitMessageGenerator.resolveAPIKey(config: config),
              !apiKey.isEmpty else {
            return nil
        }

        let endpointURL: URL?
        let parser: (Data) -> AIBalanceInfo?
        if host == "api.deepseek.com" || host.hasSuffix(".deepseek.com") {
            endpointURL = URL(string: "https://api.deepseek.com/user/balance")
            parser = { data in
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let infos = json["balance_infos"] as? [[String: Any]],
                      let first = infos.first,
                      let total = first["total_balance"] as? String else { return nil }
                let currency = (first["currency"] as? String)?.uppercased() ?? ""
                let symbol: String
                switch currency {
                case "CNY": symbol = "¥"
                case "USD": symbol = "$"
                default: symbol = currency.isEmpty ? "" : "\(currency) "
                }
                return AIBalanceInfo(label: "\(symbol)\(total)")
            }
        } else if host == "openrouter.ai" || host.hasSuffix(".openrouter.ai") {
            endpointURL = URL(string: "https://openrouter.ai/api/v1/credits")
            parser = { data in
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let info = json["data"] as? [String: Any],
                      let totalCredits = info["total_credits"] as? Double,
                      let totalUsage = info["total_usage"] as? Double else { return nil }
                let remaining = max(0, totalCredits - totalUsage)
                return AIBalanceInfo(label: String(format: "$%.2f", remaining))
            }
        } else {
            return nil
        }

        guard let url = endpointURL else { return nil }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: sessionConfig, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await session.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= maxResponseBytes else {
            return nil
        }
        return parser(data)
    }
}

// MARK: - Inline completion prompt/response handling

enum InlineCompletionEngine {
    static let maxPrefixChars = 3_000
    static let maxSuffixChars = 1_000
    static let maxOutputLines = 8

    static let systemPrompt = """
    You are a code completion engine embedded in a code editor.
    The user message contains a file split at the cursor: the text before the cursor, the marker <CURSOR>, then the text after it.
    Reply with ONLY the text to insert at <CURSOR>. No explanations, no Markdown code fences, no repetition of existing text.
    Keep it short: finish the current statement or the next few lines at most. Match the file's indentation and style.
    If nothing useful can be inserted, reply with an empty string.
    """

    static func buildUserPrompt(fileName: String, language: String, prefix: String, suffix: String) -> String {
        "File: \(fileName) (\(language))\n\n\(prefix)<CURSOR>\(suffix)"
    }

    static func truncatedPrefix(_ text: String) -> String {
        guard text.count > maxPrefixChars else { return text }
        let cut = String(text.suffix(maxPrefixChars))
        // Start on a line boundary so the model sees whole lines.
        if let nl = cut.firstIndex(of: "\n") {
            return String(cut[cut.index(after: nl)...])
        }
        return cut
    }

    static func truncatedSuffix(_ text: String) -> String {
        guard text.count > maxSuffixChars else { return text }
        let cut = String(text.prefix(maxSuffixChars))
        if let nl = cut.lastIndex(of: "\n") {
            return String(cut[..<nl])
        }
        return cut
    }

    /// Cleans raw model output into insertable text. Returns nil when nothing useful remains.
    static func sanitize(_ raw: String, prefix: String, suffix: String) -> String? {
        var text = raw

        // Drop reasoning blocks.
        if let regex = try? NSRegularExpression(pattern: #"<think\b[^>]*>[\s\S]*?(</think>|$)"#, options: [.caseInsensitive]) {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
            )
        }

        // Strip a wrapping code fence if the model added one.
        let trimmedLead = text.drop(while: { $0 == "\n" || $0 == " " })
        if trimmedLead.hasPrefix("```") {
            var lines = String(trimmedLead).components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                lines.removeLast()
            }
            text = lines.joined(separator: "\n")
        }

        // Remove trailing whitespace/newlines but keep meaningful leading whitespace.
        while let last = text.last, last == "\n" || last == " " || last == "\t" || last == "\r" {
            text.removeLast()
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")

        // Model echoed the marker.
        text = text.replacingOccurrences(of: "<CURSOR>", with: "")

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // Don't re-insert text already sitting right after the cursor (common model echo).
        let suffixHead = suffix.prefix(while: { $0 != "\n" })
        if !suffixHead.isEmpty, text == String(suffixHead) { return nil }

        var lines = text.components(separatedBy: "\n")
        if lines.count > maxOutputLines {
            lines = Array(lines.prefix(maxOutputLines))
            text = lines.joined(separator: "\n")
        }
        return text
    }

    /// Paths whose contents must never be sent to a model.
    static func isSensitive(path: String?) -> Bool {
        guard let path else { return false }
        return CommitMessageGenerator.isSensitiveUntrackedPath(path)
    }
}
