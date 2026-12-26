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

    // MARK: - Item 05 Regression Tests (Sensitive Context Filtering)

    private func makeTempGitRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-commit-ctx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(GitService.runGit(["init", "-q"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "SwiftFlash Test"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@swiftflash.local"], in: dir).exitCode, 0)
        return dir
    }

    func testCollectDiffContextExcludesStagedTrackedRenamedAndSymlinkSensitiveFiles() throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }

        let normalFile = repoDir.appendingPathComponent("App.swift")
        let envFile = repoDir.appendingPathComponent(".env")
        let keyFile = repoDir.appendingPathComponent("certs/server.key")
        try FileManager.default.createDirectory(
            at: keyFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // 1. Seed initial commit with normal file + tracked sensitive files.
        try "let version = 1\n".write(to: normalFile, atomically: true, encoding: .utf8)
        try "BASE_ENV=SYNTHETIC_BASE_ENV_0001\n".write(to: envFile, atomically: true, encoding: .utf8)
        try "BASE_KEY=SYNTHETIC_BASE_KEY_0002\n".write(to: keyFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "-A"], in: repoDir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-qm", "chore: seed"], in: repoDir).exitCode, 0)

        // 2. Staged sensitive .env + staged normal file.
        try "let version = 2 // NORMAL_STAGED_MARKER_1001\n".write(to: normalFile, atomically: true, encoding: .utf8)
        try "TOKEN=SYNTHETIC_STAGED_ENV_MARKER_9001\n".write(to: envFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "App.swift", ".env"], in: repoDir).exitCode, 0)

        let stagedContext = CommitMessageGenerator.collectDiffContext(in: repoDir, stagedOnly: true)
        XCTAssertFalse(
            stagedContext.contains("SYNTHETIC_STAGED_ENV_MARKER_9001"),
            "Staged .env body must not leak into collectDiffContext"
        )
        XCTAssertFalse(
            stagedContext.contains("SYNTHETIC_BASE_ENV_0001"),
            "Previous .env body must not leak into collectDiffContext"
        )
        XCTAssertTrue(
            stagedContext.contains("NORMAL_STAGED_MARKER_1001"),
            "Normal staged file must still provide diff context"
        )

        // Commit staged changes so we can test tracked-unstaged + untracked.
        XCTAssertEqual(GitService.runGit(["commit", "-qm", "chore: update"], in: repoDir).exitCode, 0)

        // 3. Tracked-unstaged sensitive file + untracked sensitive file + normal unstaged file.
        try "let version = 3 // NORMAL_UNSTAGED_MARKER_1002\n".write(to: normalFile, atomically: true, encoding: .utf8)
        try "PRIVATE=SYNTHETIC_TRACKED_KEY_MARKER_9002\n".write(to: keyFile, atomically: true, encoding: .utf8)
        try "UNTRACKED=SYNTHETIC_UNTRACKED_ENV_MARKER_9003\n".write(
            to: repoDir.appendingPathComponent(".env.local"),
            atomically: true,
            encoding: .utf8
        )

        let unstagedContext = CommitMessageGenerator.collectDiffContext(in: repoDir, stagedOnly: false)
        XCTAssertFalse(
            unstagedContext.contains("SYNTHETIC_TRACKED_KEY_MARKER_9002"),
            "Tracked unstaged sensitive file body must not leak into collectDiffContext"
        )
        XCTAssertFalse(
            unstagedContext.contains("SYNTHETIC_UNTRACKED_ENV_MARKER_9003"),
            "Untracked .env.local body must not leak into collectDiffContext"
        )
        XCTAssertTrue(
            unstagedContext.contains("NORMAL_UNSTAGED_MARKER_1002"),
            "Normal unstaged file must still provide diff context"
        )

        // Clean working tree before rename + symlink test.
        XCTAssertEqual(GitService.runGit(["checkout", "--", "."], in: repoDir).exitCode, 0)
        try? FileManager.default.removeItem(at: repoDir.appendingPathComponent(".env.local"))

        // 4. Renamed sensitive file (.env -> public_notes.txt) + symlink alias -> .env.production.
        try "let version = 4 // NORMAL_RENAME_MARKER_1003\n".write(to: normalFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["mv", ".env", "public_notes.txt"], in: repoDir).exitCode, 0)
        try "TOKEN=SYNTHETIC_STAGED_ENV_MARKER_9001\nEXTRA=SYNTHETIC_RENAMED_ENV_MARKER_9004\n".write(
            to: repoDir.appendingPathComponent("public_notes.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "PROD=SYNTHETIC_SYMLINK_ENV_MARKER_9005\n".write(
            to: repoDir.appendingPathComponent(".env.production"),
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("alias.txt").path,
            withDestinationPath: ".env.production"
        )
        XCTAssertEqual(GitService.runGit(["add", "App.swift", "public_notes.txt", "alias.txt"], in: repoDir).exitCode, 0)

        let renameAndSymlinkContext = CommitMessageGenerator.collectDiffContext(in: repoDir, stagedOnly: true)
        XCTAssertFalse(
            renameAndSymlinkContext.contains("SYNTHETIC_RENAMED_ENV_MARKER_9004"),
            "Renamed sensitive file body must not leak into collectDiffContext"
        )
        XCTAssertFalse(
            renameAndSymlinkContext.contains("SYNTHETIC_STAGED_ENV_MARKER_9001"),
            "Original body of renamed sensitive file must not leak into collectDiffContext"
        )
        XCTAssertFalse(
            renameAndSymlinkContext.contains("SYNTHETIC_SYMLINK_ENV_MARKER_9005"),
            "Symlink target sensitive body must not leak into collectDiffContext"
        )
        XCTAssertFalse(
            renameAndSymlinkContext.contains("+.env.production"),
            "Symlink pointing to sensitive file must be excluded from diff patch"
        )
        XCTAssertTrue(
            renameAndSymlinkContext.contains("NORMAL_RENAME_MARKER_1003"),
            "Normal file must still provide diff context alongside renamed/symlinked sensitive files"
        )

        // 5. Literal glob filename (*.txt) alongside secret.txt must NOT pull secret.txt into diff.
        XCTAssertEqual(GitService.runGit(["commit", "-qm", "chore: commit step 4"], in: repoDir).exitCode, 0)
        try "LITERAL_STAR_MARKER_1004\n".write(
            to: repoDir.appendingPathComponent("*.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "GLOB_LEAK=SYNTHETIC_SECRET_TXT_MARKER_9006\n".write(
            to: repoDir.appendingPathComponent("secret.txt"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            GitService.runGit(["add", "--", "*.txt", "secret.txt"], in: repoDir, literalPathspecs: true).exitCode,
            0
        )
        let literalGlobContext = CommitMessageGenerator.collectDiffContext(in: repoDir, stagedOnly: true)
        XCTAssertFalse(
            literalGlobContext.contains("SYNTHETIC_SECRET_TXT_MARKER_9006"),
            "Literal *.txt must not match secret.txt via pathspec globbing"
        )
        XCTAssertTrue(
            literalGlobContext.contains("LITERAL_STAR_MARKER_1004"),
            "Normal literal *.txt file should still provide diff context"
        )
    }

    func testIsSensitivePathHelperAndSymlinkEdgeCases() throws {
        let repoDir = try makeTempGitRepo()
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: repoDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        try "PUBLIC_DATA\n".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "SECRET=1\n".write(to: repoDir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "OUTSIDE=1\n".write(to: outsideDir.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        // Direct symlink to sensitive file.
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("env_alias.txt").path,
            withDestinationPath: ".env"
        )
        // Chained symlink: chain1 -> chain2 -> .env
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("chain2.txt").path,
            withDestinationPath: ".env"
        )
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("chain1.txt").path,
            withDestinationPath: "chain2.txt"
        )
        // Broken symlink to nonexistent file (must fail closed).
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("broken_link.txt").path,
            withDestinationPath: "does_not_exist.txt"
        )
        // Symlink loop: loopA -> loopB -> loopA (must fail closed).
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("loopA.txt").path,
            withDestinationPath: "loopB.txt"
        )
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("loopB.txt").path,
            withDestinationPath: "loopA.txt"
        )
        // Symlink escaping repo root (must fail closed).
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("escape.txt").path,
            withDestinationPath: outsideDir.appendingPathComponent("note.txt").path
        )
        // Safe in-repo symlink to normal file.
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("readme_alias.md").path,
            withDestinationPath: "README.md"
        )

        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath(".env", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("env_alias.txt", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("chain1.txt", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("broken_link.txt", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("loopA.txt", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("escape.txt", in: repoDir))
        XCTAssertTrue(CommitMessageGenerator.isSensitivePath("../outside.txt", in: repoDir))

        XCTAssertFalse(CommitMessageGenerator.isSensitivePath("README.md", in: repoDir))
        XCTAssertFalse(CommitMessageGenerator.isSensitivePath("readme_alias.md", in: repoDir))
        // Deleted normal tracked path (not on disk) is not falsely flagged as sensitive.
        XCTAssertFalse(CommitMessageGenerator.isSensitivePath("DeletedNormal.swift", in: repoDir))
    }

    func testParseRawDiffEntriesFailsClosedOnMalformedOrAmbiguousOutput() {
        XCTAssertEqual(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: ""), [])

        let valid = ":100644 100644 \(String(repeating: "a", count: 40)) \(String(repeating: "b", count: 40)) M\0Sources/App.swift\0"
            + ":100644 100644 \(String(repeating: "c", count: 40)) \(String(repeating: "d", count: 40)) R100\0.env\0public.txt\0"
        let parsed = CommitMessageGenerator.parseRawDiffEntries(fromZOutput: valid)
        XCTAssertEqual(parsed?.count, 2)
        XCTAssertEqual(parsed?[0].oldPath, "Sources/App.swift")
        XCTAssertNil(parsed?[0].newPath)
        XCTAssertEqual(parsed?[1].oldPath, ".env")
        XCTAssertEqual(parsed?[1].newPath, "public.txt")

        // Truncated (missing trailing NUL) -> fail closed.
        XCTAssertNil(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: String(valid.dropLast())))
        // Combined diff header `::` -> fail closed.
        XCTAssertNil(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: "::100644 100644 100644 aaa bbb ccc MM\0file.txt\0"))
        // Unknown status `X` -> fail closed.
        XCTAssertNil(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: ":100644 100644 aaaa bbbb X\0file.txt\0"))
        // Rename missing newPath -> fail closed.
        XCTAssertNil(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: ":100644 100644 aaaa bbbb R100\0.env\0"))
        // Non-octal mode -> fail closed.
        XCTAssertNil(CommitMessageGenerator.parseRawDiffEntries(fromZOutput: ":999999 100644 aaaa bbbb M\0file.txt\0"))
    }

    private final class OfflineCaptureURLProtocol: URLProtocol, @unchecked Sendable {
        static let lock = NSLock()
        nonisolated(unsafe) static var capturedBodyString: String?
        nonisolated(unsafe) static var responseContent: String = "feat: add feature"

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var bodyData = request.httpBody ?? Data()
            if bodyData.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bodyData.append(buffer, count: count)
                }
            }
            let captured = String(data: bodyData, encoding: .utf8)
            Self.lock.lock()
            Self.capturedBodyString = captured
            let replyText = Self.responseContent
            Self.lock.unlock()

            let payload: [String: Any] = [
                "choices": [
                    ["message": ["content": replyText]]
                ]
            ]
            let responseData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "http://127.0.0.1:11434/v1/chat/completions")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseData)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testGenerateCapturesOfflineHTTPRequestWithoutSensitiveBody() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }

        try "let x = 1\n".write(to: repoDir.appendingPathComponent("Feature.swift"), atomically: true, encoding: .utf8)
        try "CRED=SYNTHETIC_HTTP_CRED_INIT_7000\n".write(
            to: repoDir.appendingPathComponent("credentials.json"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(GitService.runGit(["add", "-A"], in: repoDir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-qm", "chore: init"], in: repoDir).exitCode, 0)

        try "let x = 2 // NORMAL_HTTP_FEATURE_8888\n".write(
            to: repoDir.appendingPathComponent("Feature.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "API_KEY=SYNTHETIC_HTTP_SECRET_7777\n".write(
            to: repoDir.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(
            atPath: repoDir.appendingPathComponent("link_to_env.txt").path,
            withDestinationPath: ".env"
        )
        XCTAssertEqual(GitService.runGit(["mv", "credentials.json", "harmless.txt"], in: repoDir).exitCode, 0)
        XCTAssertEqual(
            GitService.runGit(["add", "Feature.swift", ".env", "link_to_env.txt", "harmless.txt"], in: repoDir).exitCode,
            0
        )

        let diffContext = CommitMessageGenerator.collectDiffContext(in: repoDir, stagedOnly: true)

        OfflineCaptureURLProtocol.lock.withLock {
            OfflineCaptureURLProtocol.capturedBodyString = nil
            OfflineCaptureURLProtocol.responseContent = "feat: update Feature.swift"
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [OfflineCaptureURLProtocol.self]

        let offlineConfig = CommitMessageAIConfig(
            sourceLabel: "OfflineMock",
            providerName: "offline-test",
            apiURL: "http://127.0.0.1:11434/v1",
            model: "mock-model",
            apiKeyEnvVar: ""
        )
        let generated = try await CommitMessageGenerator.generate(
            config: offlineConfig,
            diffContext: diffContext,
            preferredLocale: "en",
            style: .concise,
            customPrompt: "",
            sessionConfiguration: sessionConfig
        )

        XCTAssertEqual(generated, "feat: update Feature.swift")

        let capturedBody = OfflineCaptureURLProtocol.lock.withLock {
            OfflineCaptureURLProtocol.capturedBodyString ?? ""
        }

        XCTAssertFalse(capturedBody.isEmpty, "Offline URLProtocol should have captured the HTTP request body")
        XCTAssertTrue(
            capturedBody.contains("NORMAL_HTTP_FEATURE_8888"),
            "Captured HTTP request body must still include normal file diff context"
        )
        XCTAssertFalse(
            capturedBody.contains("SYNTHETIC_HTTP_SECRET_7777"),
            "Captured HTTP request body must NOT include staged .env content"
        )
        XCTAssertFalse(
            capturedBody.contains("SYNTHETIC_HTTP_CRED_INIT_7000"),
            "Captured HTTP request body must NOT include renamed credentials.json content"
        )
        XCTAssertFalse(
            capturedBody.contains("+.env"),
            "Captured HTTP request body must NOT include symlink-to-.env patch"
        )
    }
}
