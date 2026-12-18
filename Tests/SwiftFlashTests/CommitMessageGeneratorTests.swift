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
}
