import Combine
import Darwin
import Foundation

// MARK: - AI assistant settings (inline completion etc.)

/// Settings for editor AI features. The provider (gateway URL + API key) is shared with the
/// commit-message AI (`CommitMessageSettingsStore`), so a local or remote OpenAI-compatible gateway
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
    let isCredits: Bool
    let detail: String?

    init(label: String, isCredits: Bool = false, detail: String? = nil) {
        self.label = label
        self.isCredits = isCredits
        self.detail = detail
    }
}

struct AIChatResponse: Equatable, Sendable {
    let content: String
    let finishReason: String?

    var isTruncatedByLength: Bool {
        guard let reason = finishReason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return reason == "length" || reason == "max_tokens"
    }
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

    /// Canonical provider+endpoint signature used to prevent auto-forwarding history across endpoints.
    static func endpointSignature(for config: CommitMessageAIConfig) -> String {
        let normalizedEndpoint = CommitMessageGenerator.completionsEndpointURL(from: config.apiURL)?
            .absoluteString.lowercased()
            ?? config.apiURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let provider = config.providerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(provider)|\(normalizedEndpoint)"
    }

    /// Canonical metadata cache signature (endpoint + provider + source + key env var) so cached models/balance
    /// never leak across account or endpoint switches.
    static func metadataSignature(for config: CommitMessageAIConfig) -> String {
        let endpointSig = endpointSignature(for: config)
        let source = config.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let envVar = config.apiKeyEnvVar.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(endpointSig)|\(source)|\(envVar)"
    }

    private static func makeNoRedirectSession(
        for url: URL,
        timeout: TimeInterval,
        sessionConfiguration: URLSessionConfiguration?
    ) -> URLSession {
        let sessionConfig = (sessionConfiguration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        if CommitMessageGenerator.isLoopbackHost(url.host) {
            sessionConfig.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: sessionConfig, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    /// Parses an OpenAI-compatible chat completion JSON payload, preserving `finish_reason`.
    static func parseChatResponse(from data: Data) throws -> AIChatResponse {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw CommitMessageGeneratorError.emptyResponse
        }
        let finishReason = first["finish_reason"] as? String
        return AIChatResponse(content: content, finishReason: finishReason)
    }

    /// Multi-turn OpenAI-compatible chat completion returning content and finish metadata.
    static func chatDetailed(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0,
        timeout: TimeInterval = 15,
        sessionConfiguration: URLSessionConfiguration? = nil,
        maxResponseBytes: Int = AIChatClient.maxResponseBytes,
        apiKeyOverride: String? = nil
    ) async throws -> AIChatResponse {
        guard let endpointURL = CommitMessageGenerator.completionsEndpointURL(from: config.apiURL) else {
            throw CommitMessageGeneratorError.invalidEndpointURL
        }

        let session = makeNoRedirectSession(
            for: endpointURL,
            timeout: timeout,
            sessionConfiguration: sessionConfiguration
        )
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = apiKeyOverride ?? CommitMessageGenerator.resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": config.model,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, http) = try await CommitMessageGenerator.readBoundedHTTPResponse(
            session: session,
            request: request,
            maxBytes: maxResponseBytes
        )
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
        return try parseChatResponse(from: data)
    }

    /// Multi-turn OpenAI-compatible chat completion. Cancellable via task cancellation.
    static func chat(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0,
        timeout: TimeInterval = 15
    ) async throws -> String {
        try await chatDetailed(
            config: config,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            timeout: timeout
        ).content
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
        timeout: TimeInterval = 8,
        sessionConfiguration: URLSessionConfiguration? = nil,
        maxResponseBytes: Int = AIChatClient.maxResponseBytes,
        apiKeyOverride: String? = nil
    ) async throws -> [AIModelInfo] {
        guard let endpointURL = modelsEndpointURL(from: config.apiURL) else {
            throw CommitMessageGeneratorError.invalidEndpointURL
        }
        let session = makeNoRedirectSession(
            for: endpointURL,
            timeout: timeout,
            sessionConfiguration: sessionConfiguration
        )
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        if let apiKey = apiKeyOverride ?? CommitMessageGenerator.resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, http) = try await CommitMessageGenerator.readBoundedHTTPResponse(
            session: session,
            request: request,
            maxBytes: maxResponseBytes
        )
        guard (200..<300).contains(http.statusCode),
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

    /// Queries balance/credits for known providers (DeepSeek, OpenRouter) and local loopback gateways.
    /// For local loopback gateways, tries `<apiURL>/credits` first for detailed groups, then falls back to `/status`.
    static func fetchBalance(
        config: CommitMessageAIConfig,
        timeout: TimeInterval = 8,
        sessionConfiguration: URLSessionConfiguration? = nil,
        maxResponseBytes: Int = AIChatClient.maxResponseBytes,
        apiKeyOverride: String? = nil
    ) async -> AIBalanceInfo? {
        guard !Task.isCancelled,
              let baseURL = URL(string: config.apiURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = baseURL.host?.lowercased(),
              let apiKey = apiKeyOverride ?? CommitMessageGenerator.resolveAPIKey(config: config),
              !apiKey.isEmpty else {
            return nil
        }

        // Local loopback OpenAI-compatible proxy
        if CommitMessageGenerator.isLoopbackHost(host) {
            let providerKey = baseURL.pathComponents.first(where: { $0 != "/" })
            return await fetchLocalProxyBalance(
                baseURL: baseURL,
                providerKey: providerKey,
                apiKey: apiKey,
                timeout: timeout,
                sessionConfiguration: sessionConfiguration,
                maxResponseBytes: maxResponseBytes
            )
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
        let session = makeNoRedirectSession(
            for: url,
            timeout: timeout,
            sessionConfiguration: sessionConfiguration
        )
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (data, http) = try? await CommitMessageGenerator.readBoundedHTTPResponse(
            session: session,
            request: request,
            maxBytes: maxResponseBytes
        ),
              !Task.isCancelled,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return parser(data)
    }

    private static func fetchLocalProxyBalance(
        baseURL: URL,
        providerKey: String?,
        apiKey: String,
        timeout: TimeInterval,
        sessionConfiguration: URLSessionConfiguration?,
        maxResponseBytes: Int
    ) async -> AIBalanceInfo? {
        let session = makeNoRedirectSession(
            for: baseURL,
            timeout: timeout,
            sessionConfiguration: sessionConfiguration
        )
        defer { session.invalidateAndCancel() }

        // 1. Prefer detailed `<apiURL>/credits` endpoint if exposed by the proxy.
        var normalizedBase = baseURL.absoluteString
        while normalizedBase.hasSuffix("/") { normalizedBase.removeLast() }
        if let creditsURL = URL(string: "\(normalizedBase)/credits") {
            var req = URLRequest(url: creditsURL)
            req.httpMethod = "GET"
            req.timeoutInterval = timeout
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            if let (data, http) = try? await CommitMessageGenerator.readBoundedHTTPResponse(
                session: session,
                request: req,
                maxBytes: maxResponseBytes
            ),
               !Task.isCancelled,
               (200..<300).contains(http.statusCode),
               let parsed = parseLocalProxyCreditsDetail(data) {
                return parsed
            }
        }

        guard !Task.isCancelled else { return nil }

        // 2. Fallback to `<origin>/status` -> `providers.<providerKey>.credits`.
        guard let providerKey, !providerKey.isEmpty,
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = "/status"
        components.query = nil
        components.fragment = nil
        guard let statusURL = components.url else { return nil }

        var statusReq = URLRequest(url: statusURL)
        statusReq.httpMethod = "GET"
        statusReq.timeoutInterval = timeout
        statusReq.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        guard let (data, http) = try? await CommitMessageGenerator.readBoundedHTTPResponse(
            session: session,
            request: statusReq,
            maxBytes: maxResponseBytes
        ),
              !Task.isCancelled,
              (200..<300).contains(http.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let providers = json["providers"] as? [String: Any] else {
            return nil
        }

        let providerObj = (providers[providerKey] as? [String: Any])
            ?? providers.first(where: { $0.key.lowercased() == providerKey.lowercased() })?.value as? [String: Any]
        guard let creditsValue = providerObj?["credits"],
              let formatted = formatCreditsNumber(creditsValue) else {
            return nil
        }
        return AIBalanceInfo(label: formatted, isCredits: true, detail: nil)
    }

    private static func parseLocalProxyCreditsDetail(_ data: Data) -> AIBalanceInfo? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        // Compact format: { total, plan, groups: [{ name, remain }] }
        if let info = buildCreditsInfo(
            total: json["total"],
            plan: json["plan"] as? String,
            groups: json["groups"] as? [[String: Any]],
            nameKey: "name",
            remainKey: "remain"
        ) {
            return info
        }

        // Upstream format: { data: { TotalCredits, SubscriptionPackageName, CreditGroups: [{ Name, CycleRemainCapacity }] } }
        if let payload = json["data"] as? [String: Any] {
            return buildCreditsInfo(
                total: payload["TotalCredits"],
                plan: payload["SubscriptionPackageName"] as? String,
                groups: payload["CreditGroups"] as? [[String: Any]],
                nameKey: "Name",
                remainKey: "CycleRemainCapacity"
            )
        }
        return nil
    }

    private static func buildCreditsInfo(
        total: Any?,
        plan: String?,
        groups: [[String: Any]]?,
        nameKey: String,
        remainKey: String
    ) -> AIBalanceInfo? {
        guard let total, let formattedTotal = formatCreditsNumber(total) else {
            return nil
        }
        var lines: [String] = []
        if let plan, !plan.isEmpty {
            lines.append(plan)
        }
        if let groups {
            for g in groups {
                guard let name = g[nameKey] as? String,
                      let remain = g[remainKey],
                      let remainNum = parseDouble(remain), remainNum > 0,
                      let remainStr = formatCreditsNumber(remain) else { continue }
                lines.append("\(name): \(remainStr)")
            }
        }
        return AIBalanceInfo(
            label: formattedTotal,
            isCredits: true,
            detail: lines.isEmpty ? nil : lines.joined(separator: "\n")
        )
    }

    private static func parseDouble(_ value: Any) -> Double? {
        if let num = value as? NSNumber {
            return num.doubleValue
        }
        if let str = value as? String {
            return Double(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func formatCreditsNumber(_ value: Any) -> String? {
        guard let doubleValue = parseDouble(value), doubleValue.isFinite else { return nil }
        let rounded = (doubleValue * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return String(format: "%.0f", rounded)
        }
        var formatted = String(format: "%.2f", rounded)
        while formatted.hasSuffix("0") { formatted.removeLast() }
        if formatted.hasSuffix(".") { formatted.removeLast() }
        return formatted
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
        // Drop reasoning blocks.
        var text = AICodeText.stripThinking(raw)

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

    /// Paths whose contents must never be auto-attached to a model.
    /// Applies sensitive-path rules to the raw path, symlink destinations, and resolved symlink targets.
    /// Fails closed when an absolute path or symlink cannot be safely resolved.
    static func isSensitive(path: String?) -> Bool {
        guard let path else { return false }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("/") {
            return isSensitiveAbsoluteFilePath(trimmed)
        }
        return isSensitivePathString(trimmed)
    }

    static func isSensitive(url: URL?, path: String? = nil, fileName: String? = nil) -> Bool {
        if let fileName, isSensitivePathString(fileName) {
            return true
        }
        if let path, isSensitive(path: path) {
            return true
        }
        if let url {
            if !url.isFileURL {
                return true
            }
            if isSensitiveAbsoluteFilePath(url.path) {
                return true
            }
        }
        return false
    }

    static func isSensitivePathString(_ raw: String) -> Bool {
        if raw.contains("\0") { return true }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return false }
        if CommitMessageGenerator.isSensitiveUntrackedPath(cleaned) {
            return true
        }
        let components = cleaned.split(separator: "/").map(String.init)
        for component in components {
            let lower = component.lowercased()
            if lower == ".env" || lower.hasPrefix(".env.") {
                return true
            }
        }
        return false
    }

    private static func isSensitiveAbsoluteFilePath(_ path: String) -> Bool {
        if path.contains("\0") { return true }
        if isSensitivePathString(path) { return true }

        let url = URL(fileURLWithPath: path)
        let urlResolved = url.resolvingSymlinksInPath().path
        if isSensitivePathString(urlResolved) { return true }

        var st = stat()
        if lstat(path, &st) == 0 {
            let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
            if isSymlink {
                guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                    return true
                }
                if isSensitivePathString(dest) { return true }
                guard let real = resolvedRealPath(path) else {
                    // Broken symlink, symlink loop, or unreadable target: fail closed.
                    return true
                }
                return isSensitivePathString(real)
            }
            guard let real = resolvedRealPath(path) else {
                // Existing path failed canonical resolution: fail closed.
                return true
            }
            return isSensitivePathString(real)
        }

        let err = errno
        if err != ENOENT {
            // Permission denied, ELOOP, ENOTDIR, ENAMETOOLONG, etc.: fail closed.
            return true
        }

        // Target does not exist on disk (e.g. unsaved buffer or synthetic test path).
        // Walk up existing ancestors to ensure no ancestor is a broken/looping/sensitive symlink.
        var current = url.deletingLastPathComponent()
        var trailingComponents: [String] = [url.lastPathComponent]
        while current.path != "/" && !current.path.isEmpty {
            var ancestorStat = stat()
            if lstat(current.path, &ancestorStat) == 0 {
                let isSymlink = (ancestorStat.st_mode & S_IFMT) == S_IFLNK
                if isSymlink {
                    guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else {
                        return true
                    }
                    if isSensitivePathString(dest) { return true }
                }
                guard let realAncestor = resolvedRealPath(current.path) else {
                    return true
                }
                var combined = URL(fileURLWithPath: realAncestor)
                for comp in trailingComponents.reversed() {
                    combined.appendPathComponent(comp)
                }
                return isSensitivePathString(combined.path)
            }
            let ancestorErr = errno
            if ancestorErr != ENOENT {
                return true
            }
            trailingComponents.append(current.lastPathComponent)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }

        return false
    }

    private static func resolvedRealPath(_ path: String) -> String? {
        guard let ptr = realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    /// Extracts old/new paths from unified diff / git diff headers.
    /// Flags `hasUnparseableHeader` when a header cannot be safely parsed so callers can fail closed.
    static func extractDiffPaths(from rawDiff: String) -> (paths: [String], hasUnparseableHeader: Bool) {
        var paths: [String] = []
        var hasUnparseableHeader = false
        let lines = rawDiff.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        for line in lines {
            if line.hasPrefix("diff --git ") {
                let rest = String(line.dropFirst("diff --git ".count))
                if let pair = parseGitDiffHeaderPair(rest) {
                    paths.append(pair.0)
                    paths.append(pair.1)
                } else {
                    hasUnparseableHeader = true
                }
            } else if line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                let rest = String(line.dropFirst(4))
                let rawField = rest.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rest
                guard let decoded = decodeDiffPathToken(rawField) else {
                    hasUnparseableHeader = true
                    continue
                }
                if decoded != "/dev/null" {
                    paths.append(stripGitDiffPrefix(decoded))
                }
            } else if line.hasPrefix("rename from ") {
                let rest = String(line.dropFirst("rename from ".count))
                if let decoded = decodeDiffPathToken(rest) {
                    paths.append(decoded)
                } else {
                    hasUnparseableHeader = true
                }
            } else if line.hasPrefix("rename to ") {
                let rest = String(line.dropFirst("rename to ".count))
                if let decoded = decodeDiffPathToken(rest) {
                    paths.append(decoded)
                } else {
                    hasUnparseableHeader = true
                }
            } else if line.hasPrefix("copy from ") {
                let rest = String(line.dropFirst("copy from ".count))
                if let decoded = decodeDiffPathToken(rest) {
                    paths.append(decoded)
                } else {
                    hasUnparseableHeader = true
                }
            } else if line.hasPrefix("copy to ") {
                let rest = String(line.dropFirst("copy to ".count))
                if let decoded = decodeDiffPathToken(rest) {
                    paths.append(decoded)
                } else {
                    hasUnparseableHeader = true
                }
            } else if line.hasPrefix("Binary files "), line.hasSuffix(" differ") {
                let middle = String(line.dropFirst("Binary files ".count).dropLast(" differ".count))
                if let range = middle.range(of: " and ") {
                    let left = String(middle[..<range.lowerBound])
                    let right = String(middle[range.upperBound...])
                    if let dLeft = decodeDiffPathToken(left), let dRight = decodeDiffPathToken(right) {
                        if dLeft != "/dev/null" { paths.append(stripGitDiffPrefix(dLeft)) }
                        if dRight != "/dev/null" { paths.append(stripGitDiffPrefix(dRight)) }
                    } else {
                        hasUnparseableHeader = true
                    }
                } else {
                    hasUnparseableHeader = true
                }
            }
        }

        return (paths, hasUnparseableHeader)
    }

    /// Evaluates whether unified diff text contains any sensitive file (including renames, symlinks, or unparseable headers).
    static func isSensitiveDiffText(_ rawDiff: String, repoRoot: URL?) -> Bool {
        let trimmed = rawDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "# No diff output" {
            return false
        }
        let extracted = extractDiffPaths(from: rawDiff)
        if extracted.hasUnparseableHeader {
            return true
        }
        if extracted.paths.isEmpty {
            // Non-empty diff content without identifiable file headers: fail closed.
            return true
        }
        for candidate in extracted.paths {
            if isSensitivePathString(candidate) {
                return true
            }
            if candidate.hasPrefix("/") {
                if isSensitiveAbsoluteFilePath(candidate) { return true }
            } else if let repoRoot {
                let joined = repoRoot.appendingPathComponent(candidate).path
                if isSensitiveAbsoluteFilePath(joined) { return true }
            }
        }
        return false
    }

    private static func stripGitDiffPrefix(_ path: String) -> String {
        if path.hasPrefix("a/") || path.hasPrefix("b/") {
            return String(path.dropFirst(2))
        }
        return path
    }

    private static func parseGitDiffHeaderPair(_ rest: String) -> (String, String)? {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Handle quoted tokens (either or both sides quoted by git core.quotePath).
        if trimmed.contains("\"") {
            var tokens: [String] = []
            var idx = trimmed.startIndex
            while idx < trimmed.endIndex {
                while idx < trimmed.endIndex && trimmed[idx] == " " {
                    idx = trimmed.index(after: idx)
                }
                guard idx < trimmed.endIndex else { break }
                if trimmed[idx] == "\"" {
                    let start = idx
                    idx = trimmed.index(after: idx)
                    var escaped = false
                    var closed = false
                    while idx < trimmed.endIndex {
                        let ch = trimmed[idx]
                        if escaped {
                            escaped = false
                        } else if ch == "\\" {
                            escaped = true
                        } else if ch == "\"" {
                            idx = trimmed.index(after: idx)
                            closed = true
                            break
                        }
                        idx = trimmed.index(after: idx)
                    }
                    guard closed else { return nil }
                    tokens.append(String(trimmed[start..<idx]))
                } else {
                    let start = idx
                    while idx < trimmed.endIndex && trimmed[idx] != " " {
                        idx = trimmed.index(after: idx)
                    }
                    tokens.append(String(trimmed[start..<idx]))
                }
            }
            guard tokens.count == 2,
                  let left = decodeDiffPathToken(tokens[0]),
                  let right = decodeDiffPathToken(tokens[1]) else {
                return nil
            }
            return (stripGitDiffPrefix(left), stripGitDiffPrefix(right))
        }

        // Unquoted `a/<old> b/<new>`: find split boundaries on " b/".
        guard trimmed.hasPrefix("a/") else { return nil }
        var splitOffsets: [String.Index] = []
        var searchStart = trimmed.index(trimmed.startIndex, offsetBy: 2)
        while let range = trimmed.range(of: " b/", range: searchStart..<trimmed.endIndex) {
            splitOffsets.append(range.lowerBound)
            searchStart = range.upperBound
        }
        guard !splitOffsets.isEmpty else { return nil }
        if splitOffsets.count == 1 {
            let split = splitOffsets[0]
            let left = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<split])
            let rightStart = trimmed.index(split, offsetBy: 3)
            let right = String(trimmed[rightStart...])
            return (!left.isEmpty && !right.isEmpty) ? (left, right) : nil
        }
        // Multiple " b/" occurrences (filename contains " b/"): accept only if symmetric match exists.
        for split in splitOffsets {
            let left = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<split])
            let right = String(trimmed[trimmed.index(split, offsetBy: 3)...])
            if left == right && !left.isEmpty {
                return (left, right)
            }
        }
        return nil
    }

    private static func decodeDiffPathToken(_ token: String) -> String? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.hasPrefix("\"") else {
            return trimmed.contains("\"") ? nil : trimmed
        }
        guard trimmed.count >= 2, trimmed.hasSuffix("\"") else { return nil }
        let inner = trimmed.dropFirst().dropLast()
        var bytes: [UInt8] = []
        var idx = inner.startIndex
        while idx < inner.endIndex {
            let ch = inner[idx]
            if ch == "\\" {
                let next = inner.index(after: idx)
                guard next < inner.endIndex else { return nil }
                let esc = inner[next]
                switch esc {
                case "\\": bytes.append(0x5C); idx = inner.index(after: next)
                case "\"": bytes.append(0x22); idx = inner.index(after: next)
                case "n": bytes.append(0x0A); idx = inner.index(after: next)
                case "r": bytes.append(0x0D); idx = inner.index(after: next)
                case "t": bytes.append(0x09); idx = inner.index(after: next)
                case "0"..."7":
                    guard let end = inner.index(next, offsetBy: 3, limitedBy: inner.endIndex) else { return nil }
                    let octStr = String(inner[next..<end])
                    guard let val = UInt8(octStr, radix: 8) else { return nil }
                    bytes.append(val)
                    idx = end
                default:
                    return nil
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                idx = inner.index(after: idx)
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}
