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

enum CommitMessageStyle: String, CaseIterable, Identifiable, Sendable {
    case concise
    case detailed

    var id: String { rawValue }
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
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]
        // Update in place first so a failed write never destroys an existing saved key.
        let updateStatus = SecItemUpdate(lookup as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }
        var addQuery = lookup
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecValueData as String] = data
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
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
        static let style = "swiftflash.commitAI.style"
        static let customPrompt = "swiftflash.commitAI.customPrompt"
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

    @Published var commitStyle: CommitMessageStyle {
        didSet {
            userDefaults.set(commitStyle.rawValue, forKey: Keys.style)
        }
    }

    @Published var customPrompt: String {
        didSet {
            userDefaults.set(customPrompt, forKey: Keys.customPrompt)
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
        var didMigrateLegacy = false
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
                var normalizedLegacyURL = legacyURL
                while normalizedLegacyURL.hasSuffix("/") { normalizedLegacyURL.removeLast() }
                let matchedPreset = CommitMessageProviderPreset.allCases.first { preset in
                    var presetURL = preset.apiURL
                    while presetURL.hasSuffix("/") { presetURL.removeLast() }
                    return presetURL == normalizedLegacyURL
                }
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
                didMigrateLegacy = true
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
        self.commitStyle = userDefaults.string(forKey: Keys.style)
            .flatMap(CommitMessageStyle.init(rawValue:)) ?? .concise
        self.customPrompt = userDefaults.string(forKey: Keys.customPrompt) ?? ""
        if didMigrateLegacy {
            // `didSet` does not fire during `init`, so persist migrated state and clear legacy keys explicitly.
            userDefaults.set(initialSource.rawValue, forKey: Keys.activeSource)
            if let data = try? JSONEncoder().encode(loadedProfiles) {
                userDefaults.set(data, forKey: Keys.profiles)
            }
            userDefaults.removeObject(forKey: Keys.legacyCustomAPIURL)
            userDefaults.removeObject(forKey: Keys.legacyCustomModel)
            userDefaults.removeObject(forKey: Keys.legacyCustomAPIKeyEnvVar)
        }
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
        if activeSource == .custom && trimmedURL.isEmpty && trimmedModel.isEmpty {
            return detectedZedConfig
        }
        return nil
    }
}

enum CommitMessageGenerator {
    static let maxDiffContextChars = 12_000
    static let defaultTimeoutSeconds: TimeInterval = 25

    private static let maxZedSettingsBytes = 1_000_000
    private static let maxAPIResponseBytes = 1_000_000
    private static let negativeCacheTTL: TimeInterval = 30
    private static let keyCacheLock = NSLock()
    private nonisolated(unsafe) static var apiKeyCache: [String: String] = [:]
    private nonisolated(unsafe) static var apiKeyNegativeCache: [String: Date] = [:]
    private static let thinkClosedRegex = try! NSRegularExpression(
        pattern: #"<think\b[^>]*>[\s\S]*?</think>"#,
        options: [.caseInsensitive]
    )
    private static let thinkUnclosedRegex = try! NSRegularExpression(
        pattern: #"<think\b[^>]*>[\s\S]*$"#,
        options: [.caseInsensitive]
    )
    private static let secretBearerRegex = try! NSRegularExpression(
        pattern: #"Bearer\s+[A-Za-z0-9._\-+/=]+"#,
        options: [.caseInsensitive]
    )
    private static let secretKeyRegex = try! NSRegularExpression(
        pattern: #"\bsk-[A-Za-z0-9_\-]{8,}\b"#
    )

    static var defaultZedSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zed/settings.json")
    }

    static func clearAPIKeyCache() {
        keyCacheLock.lock()
        apiKeyCache.removeAll()
        apiKeyNegativeCache.removeAll()
        keyCacheLock.unlock()
    }

    static func loadZedConfig(from url: URL = defaultZedSettingsURL) -> CommitMessageAIConfig? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) <= maxZedSettingsBytes,
              let rawText = try? String(contentsOf: url, encoding: .utf8) else {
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
        let missingUntil = apiKeyNegativeCache[envVar]
        keyCacheLock.unlock()
        if let cached, !cached.isEmpty {
            return cached
        }
        if let missingUntil, missingUntil > Date() {
            return nil
        }

        let shellEnv = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellPath = FileManager.default.isExecutableFile(atPath: shellEnv) ? shellEnv : "/bin/zsh"
        let result = ProcessRunner.run(
            executablePath: shellPath,
            arguments: ["-lic", "printenv \(envVar)"],
            timeoutSeconds: 3
        )
        let value = (result.exitCode == 0 && !result.timedOut)
            ? (result.stdout
                .split(whereSeparator: \.isNewline)
                .last
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : ""
        guard !value.isEmpty else {
            keyCacheLock.lock()
            apiKeyNegativeCache[envVar] = Date().addingTimeInterval(negativeCacheTTL)
            keyCacheLock.unlock()
            return nil
        }

        keyCacheLock.lock()
        apiKeyCache[envVar] = value
        apiKeyNegativeCache.removeValue(forKey: envVar)
        keyCacheLock.unlock()
        return value
    }

    static func isSafeEnvVarName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let isValidStart = (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first.value == 0x5F
        guard isValidStart else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x5F
        }
    }

    static func isSensitiveUntrackedPath(_ relativePath: String) -> Bool {
        let lowerPath = relativePath.lowercased()
        let fileName = (lowerPath as NSString).lastPathComponent
        if fileName == ".env" || fileName.hasPrefix(".env.") {
            return true
        }
        if [".netrc", ".npmrc", ".pypirc", "credentials.json", "credentials.yml", "credentials.yaml", "client_secret.json", "service-account.json"].contains(fileName) {
            return true
        }
        if fileName.hasPrefix("id_rsa") || fileName.hasPrefix("id_ed25519") || fileName.hasPrefix("id_ecdsa") || fileName.hasPrefix("id_dsa") {
            return true
        }
        if fileName.hasPrefix("secrets.") || fileName.hasPrefix("secret.") {
            return true
        }
        let sensitiveExts: Set<String> = ["pem", "key", "p12", "pfx", "keystore", "jks", "kdbx", "mobileprovision"]
        let ext = (fileName as NSString).pathExtension
        if sensitiveExts.contains(ext) {
            return true
        }
        return false
    }

    static func completionsEndpointURL(from apiURL: String) -> URL? {
        var trimmed = apiURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return nil
        }
        // Reject plaintext HTTP for non-loopback endpoints so bearer tokens and diffs stay encrypted.
        if scheme == "http" {
            guard isLoopbackHost(host) else { return nil }
        } else if scheme != "https" {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if !path.hasSuffix("/chat/completions") {
            path = "\(path)/chat/completions"
        }
        components.path = path
        trimmed = ""
        _ = trimmed
        return components.url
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
                let resolvedRepoRoot = repoDir.resolvingSymlinksInPath().standardizedFileURL.path
                var snippets: [String] = []
                for relPath in untrackedPaths {
                    if isSensitiveUntrackedPath(relPath) {
                        continue
                    }
                    let fileURL = repoDir.appendingPathComponent(relPath).standardizedFileURL
                    // Reject symlinks and paths escaping the repository root so secrets cannot be exfiltrated.
                    let linkValues = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                    guard linkValues?.isSymbolicLink != true,
                          linkValues?.isRegularFile == true,
                          let fileSize = linkValues?.fileSize,
                          fileSize > 0, fileSize <= 256 * 1024 else {
                        continue
                    }
                    let resolvedFilePath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                    guard resolvedFilePath.hasPrefix(resolvedRepoRoot + "/") else {
                        continue
                    }
                    guard let data = try? Data(contentsOf: fileURL),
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
        var currentLength = 0
        let marker = "\n... (diff truncated)"
        let budget = max(0, maxChars - marker.count)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineLength = line.count
            let addedLength = result.isEmpty ? lineLength : (1 + lineLength)
            if currentLength + addedLength > budget {
                if result.isEmpty && budget > 0 {
                    result.append(contentsOf: line.prefix(budget))
                }
                break
            }
            if !result.isEmpty {
                result.append("\n")
            }
            result.append(contentsOf: line)
            currentLength += addedLength
        }
        return result + marker
    }

    private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let originalURL = task.originalRequest?.url,
                  let targetURL = request.url,
                  originalURL.scheme?.lowercased() == targetURL.scheme?.lowercased(),
                  originalURL.host?.lowercased() == targetURL.host?.lowercased(),
                  originalURL.port == targetURL.port else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    static func defaultSystemPrompt(
        for style: CommitMessageStyle,
        preferredLocale: String
    ) -> String {
        let fallbackLanguage = preferredLocale.lowercased().hasPrefix("zh") ? "Simplified Chinese" : "English"
        switch style {
        case .concise:
            return """
            You write ultra-concise git commit subjects following Conventional Commits (e.g. feat:, fix:, refactor:, chore:, docs:, style:, test:).
            Match the language style of the repository's recent commit subjects; if none exist, write in \(fallbackLanguage).
            Output a single line only: no body, no bullet points, no file lists, and no trailing period.
            Aim for under 50 characters in English (or ~24 Chinese characters); summarize the main intent, not implementation details.
            Output only the commit message text with no Markdown code fences, surrounding quotes, or extra commentary.
            """
        case .detailed:
            return """
            You write concise, accurate git commit messages following Conventional Commits (e.g. feat:, fix:, refactor:, chore:, docs:, style:, test:).
            Match the language style of the repository's recent commit subjects; if none exist, write in \(fallbackLanguage).
            Keep the subject line under 72 characters. For multi-part changes, add a blank line followed by 2-4 brief bullet points.
            Output only the commit message text with no Markdown code fences, surrounding quotes, or extra commentary.
            """
        }
    }

    static func resolveSystemPrompt(
        style: CommitMessageStyle,
        customPrompt: String,
        preferredLocale: String
    ) -> String {
        let trimmed = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return defaultSystemPrompt(for: style, preferredLocale: preferredLocale)
    }

    static func generate(
        config: CommitMessageAIConfig,
        diffContext: String,
        preferredLocale: String,
        style: CommitMessageStyle = .concise,
        customPrompt: String = ""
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
        let redirectDelegate = SameOriginRedirectDelegate()
        let session = URLSession(configuration: sessionConfig, delegate: redirectDelegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = defaultTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = resolveAPIKey(config: config), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let systemPrompt = resolveSystemPrompt(
            style: style,
            customPrompt: customPrompt,
            preferredLocale: preferredLocale
        )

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

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }
        if http.expectedContentLength > Int64(maxAPIResponseBytes) {
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }
        var data = Data()
        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            data.append(byte)
            if data.count > maxAPIResponseBytes {
                throw CommitMessageGeneratorError.invalidHTTPResponse
            }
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

        // Remove closed and truncated <think>...</think> blocks emitted by reasoning models.
        let closedRange = NSRange(text.startIndex..., in: text)
        text = thinkClosedRegex.stringByReplacingMatches(in: text, range: closedRange, withTemplate: "")
        let unclosedRange = NSRange(text.startIndex..., in: text)
        text = thinkUnclosedRegex.stringByReplacingMatches(in: text, range: unclosedRange, withTemplate: "")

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

    static func redactSecrets(in message: String) -> String {
        var redacted = message
        let bearerRange = NSRange(redacted.startIndex..., in: redacted)
        redacted = secretBearerRegex.stringByReplacingMatches(in: redacted, range: bearerRange, withTemplate: "Bearer [REDACTED]")
        let keyRange = NSRange(redacted.startIndex..., in: redacted)
        redacted = secretKeyRegex.stringByReplacingMatches(in: redacted, range: keyRange, withTemplate: "[REDACTED]")
        return redacted
    }

    private static func extractAPIErrorMessage(from data: Data) -> String {
        let raw: String
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let errorObj = json["error"] as? [String: Any],
           let message = errorObj["message"] as? String {
            raw = message
        } else if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let message = json["message"] as? String {
            raw = message
        } else {
            raw = String(data: data.prefix(160), encoding: .utf8) ?? ""
        }
        return redactSecrets(in: raw)
    }
}
