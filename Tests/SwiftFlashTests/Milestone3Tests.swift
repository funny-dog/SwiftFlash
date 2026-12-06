import Foundation
import XCTest
@testable import SwiftFlash

final class Milestone3Tests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.test.m3.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    // MARK: - Task 3.1: SwiftPM & Single-File Swift Script Workflow

    func testSourceKitLSPInitializeParamsEnablesBackgroundIndexing() throws {
        let dir = try makeTempDir("m3-t31-init")
        defer { try? FileManager.default.removeItem(at: dir) }

        let skParams = LSPServerConnection.buildInitializeParams(serverID: "sourcekit-lsp", workspaceRoot: dir)
        let initOpts = try XCTUnwrap(skParams["initializationOptions"] as? [String: Any])
        XCTAssertEqual(initOpts["backgroundIndexing"] as? Bool, true)
        XCTAssertEqual(initOpts["backgroundPreparationMode"] as? String, "build")

        let pyParams = LSPServerConnection.buildInitializeParams(serverID: "pyright", workspaceRoot: dir)
        XCTAssertNil(pyParams["initializationOptions"])
    }

    func testSwiftPMDumpPackageTargetParsingAndTaskGeneration() throws {
        let json = """
        {
          "name": "DemoPkg",
          "targets": [
            {"name": "DemoCLI", "type": "executable"},
            {"name": "DemoCore", "type": "regular"},
            {"name": "DemoCoreTests", "type": "test"}
          ]
        }
        """
        let targets = ProjectTaskDetector.parseSwiftPMDumpPackageJSON(Data(json.utf8))
        XCTAssertEqual(targets, [
            SwiftPMTargetInfo(name: "DemoCLI", type: "executable"),
            SwiftPMTargetInfo(name: "DemoCoreTests", type: "test")
        ])

        let tasks = ProjectTaskDetector.tasks(fromSwiftPMTargets: targets)
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(tasks[0].command, "swift run DemoCLI")
        XCTAssertEqual(tasks[0].kind, .run)
        XCTAssertEqual(tasks[1].command, "swift test --filter DemoCoreTests")
        XCTAssertEqual(tasks[1].kind, .test)
    }

    func testSwiftTestDetectionFindsXCTestAndSwiftTestingFunctions() {
        let source = """
        import XCTest
        import Testing

        final class AuthTests: XCTestCase {
            func helper() {}

            func testLoginSuccess() {
                XCTAssertTrue(true)
            }
        }

        struct MathSuite {
            @Test("adds numbers")
            func additionWorks() {
                #expect(1 + 1 == 2)
            }
        }
        """
        let tests = ProjectTaskDetector.detectSwiftTests(in: source)
        XCTAssertEqual(tests.count, 2)
        XCTAssertEqual(tests[0].suiteName, "AuthTests")
        XCTAssertEqual(tests[0].testName, "testLoginSuccess")
        XCTAssertEqual(tests[0].lineIndex, 6)
        XCTAssertEqual(tests[0].filterExpression, "AuthTests/testLoginSuccess")

        XCTAssertEqual(tests[1].suiteName, "MathSuite")
        XCTAssertEqual(tests[1].testName, "additionWorks")
        XCTAssertEqual(tests[1].lineIndex, 13)
        XCTAssertEqual(tests[1].filterExpression, "MathSuite/additionWorks")
    }

    func testSwiftShebangScriptDetectionAndTaskCreation() throws {
        let dir = try makeTempDir("m3-t31-shebang")
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("deploy-tool")
        let body = "#!/usr/bin/env swift\nimport Foundation\nprint(\"hello\")\n"
        try body.write(to: scriptURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(CodeLanguage.detect(from: scriptURL, content: body), .swift)
        XCTAssertTrue(ProjectTaskDetector.fileHasSwiftShebang(scriptURL))

        let tasks = ProjectTaskDetector.detectTasks(in: dir, activeFileURL: scriptURL)
        XCTAssertTrue(tasks.contains(where: { $0.id == "file-swift-shebang" && $0.command.hasPrefix("swift ") }))
    }

    // MARK: - Task 3.2: Single-Process Git Status, Gutter Diff Hunks & Virtual Diff Jump

    func testGitPorcelainV2SingleProcessParserExtractsBranchAheadBehindAndFiles() throws {
        let dir = try makeTempDir("m3-t32-v2")
        defer { try? FileManager.default.removeItem(at: dir) }

        let output = """
        # branch.oid 1234567890abcdef
        # branch.head feature/fast-git
        # branch.upstream origin/feature/fast-git
        # branch.ab +3 -1
        1 .M N... 100644 100644 100644 aaa bbb Sources/App.swift
        1 M. N... 100644 100644 100644 aaa bbb Sources/Staged.swift
        2 R. N... 100644 100644 100644 aaa bbb R100 Sources/NewName.swift\tSources/OldName.swift
        ? Notes/todo.md
        """
        let parsed = GitService.parsePorcelainV2(output, repoTopLevel: dir)
        XCTAssertEqual(parsed.branch, "feature/fast-git")
        XCTAssertEqual(parsed.aheadCount, 3)
        XCTAssertEqual(parsed.behindCount, 1)
        XCTAssertEqual(parsed.changes.count, 4)
        XCTAssertEqual(parsed.changes[0].relativePath, "Sources/App.swift")
        XCTAssertTrue(parsed.changes[0].hasUnstagedChanges)
        XCTAssertFalse(parsed.changes[0].isStaged)
        XCTAssertEqual(parsed.changes[1].relativePath, "Sources/Staged.swift")
        XCTAssertTrue(parsed.changes[1].isStaged)
        XCTAssertEqual(parsed.changes[2].relativePath, "Sources/NewName.swift")
        XCTAssertEqual(parsed.changes[3].relativePath, "Notes/todo.md")
        XCTAssertTrue(parsed.changes[3].isUntracked)
    }

    func testGitUnifiedZeroDiffHunksStageAndRevertInRealTempRepo() throws {
        let dir = try makeTempDir("m3-t32-hunks")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(GitService.runGit(["init"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@swiftflash.dev"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "SwiftFlash Test"], in: dir).exitCode, 0)

        let fileURL = dir.appendingPathComponent("Demo.swift")
        let original = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"
        try original.write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "Demo.swift"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "initial"], in: dir).exitCode, 0)

        // Modify line 2 (hunk 1) and add a new line after line 7 (hunk 2)
        let modified = "line1\nLINE_TWO_EDITED\nline3\nline4\nline5\nline6\nline7\nADDED_LINE\nline8\n"
        try modified.write(to: fileURL, atomically: true, encoding: .utf8)

        let light = try XCTUnwrap(GitService.fetchLightStatusSnapshot(in: dir, knownTopLevel: dir))
        XCTAssertEqual(light.changes.count, 1)
        XCTAssertFalse(light.includesDetails)

        let hunks = GitService.fetchFileDiffHunks(for: fileURL, repoTopLevel: dir)
        XCTAssertEqual(hunks.count, 2)
        XCTAssertEqual(hunks[0].kind, .modified)
        XCTAssertEqual(hunks[0].affectedNewLineIndices, 1...1)
        XCTAssertEqual(hunks[1].kind, .added)
        XCTAssertEqual(hunks[1].affectedNewLineIndices, 7...7)

        // Stage ONLY hunk 0
        let stageRes = GitService.stageHunk(hunks[0], relativePath: "Demo.swift", in: dir)
        XCTAssertEqual(stageRes.exitCode, 0, "stageHunk failed: \(stageRes.stderr)")
        let cachedDiff = GitService.runGit(["diff", "--cached"], in: dir).stdout
        XCTAssertTrue(cachedDiff.contains("LINE_TWO_EDITED"))
        XCTAssertFalse(cachedDiff.contains("ADDED_LINE"))

        // Revert ONLY hunk 1
        let revertRes = GitService.revertHunk(hunks[1], relativePath: "Demo.swift", in: dir)
        XCTAssertEqual(revertRes.exitCode, 0, "revertHunk failed: \(revertRes.stderr)")
        let afterRevert = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(afterRevert.contains("LINE_TWO_EDITED"))
        XCTAssertFalse(afterRevert.contains("ADDED_LINE"))
    }

    func testParseDiffSourceLocationJumpsToExactSourceLine() throws {
        let dir = try makeTempDir("m3-t32-diffjump")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Main.swift")
        try "a\nb\nc\nd\ne\nf\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let diffText = """
        diff --git a/Main.swift b/Main.swift
        --- a/Main.swift
        +++ b/Main.swift
        @@ -10,4 +12,5 @@ func demo() {
         context1
        -deletedOld
        +addedLine1
        +addedLine2
         context2
        """
        // Line index 6 is `+addedLine1` -> newStart(12) + 1 (context1) = 13 (deletedOld does not increment newLine)
        let loc1 = GitService.parseDiffSourceLocation(in: diffText, atLineIndex: 6, repoTopLevel: dir)
        XCTAssertEqual(loc1?.url.standardized.path, fileURL.standardized.path)
        XCTAssertEqual(loc1?.line, 13)

        // Line index 7 is `+addedLine2` -> line 14
        let loc2 = GitService.parseDiffSourceLocation(in: diffText, atLineIndex: 7, repoTopLevel: dir)
        XCTAssertEqual(loc2?.line, 14)
    }
}
