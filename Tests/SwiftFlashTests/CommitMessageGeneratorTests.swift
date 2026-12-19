import Foundation
import XCTest
@testable import SwiftFlash

final class CommitMessageGeneratorTests: XCTestCase {

    func testParseZedConfigPreservesURLDoubleSlashesAndStripsJSONC() {
        let jsonc = """
        {
          // line comment before language_models
          "language_models": {
            "openai_compatible": {
              "local-proxy": {
                "api_url": "http://127.0.0.1:11434/v1", // inline comment
                "available_models": [
                  {
                    "name": "example-model",
                    "display_name": "Example Model",
                  },
                ],
              },
            },
          },
          /* block comment
             spanning multiple lines */
          "agent": {
            "commit_message_model": {
              "provider": "local-proxy",
              "model": "example-model",
            },
          },
        }
        """

        let config = CommitMessageGenerator.parseZedConfig(from: jsonc)
        XCTAssertEqual(
            config,
            CommitMessageAIConfig(
                sourceLabel: "Custom (local-proxy)",
                providerName: "local-proxy",
                apiURL: "http://127.0.0.1:11434/v1",
                model: "example-model",
                apiKeyEnvVar: "LOCAL_PROXY_API_KEY"
            )
        )
    }

    func testParseZedConfigFallsBackToFirstAvailableModelAndDeepSeekDefaultURL() {
        let jsonWithFirstModel = """
        {
          "language_models": {
            "openai_compatible": {
              "my-provider": {
                "api_url": "https://example.com/v1",
                "available_models": [{ "name": "example-chat" }]
              }
            }
          },
          "agent": {
            "commit_message_model": {
              "provider": "my-provider"
            }
          }
        }
        """
        let parsed = CommitMessageGenerator.parseZedConfig(from: jsonWithFirstModel)
        XCTAssertEqual(parsed?.model, "example-chat")
        XCTAssertEqual(parsed?.apiKeyEnvVar, "MY_PROVIDER_API_KEY")

        let deepseekOnly = """
        {
          "agent": {
            "commit_message_model": {
              "provider": "deepseek",
              "model": "deepseek-chat"
            }
          }
        }
        """
        let parsedDeepSeek = CommitMessageGenerator.parseZedConfig(from: deepseekOnly)
        XCTAssertEqual(parsedDeepSeek?.apiURL, "https://api.deepseek.com/v1")
        XCTAssertEqual(parsedDeepSeek?.apiKeyEnvVar, "DEEPSEEK_API_KEY")
    }

    func testDefaultAPIKeyEnvVarAndSafeNameValidation() {
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "local-proxy"), "LOCAL_PROXY_API_KEY")
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "deepseek"), "DEEPSEEK_API_KEY")
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "my--openai.compat "), "MY_OPENAI_COMPAT_API_KEY")
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "---"), "OPENAI_API_KEY")
        XCTAssertTrue(CommitMessageGenerator.isSafeEnvVarName("LOCAL_PROXY_API_KEY"))
        XCTAssertFalse(CommitMessageGenerator.isSafeEnvVarName("FOO;rm -rf /"))
        XCTAssertFalse(CommitMessageGenerator.isSafeEnvVarName(""))
    }

    func testProviderPresetsHaveValidEndpointsAndNoEmbeddedSecrets() {
        for preset in CommitMessageProviderPreset.allCases {
            XCTAssertNotNil(CommitMessageGenerator.completionsEndpointURL(from: preset.apiURL))
            XCTAssertFalse(preset.defaultModel.isEmpty)
        }
        XCTAssertTrue(CommitMessageProviderPreset.ollama.defaultEnvVar.isEmpty)
        XCTAssertTrue(CommitMessageGenerator.isLoopbackHost(
            CommitMessageGenerator.completionsEndpointURL(from: CommitMessageProviderPreset.ollama.apiURL)?.host
        ))
    }

    func testEndpointURLAndLoopbackDetection() {
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "http://127.0.0.1:11434/v1/")?.absoluteString,
            "http://127.0.0.1:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "https://api.openai.com/v1/chat/completions")?.absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertNil(CommitMessageGenerator.completionsEndpointURL(from: "ftp://example.com/v1"))
        XCTAssertTrue(CommitMessageGenerator.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(CommitMessageGenerator.isLoopbackHost("localhost"))
        XCTAssertFalse(CommitMessageGenerator.isLoopbackHost("api.openai.com"))
    }

    func testSanitizeGeneratedMessageStripsThinkAndCodeFences() {
        let rawWithThink = "<think>analyze diff carefully\nline 2</think>\n```text\nfeat: add commit message generator\n\n- Parse local settings.json\n```"
        XCTAssertEqual(
            CommitMessageGenerator.sanitizeGeneratedMessage(rawWithThink),
            "feat: add commit message generator\n\n- Parse local settings.json"
        )

        let rawQuoted = "\"fix: preserve URL slashes in JSONC parser\""
        XCTAssertEqual(
            CommitMessageGenerator.sanitizeGeneratedMessage(rawQuoted),
            "fix: preserve URL slashes in JSONC parser"
        )
    }

    func testTruncateByLinesRespectsBudget() {
        let longText = (1...100).map { "line \($0): some diff content" }.joined(separator: "\n")
        let truncated = CommitMessageGenerator.truncateByLines(longText, maxChars: 200)
        XCTAssertTrue(truncated.count <= 200)
        XCTAssertTrue(truncated.hasSuffix("... (diff truncated)"))
    }

    @MainActor
    func testSwitchingSourcesPreservesEachProfileAndMigratesLegacyKeys() {
        let suite = "dev.swiftflash.tests.commitai.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // Seed legacy flat custom settings.
        defaults.set("https://example.com/v1", forKey: "swiftflash.commitAI.customAPIURL")
        defaults.set("legacy-model", forKey: "swiftflash.commitAI.customModel")
        defaults.set("LEGACY_API_KEY", forKey: "swiftflash.commitAI.customAPIKeyEnvVar")

        let localDetected = CommitMessageAIConfig(
            sourceLabel: "Custom (example)",
            providerName: "example",
            apiURL: "http://127.0.0.1:11434/v1",
            model: "local-model",
            apiKeyEnvVar: "EXAMPLE_API_KEY"
        )
        let store = CommitMessageSettingsStore(
            userDefaults: defaults,
            usesSystemKeychain: false,
            detectedZedConfig: localDetected
        )

        // Legacy values migrated cleanly into `.custom`.
        XCTAssertEqual(store.activeSource, .custom)
        XCTAssertEqual(store.activeAPIURL, "https://example.com/v1")
        XCTAssertEqual(store.activeModel, "legacy-model")

        // Customize DeepSeek & OpenAI, clear custom to verify fallback to auto-detected config.
        store.selectSource(.deepSeek)
        store.activeModel = "deepseek-reasoner"

        store.selectSource(.openAI)
        store.activeModel = "gpt-4.1-mini"

        store.selectSource(.custom)
        XCTAssertEqual(store.activeAPIURL, "https://example.com/v1")
        XCTAssertEqual(store.activeModel, "legacy-model")
        XCTAssertEqual(store.activeAPIKeyEnvVar, "LEGACY_API_KEY")

        store.clearActiveSource()
        XCTAssertEqual(store.resolvedConfig(), localDetected)

        store.selectSource(.deepSeek)
        XCTAssertEqual(store.activeModel, "deepseek-reasoner")
        XCTAssertEqual(store.activeAPIURL, "https://api.deepseek.com/v1")

        store.selectSource(.openAI)
        XCTAssertEqual(store.activeModel, "gpt-4.1-mini")

        // Legacy "zed" activeSource value migrates smoothly to `.custom`.
        defaults.set("zed", forKey: "swiftflash.commitAI.activeSource")
        let migratedFromLegacySource = CommitMessageSettingsStore(
            userDefaults: defaults,
            usesSystemKeychain: false,
            detectedZedConfig: localDetected
        )
        XCTAssertEqual(migratedFromLegacySource.activeSource, .custom)
        XCTAssertEqual(migratedFromLegacySource.resolvedConfig(), localDetected)

        // Legacy theme raw names still resolve cleanly.
        XCTAssertEqual(ThemeID.fromPersistedValue("Zed One Dark"), .zedOneDark)
        XCTAssertEqual(ThemeID.fromPersistedValue("One Dark"), .zedOneDark)
        XCTAssertEqual(ThemeID.fromPersistedValue("Zed Gruvbox Light"), .zedGruvboxLight)
        XCTAssertEqual(ThemeID.fromPersistedValue("Zed One Light"), .zedOneLight)
    }

    func testSecurityAndSanitizationHardening() {
        // Untracked sensitive files are skipped before LLM upload.
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath(".env"))
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath("config/.env.production"))
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath("certs/server.key"))
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath("certs/fullchain.pem"))
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath("credentials.json"))
        XCTAssertTrue(CommitMessageGenerator.isSensitiveUntrackedPath("ssh/id_ed25519"))
        XCTAssertFalse(CommitMessageGenerator.isSensitiveUntrackedPath("Sources/App.swift"))
        XCTAssertFalse(CommitMessageGenerator.isSensitiveUntrackedPath("README.md"))

        // Endpoint URL enforces HTTPS on non-loopback hosts and preserves query parameters.
        XCTAssertNil(CommitMessageGenerator.completionsEndpointURL(from: "http://api.example.com/v1"))
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "http://127.0.0.1:11434/v1")?.absoluteString,
            "http://127.0.0.1:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "https://api.example.com/v1?api-version=2024-02-01")?.absoluteString,
            "https://api.example.com/v1/chat/completions?api-version=2024-02-01"
        )

        // Env var validation rejects leading digits.
        XCTAssertFalse(CommitMessageGenerator.isSafeEnvVarName("1KEY"))
        XCTAssertTrue(CommitMessageGenerator.isSafeEnvVarName("OPENAI_API_KEY"))

        // Unclosed <think> tags are stripped so truncated reasoning never leaks into commit text.
        XCTAssertEqual(
            CommitMessageGenerator.sanitizeGeneratedMessage("feat: add preview\n<think>unfinished reasoning"),
            "feat: add preview"
        )
        XCTAssertEqual(
            CommitMessageGenerator.redactSecrets(in: "bad token Bearer abc.def.ghi and sk-1234567890abcdef"),
            "bad token Bearer [REDACTED] and [REDACTED]"
        )

        // Single long line keeps head prefix up to budget instead of returning empty body.
        let truncated = CommitMessageGenerator.truncateByLines(String(repeating: "a", count: 200), maxChars: 60)
        XCTAssertTrue(truncated.hasPrefix("aaaa"))
        XCTAssertTrue(truncated.contains("(diff truncated)"))
    }

    @MainActor
    func testLegacyMigrationPersistsAndClearsOldKeysAndPartialCustomDoesNotFallback() {
        let suite = "swiftflash.tests.commitAI.migration.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("https://api.openai.com/v1/", forKey: "swiftflash.commitAI.customAPIURL")
        defaults.set("gpt-4.1", forKey: "swiftflash.commitAI.customModel")
        defaults.set("OPENAI_API_KEY", forKey: "swiftflash.commitAI.customAPIKeyEnvVar")

        let zedConfig = CommitMessageAIConfig(
            sourceLabel: "Zed",
            providerName: "openai",
            apiURL: "https://zed.example.com/v1",
            model: "zed-model",
            apiKeyEnvVar: "ZED_KEY"
        )
        let store = CommitMessageSettingsStore(
            userDefaults: defaults,
            usesSystemKeychain: false,
            detectedZedConfig: zedConfig
        )
        XCTAssertEqual(store.activeSource, .openAI)
        XCTAssertNotNil(defaults.string(forKey: "swiftflash.commitAI.activeSource"))
        XCTAssertNil(defaults.string(forKey: "swiftflash.commitAI.customAPIURL"))

        // Partial Custom profile (URL set, model empty) must NOT silently route to Zed config.
        store.selectSource(.custom)
        store.activeAPIURL = "https://my-proxy.example.com/v1"
        store.activeModel = ""
        XCTAssertNil(store.resolvedConfig())
    }

    @MainActor
    func testPromptStyleAndCustomPromptResolutionAndPersistence() {
        let conciseZh = CommitMessageGenerator.defaultSystemPrompt(for: .concise, preferredLocale: "zh-CN")
        let conciseEn = CommitMessageGenerator.defaultSystemPrompt(for: .concise, preferredLocale: "en")
        let detailedEn = CommitMessageGenerator.defaultSystemPrompt(for: .detailed, preferredLocale: "en")

        XCTAssertTrue(conciseZh.contains("Simplified Chinese"))
        XCTAssertTrue(conciseZh.contains("single line only"))
        XCTAssertTrue(conciseEn.contains("English"))
        XCTAssertTrue(detailedEn.contains("2-4 brief bullet points"))

        XCTAssertEqual(
            CommitMessageGenerator.resolveSystemPrompt(style: .concise, customPrompt: "   \n  ", preferredLocale: "zh-CN"),
            conciseZh
        )
        XCTAssertEqual(
            CommitMessageGenerator.resolveSystemPrompt(style: .detailed, customPrompt: "", preferredLocale: "en"),
            detailedEn
        )
        XCTAssertEqual(
            CommitMessageGenerator.resolveSystemPrompt(
                style: .concise,
                customPrompt: "  Always output one Chinese sentence without prefix.  \n",
                preferredLocale: "zh-CN"
            ),
            "Always output one Chinese sentence without prefix."
        )

        let suite = "swiftflash.tests.commitAI.prompt.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = CommitMessageSettingsStore(userDefaults: defaults, usesSystemKeychain: false)
        XCTAssertEqual(store.commitStyle, .concise)
        XCTAssertEqual(store.customPrompt, "")

        store.commitStyle = .detailed
        store.customPrompt = "feat/fix only, max 20 chars"
        store.selectSource(.deepSeek)
        store.selectSource(.openAI)
        XCTAssertEqual(store.commitStyle, .detailed)
        XCTAssertEqual(store.customPrompt, "feat/fix only, max 20 chars")

        let reloaded = CommitMessageSettingsStore(userDefaults: defaults, usesSystemKeychain: false)
        XCTAssertEqual(reloaded.commitStyle, .detailed)
        XCTAssertEqual(reloaded.customPrompt, "feat/fix only, max 20 chars")
    }
}
