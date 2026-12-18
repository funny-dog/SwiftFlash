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
              "workbuddy": {
                "api_url": "http://127.0.0.1:47615/workbuddy/v1", // inline comment
                "available_models": [
                  {
                    "name": "deepseek-v4.1-flash",
                    "display_name": "DeepSeek V4.1 Flash",
                  },
                ],
              },
            },
          },
          /* block comment
             spanning multiple lines */
          "agent": {
            "commit_message_model": {
              "provider": "workbuddy",
              "model": "deepseek-v4.1-flash",
            },
          },
        }
        """

        let config = CommitMessageGenerator.parseZedConfig(from: jsonc)
        XCTAssertEqual(
            config,
            CommitMessageAIConfig(
                sourceLabel: "Zed (workbuddy)",
                providerName: "workbuddy",
                apiURL: "http://127.0.0.1:47615/workbuddy/v1",
                model: "deepseek-v4.1-flash",
                apiKeyEnvVar: "WORKBUDDY_API_KEY"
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
                "available_models": [{ "name": "deepseek-chat" }]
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
        XCTAssertEqual(parsed?.model, "deepseek-chat")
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
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "workbuddy"), "WORKBUDDY_API_KEY")
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "deepseek"), "DEEPSEEK_API_KEY")
        XCTAssertEqual(CommitMessageGenerator.defaultAPIKeyEnvVar(for: "my--openai.compat "), "MY_OPENAI_COMPAT_API_KEY")
        XCTAssertTrue(CommitMessageGenerator.isSafeEnvVarName("WORKBUDDY_API_KEY"))
        XCTAssertFalse(CommitMessageGenerator.isSafeEnvVarName("FOO;rm -rf /"))
        XCTAssertFalse(CommitMessageGenerator.isSafeEnvVarName(""))
    }

    func testEndpointURLAndLoopbackDetection() {
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "http://127.0.0.1:47615/workbuddy/v1/")?.absoluteString,
            "http://127.0.0.1:47615/workbuddy/v1/chat/completions"
        )
        XCTAssertEqual(
            CommitMessageGenerator.completionsEndpointURL(from: "https://api.deepseek.com/v1/chat/completions")?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions"
        )
        XCTAssertNil(CommitMessageGenerator.completionsEndpointURL(from: "ftp://example.com/v1"))
        XCTAssertTrue(CommitMessageGenerator.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(CommitMessageGenerator.isLoopbackHost("localhost"))
        XCTAssertFalse(CommitMessageGenerator.isLoopbackHost("api.deepseek.com"))
    }

    func testSanitizeGeneratedMessageStripsThinkAndCodeFences() {
        let rawWithThink = "<think>analyze diff carefully\nline 2</think>\n```text\nfeat: integrate DeepSeek commit message generator\n\n- Parse Zed settings.json\n```"
        XCTAssertEqual(
            CommitMessageGenerator.sanitizeGeneratedMessage(rawWithThink),
            "feat: integrate DeepSeek commit message generator\n\n- Parse Zed settings.json"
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
}
