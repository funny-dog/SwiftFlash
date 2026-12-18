import Combine
import Foundation
import Security

// MARK: - AI Commit Message Configuration & Generator

struct CommitMessageAIConfig: Equatable, Sendable {
    let sourceLabel: String
    let providerName: String
    let apiURL: String
    let model: String
    let apiKeyEnvVar: String
}

enum CommitMessageProviderPreset: String, CaseIterable, Identifiable, Sendable {
    case openAI
    case deepSeek
    case openRouter
    case ollama

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .deepSeek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .ollama: return "Ollama"
        }
    }

    var apiURL: String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .deepSeek: return "https://api.deepseek.com/v1"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .openAI: return "gpt-4o-mini"
        case .deepSeek: return "deepseek-chat"
        case .openRouter: return "openai/gpt-4o-mini"
        case .ollama: return "qwen2.5-coder:7b"
        }
    }

    var defaultEnvVar: String {
        switch self {
        case .openAI: return "OPENAI_API_KEY"
        case .deepSeek: return "DEEPSEEK_API_KEY"
        case .openRouter: return "OPENROUTER_API_KEY"
        case .ollama: return ""
        }
    }
}

enum CommitMessageSourceMode: String, CaseIterable, Identifiable, Sendable {
    case openAI
    case deepSeek
    case openRouter
    case ollama
    case custom

    var id: String { rawValue }

    var preset: CommitMessageProviderPreset? {
        switch self {
        case .openAI: return .openAI
        case .deepSeek: return .deepSeek
        case .openRouter: return .openRouter
        case .ollama: return .ollama
        case .custom: return nil
        }
    }

    var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .deepSeek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .ollama: return "Ollama"
        case .custom: return "Custom"
        }
    }

    var keychainAccount: String {
        "api-key.\(rawValue)"
    }
}

struct CommitMessageProfile: Codable, Equatable, Sendable {
    var apiURL: String
    var model: String
    var apiKeyEnvVar: String

    static let empty = CommitMessageProfile(apiURL: "", model: "", apiKeyEnvVar: "")
}

enum CommitMessageKeychain {
    static let service = "dev.swiftflash.ide.commitAI"
    static let legacyAccount = "custom-api-key"

    @discardableResult
    static func saveAPIKey(_ key: String, account: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return deleteAPIKey(account: account)
        }
        deleteAPIKey(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func loadAPIKey(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    @discardableResult
    static func deleteAPIKey(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

enum CommitMessageGeneratorError: LocalizedError, Sendable {
    case invalidEndpointURL
    case invalidHTTPResponse
    case httpError(statusCode: Int, message: String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .invalidEndpointURL:
            return "Invalid API URL"
        case .invalidHTTPResponse:
            return "Invalid HTTP response"
        case .httpError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "HTTP \(statusCode)"
            }
            return "HTTP \(statusCode): \(String(trimmed.prefix(80)))"
        case .emptyResponse:
            return "Empty response"
        }
    }
}

@MainActor
final class CommitMessageSettingsStore: ObservableObject {
    static let shared = CommitMessageSettingsStore()

    private enum Keys {
        static let activeSource = "swiftflash.commitAI.activeSource"
        static let profiles = "swiftflash.commitAI.profiles"
        // Legacy flat keys migrated once into `profiles`.
        static let legacyCustomAPIURL = "swiftflash.commitAI.customAPIURL"
        static let legacyCustomModel = "swiftflash.commitAI.customModel"
        static let legacyCustomAPIKeyEnvVar = "swiftflash.commitAI.customAPIKeyEnvVar"
    }

    private let userDefaults: UserDefaults
    private let usesSystemKeychain: Bool

    @Published private(set) var activeSource: CommitMessageSourceMode {
        didSet {
            userDefaults.set(activeSource.rawValue, forKey: Keys.activeSource)
        }
    }

    @Published private var profiles: [String: CommitMessageProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(profiles) {
                userDefaults.set(data, forKey: Keys.profiles)
            }
        }
    }

    @Published private(set) var detectedZedConfig: CommitMessageAIConfig?
    @Published private(set) var hasStoredAPIKey: Bool

    init(
        userDefaults: UserDefaults = .standard,
        usesSystemKeychain: Bool = true,
        detectedZedConfig: CommitMessageAIConfig? = nil
    ) {
        self.userDefaults = userDefaults
        self.usesSystemKeychain = usesSystemKeychain
        let loadedZed = detectedZedConfig ?? (usesSystemKeychain ? CommitMessageGenerator.loadZedConfig() : nil)
        self.detectedZedConfig = loadedZed

        var loadedProfiles: [String: CommitMessageProfile] = [:]
        if let data = userDefaults.data(forKey: Keys.profiles),
           let decoded = try? JSONDecoder().decode([String: CommitMessageProfile].self, from: data) {
            loadedProfiles = decoded
        }

        var initialSource: CommitMessageSourceMode
        if let rawSource = userDefaults.string(forKey: Keys.activeSource) {
            if rawSource == "zed" {
                initialSource = .custom
            } else if let parsed = CommitMessageSourceMode(rawValue: rawSource) {
                initialSource = parsed
            } else {
                initialSource = .custom
            }
        } else {
            // Migrate legacy flat custom settings once without losing user data.
            let legacyURL = userDefaults.string(forKey: Keys.legacyCustomAPIURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let legacyModel = userDefaults.string(forKey: Keys.legacyCustomModel)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let legacyEnv = userDefaults.string(forKey: Keys.legacyCustomAPIKeyEnvVar)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !legacyURL.isEmpty || !legacyModel.isEmpty || !legacyEnv.isEmpty {
                let matchedPreset = CommitMessageProviderPreset.allCases.first { $0.apiURL == legacyURL }
                let target: CommitMessageSourceMode
                switch matchedPreset {
                case .openAI: target = .openAI
                case .deepSeek: target = .deepSeek
                case .openRouter: target = .openRouter
                case .ollama: target = .ollama
                case nil: target = .custom
                }
                if loadedProfiles[target.rawValue] == nil {
                    loadedProfiles[target.rawValue] = CommitMessageProfile(
                        apiURL: legacyURL,
                        model: legacyModel,
                        apiKeyEnvVar: legacyEnv
                    )
                }
                initialSource = target
                if usesSystemKeychain,
                   let legacyKey = CommitMessageKeychain.loadAPIKey(account: CommitMessageKeychain.legacyAccount),
                   CommitMessageKeychain.loadAPIKey(account: target.keychainAccount) == nil {
                    if CommitMessageKeychain.saveAPIKey(legacyKey, account: target.keychainAccount) {
                        CommitMessageKeychain.deleteAPIKey(account: CommitMessageKeychain.legacyAccount)
                    }
                }
            } else {
                initialSource = .custom
            }
        }

        self.profiles = loadedProfiles
        self.activeSource = initialSource
        self.hasStoredAPIKey = usesSystemKeychain
            ? CommitMessageKeychain.loadAPIKey(account: initialSource.keychainAccount) != nil
            : false
    }

    var activeProfile: CommitMessageProfile {
        if let saved = profiles[activeSource.rawValue] {
            return saved
        }
        if let preset = activeSource.preset {
            return CommitMessageProfile(
                apiURL: preset.apiURL,
                model: preset.defaultModel,
                apiKeyEnvVar: preset.defaultEnvVar
            )
        }
        return .empty
    }

    var activeAPIURL: String {
        get { activeProfile.apiURL }
        set { updateActiveProfile { $0.apiURL = newValue } }
    }

    var activeModel: String {
        get { activeProfile.model }
        set { updateActiveProfile { $0.model = newValue } }
    }

    var activeAPIKeyEnvVar: String {
        get { activeProfile.apiKeyEnvVar }
        set { updateActiveProfile { $0.apiKeyEnvVar = newValue } }
    }

    private func updateActiveProfile(_ mutate: (inout CommitMessageProfile) -> Void) {
        var profile = activeProfile
        mutate(&profile)
        profiles[activeSource.rawValue] = profile
    }

    /// Switches active source without overwriting any previously saved profile or Keychain key.
    func selectSource(_ mode: CommitMessageSourceMode) {
        if profiles[mode.rawValue] == nil, let preset = mode.preset {
            profiles[mode.rawValue] = CommitMessageProfile(
                apiURL: preset.apiURL,
                model: preset.defaultModel,
                apiKeyEnvVar: preset.defaultEnvVar
            )
        }
        activeSource = mode
        refreshStoredAPIKeyStatus()
    }

    func resetActivePresetToDefault() {
        guard let preset = activeSource.preset else { return }
        profiles[activeSource.rawValue] = CommitMessageProfile(
            apiURL: preset.apiURL,
            model: preset.defaultModel,
            apiKeyEnvVar: preset.defaultEnvVar
        )
    }

    func clearActiveSource() {
        profiles.removeValue(forKey: activeSource.rawValue)
        if usesSystemKeychain {
            CommitMessageKeychain.deleteAPIKey(account: activeSource.keychainAccount)
        }
        hasStoredAPIKey = false
    }

    @discardableResult
    func saveActiveAPIKey(_ key: String) -> Bool {
        guard usesSystemKeychain else { return false }
        let ok = CommitMessageKeychain.saveAPIKey(key, account: activeSource.keychainAccount)
        refreshStoredAPIKeyStatus()
        return ok
    }

    func deleteActiveAPIKey() {
        guard usesSystemKeychain else { return }
        CommitMessageKeychain.deleteAPIKey(account: activeSource.keychainAccount)
        hasStoredAPIKey = false
    }

    func reloadZedConfig() {
        CommitMessageGenerator.clearAPIKeyCache()
        detectedZedConfig = CommitMessageGenerator.loadZedConfig()
        refreshStoredAPIKeyStatus()
    }

    private func refreshStoredAPIKeyStatus() {
        hasStoredAPIKey = usesSystemKeychain
            ? CommitMessageKeychain.loadAPIKey(account: activeSource.keychainAccount) != nil
            : false
    }

    func resolvedConfig() -> CommitMessageAIConfig? {
        let profile = activeProfile
        let trimmedURL = profile.apiURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty && !trimmedModel.isEmpty {
            let trimmedEnv = profile.apiKeyEnvVar.trimmingCharacters(in: .whitespacesAndNewlines)
            return CommitMessageAIConfig(
                sourceLabel: activeSource.displayName,
                providerName: "custom:\(activeSource.rawValue)",
                apiURL: trimmedURL,
                model: trimmedModel,
                apiKeyEnvVar: trimmedEnv
            )
        }
        if activeSource == .custom {
            return detectedZedConfig
        }
        return nil
    }
}

enum CommitMessageGenerator {
    static let maxDiffContextChars = 12_000
    static let defaultTimeoutSeconds: TimeInterval = 25

    private static let keyCacheLock = NSLock()
    private nonisolated(unsafe) static var apiKeyCache: [String: String] = [:]

    static var defaultZedSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zed/settings.json")
    }

    static func clearAPIKeyCache() {
        keyCacheLock.lock()
        apiKeyCache.removeAll()
        keyCacheLock.unlock()
    }

    static func loadZedConfig(from url: URL = defaultZedSettingsURL) -> CommitMessageAIConfig? {
        guard let rawText = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return parseZedConfig(from: rawText)
    }

    static func parseZedConfig(from rawText: String) -> CommitMessageAIConfig? {
        let cleaned = stripJSONCCommentsAndTrailingCommas(rawText)
        guard let data = cleaned.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        guard let agent = root["agent"] as? [String: Any],
              let commitModel = agent["commit_message_model"] as? [String: Any] else {
            return nil
        }

        let rawProvider = (commitModel["provider"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawProvider.isEmpty else { return nil }

        let explicitModel = (commitModel["model"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let languageModels = root["language_models"] as? [String: Any]
        let openaiCompatible = languageModels?["openai_compatible"] as? [String: Any]

        var matchedProviderKey = rawProvider
        var providerConfig: [String: Any]?
        if let openaiCompatible {
            if let exact = openaiCompatible[rawProvider] as? [String: Any] {
                providerConfig = exact
            } else {
                let lower = rawProvider.lowercased()
                if let pair = openaiCompatible.first(where: { $0.key.lowercased() == lower }),
                   let dict = pair.value as? [String: Any] {
                    matchedProviderKey = pair.key
                    providerConfig = dict
                }
            }
        }

        var apiURL = (providerConfig?["api_url"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var model = explicitModel

        if model.isEmpty,
           let availableModels = providerConfig?["available_models"] as? [[String: Any]] {
            model = (availableModels.first?["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        if apiURL.isEmpty && rawProvider.lowercased() == "deepseek" {
            apiURL = "https://api.deepseek.com/v1"
        }

        guard !apiURL.isEmpty, !model.isEmpty else {
            return nil
        }

        return CommitMessageAIConfig(
            sourceLabel: "Custom (\(matchedProviderKey))",
            providerName: matchedProviderKey,
            apiURL: apiURL,
            model: model,
            apiKeyEnvVar: defaultAPIKeyEnvVar(for: matchedProviderKey)
        )
    }

    /// Derives a standard environment variable name for a provider,
    /// e.g. `"local-proxy"` -> `"LOCAL_PROXY_API_KEY"`, `"openai"` -> `"OPENAI_API_KEY"`.
    static func defaultAPIKeyEnvVar(for provider: String) -> String {
        var result = ""
        var lastWasUnderscore = false
        for scalar in provider.unicodeScalars {
            let isASCIIAlphaNum = (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
            if isASCIIAlphaNum {
                result.append(String(scalar).uppercased())
                lastWasUnderscore = false
            } else if !lastWasUnderscore && !result.isEmpty {
                result.append("_")
                lastWasUnderscore = true
            }
        }
        while result.hasSuffix("_") {
            result.removeLast()
        }
        if result.isEmpty {
            return "OPENAI_API_KEY"
        }
        return "\(result)_API_KEY"
    }

    /// Strips `//` line comments, `/* */` block comments, and trailing commas outside string literals.
    static func stripJSONCCommentsAndTrailingCommas(_ text: String) -> String {
        let chars = Array(text)
        let count = chars.count
        var withoutComments = String()
        withoutComments.reserveCapacity(count)

        var i = 0
        var inString = false
        var isEscaped = false

        while i < count {
            let ch = chars[i]
            if inString {
                withoutComments.append(ch)
                if isEscaped {
                    isEscaped = false
                } else if ch == "\\" {
                    isEscaped = true
                } else if ch == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if ch == "\"" {
                inString = true
                withoutComments.append(ch)
                i += 1
                continue
            }

            if ch == "/" && i + 1 < count {
                let next = chars[i + 1]
                if next == "/" {
                    i += 2
                    while i < count && chars[i] != "\n" {
                        i += 1
                    }
                    continue
                }
                if next == "*" {
                    i += 2
                    while i + 1 < count && !(chars[i] == "*" && chars[i + 1] == "/") {
                        if chars[i] == "\n" {
                            withoutComments.append("\n")
                        }
                        i += 1
                    }
                    i = min(count, i + 2)
                    continue
                }
            }

            withoutComments.append(ch)
            i += 1
        }

        // Remove trailing commas immediately before '}' or ']' (outside string literals).
        let strippedChars = Array(withoutComments)
        let sCount = strippedChars.count
        var output = String()
        output.reserveCapacity(sCount)

        i = 0
        inString = false
        isEscaped = false

        while i < sCount {
            let ch = strippedChars[i]
            if inString {
                output.append(ch)
                if isEscaped {
                    isEscaped = false
                } else if ch == "\\" {
                    isEscaped = true
                } else if ch == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if ch == "\"" {
                inString = true
                output.append(ch)
                i += 1
                continue
            }

            if ch == "," {
                var j = i + 1
                while j < sCount && strippedChars[j].isWhitespace {
                    j += 1
                }
                if j < sCount && (strippedChars[j] == "}" || strippedChars[j] == "]") {
                    i += 1
                    continue
                }
            }

            output.append(ch)
            i += 1
        }

        return output
    }

    static func resolveAPIKey(config: CommitMessageAIConfig) -> String? {
        if config.providerName.hasPrefix("custom:") {
            let rawSource = String(config.providerName.dropFirst("custom:".count))
            if let source = CommitMessageSourceMode(rawValue: rawSource),
               let stored = CommitMessageKeychain.loadAPIKey(account: source.keychainAccount),
               !stored.isEmpty {
                return stored
            }
        }

        let envVar = config.apiKeyEnvVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeEnvVarName(envVar) else { return nil }

        if let direct = ProcessInfo.processInfo.environment[envVar]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !direct.isEmpty {
            return direct
        }

        keyCacheLock.lock()
        let cached = apiKeyCache[envVar]
        keyCacheLock.unlock()
        if let cached, !cached.isEmpty {
            return cached
        }

        let shellEnv = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellPath = FileManager.default.isExecutableFile(atPath: shellEnv) ? shellEnv : "/bin/zsh"
        let result = ProcessRunner.run(
            executablePath: shellPath,
            arguments: ["-lic", "printenv \(envVar)"],
            timeoutSeconds: 3
        )
        guard result.exitCode == 0, !result.timedOut else {
            return nil
        }
        let value = result.stdout
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else { return nil }

        keyCacheLock.lock()
        apiKeyCache[envVar] = value
        keyCacheLock.unlock()
        return value
    }

    static func isSafeEnvVarName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x5F
        }
    }

    static func completionsEndpointURL(from apiURL: String) -> URL? {
        var trimmed = apiURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }
        let endpoint = trimmed.hasSuffix("/chat/completions") ? trimmed : "\(trimmed)/chat/completions"
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    static func isLoopbackHost(_ host: String?) -> Bool {
        guard let normalized = host?.lowercased() else { return false }
        return normalized == "127.0.0.1"
            || normalized == "localhost"
            || normalized == "::1"
            || normalized == "[::1]"
    }

    static func collectDiffContext(
        in repoDir: URL,
        stagedOnly: Bool,
        maxChars: Int = maxDiffContextChars
    ) -> String {
        var sections: [String] = []

        let statusRes = GitService.runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "status", "--short"],
            in: repoDir,
            timeoutSeconds: 8
        )
        if statusRes.exitCode == 0 {
            let statusLines = statusRes.stdout
                .split(separator: "\n", omittingEmptySubsequences: true)
                .prefix(60)
                .joined(separator: "\n")
            if !statusLines.isEmpty {
                sections.append("Git status:\n\(statusLines)")
            }
        }

        let logRes = GitService.runGit(
            ["--no-optional-locks", "log", "-n", "5", "--pretty=format:%s"],
            in: repoDir,
            timeoutSeconds: 8
        )
        if logRes.exitCode == 0 {
            let recent = logRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !recent.isEmpty {
                sections.append("Recent commit subjects:\n\(recent)")
            }
        }

        let diffArgsPrefix = stagedOnly ? ["diff", "--cached"] : ["diff"]
        let statRes = GitService.runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false"] + diffArgsPrefix + ["--stat"],
            in: repoDir,
            timeoutSeconds: 10
        )
        if statRes.exitCode == 0 {
            let stat = statRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stat.isEmpty {
                sections.append("Diff stat:\n\(stat)")
            }
        }

        let patchRes = GitService.runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false"] + diffArgsPrefix + ["--unified=2"],
            in: repoDir,
            maxStdoutBytes: 256 * 1024,
            timeoutSeconds: 12
        )
        if patchRes.exitCode == 0 {
            let patch = patchRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !patch.isEmpty {
                sections.append("Diff patch:\n\(patch)")
            }
        }

        if !stagedOnly {
            let untrackedRes = GitService.runGit(
                ["--no-optional-locks", "-c", "core.quotepath=false", "ls-files", "--others", "--exclude-standard"],
                in: repoDir,
                timeoutSeconds: 8
            )
            if untrackedRes.exitCode == 0 {
                let untrackedPaths = untrackedRes.stdout
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .prefix(5)
                    .map(String.init)
                var snippets: [String] = []
                for relPath in untrackedPaths {
                    let fileURL = repoDir.appendingPathComponent(relPath)
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                          let fileSize = attrs[.size] as? Int,
                          fileSize > 0, fileSize <= 256 * 1024,
                          let data = try? Data(contentsOf: fileURL),
                          !data.contains(0),
                          let content = String(data: data, encoding: .utf8) else {
                        continue
                    }
                    let preview = content
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .prefix(40)
                        .joined(separator: "\n")
                    snippets.append("--- /dev/null\n+++ b/\(relPath)\n\(preview)")
                }
                if !snippets.isEmpty {
                    sections.append("Untracked file excerpts:\n\(snippets.joined(separator: "\n\n"))")
                }
            }
        }

        let combined = sections.joined(separator: "\n\n")
        return truncateByLines(combined, maxChars: maxChars)
    }

    static func truncateByLines(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        var result = ""
        let marker = "\n... (diff truncated)"
        let budget = max(0, maxChars - marker.count)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let candidateLength = result.isEmpty ? line.count : result.count + 1 + line.count
            if candidateLength > budget {
                break
            }
            if !result.isEmpty {
                result.append("\n")
            }
            result.append(contentsOf: line)
        }
        return result + marker
    }

    static func generate(
        config: CommitMessageAIConfig,
        diffContext: String,
        preferredLocale: String
    ) async throws -> String {
        guard let endpointURL = completionsEndpointURL(from: config.apiURL) else {
            throw CommitMessageGeneratorError.invalidEndpointURL
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = defaultTimeoutSeconds
        sessionConfig.timeoutIntervalForResource = defaultTimeoutSeconds
        if isLoopbackHost(endpointURL.host) {
            sessionConfig.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = defaultTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let fallbackLanguage = preferredLocale.lowercased().hasPrefix("zh") ? "Simplified Chinese" : "English"
        let systemPrompt = """
        You write concise, accurate git commit messages following Conventional Commits (e.g. feat:, fix:, refactor:, chore:, docs:, style:, test:).
        Match the language style of the repository's recent commit subjects; if none exist, write in \(fallbackLanguage).
        Keep the subject line under 72 characters. For multi-part changes, add a blank line followed by 2-4 brief bullet points.
        Output only the commit message text with no Markdown code fences, surrounding quotes, or extra commentary.
        """

        let body: [String: Any] = [
            "model": config.model,
            "temperature": 0.2,
            "max_tokens": 384,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": "Generate a git commit message for the following changes:\n\n\(diffContext)"]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let errMessage = extractAPIErrorMessage(from: data)
            throw CommitMessageGeneratorError.httpError(statusCode: http.statusCode, message: errMessage)
        }

        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let rawContent = message["content"] as? String else {
            throw CommitMessageGeneratorError.emptyResponse
        }

        let sanitized = sanitizeGeneratedMessage(rawContent)
        guard !sanitized.isEmpty else {
            throw CommitMessageGeneratorError.emptyResponse
        }
        return sanitized
    }

    static func sanitizeGeneratedMessage(_ raw: String) -> String {
        var text = raw

        // Remove <think>...</think> blocks emitted by reasoning models.
        if let thinkRegex = try? NSRegularExpression(
            pattern: #"<think\b[^>]*>[\s\S]*?</think>"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(text.startIndex..., in: text)
            text = thinkRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        }

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip wrapping triple-backtick code fences if present.
        if text.hasPrefix("```") && text.hasSuffix("```") {
            var lines = text.components(separatedBy: .newlines)
            if lines.count >= 2 {
                lines.removeFirst()
                if lines.last?.trimmingCharacters(in: .whitespacesAndNewlines) == "```" {
                    lines.removeLast()
                }
                text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip matching outer quotes.
        if text.count >= 2 {
            if (text.hasPrefix("\"") && text.hasSuffix("\""))
                || (text.hasPrefix("'") && text.hasSuffix("'")) {
                text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return text
    }

    private static func extractAPIErrorMessage(from data: Data) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String {
                return message
            }
            if let message = json["message"] as? String {
                return message
            }
        }
        return String(data: data.prefix(160), encoding: .utf8) ?? ""
    }
}
