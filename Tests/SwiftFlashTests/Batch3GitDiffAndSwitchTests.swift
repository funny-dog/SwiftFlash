import Foundation
import XCTest
@testable import SwiftFlash

final class Batch3GitDiffAndSwitchTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func tearDownWithError() throws {
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "swiftflash.batch3.tests.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    @discardableResult
    private func git(_ args: [String], in repoDir: URL, literalPathspecs: Bool = false) -> ProcessRunResult {
        GitService.runGit(args, in: repoDir, literalPathspecs: literalPathspecs, timeoutSeconds: 15)
    }

    private func makeGitRepo(_ prefix: String = "SwiftFlashBatch3Repo") throws -> URL {
        let dir = try makeTempDir(prefix)
        XCTAssertEqual(git(["init"], in: dir).exitCode, 0)
        XCTAssertEqual(git(["config", "user.email", "batch3-test@example.com"], in: dir).exitCode, 0)
        XCTAssertEqual(git(["config", "user.name", "Batch3 Test"], in: dir).exitCode, 0)
        return dir
    }

    @discardableResult
    private func writeFile(_ relPath: String, content: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    @discardableResult
    private func writeBytes(_ relPath: String, data: Data, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: - Item 09: Real Temp Repo Command-Layer Diff & Structured Outcomes

    func testItem09FetchDiffOutputAndResultWithHeadUnbornUntrackedCommitStashWhitespaceAndInvalidRef() throws {
        // 1. Unborn branch (no HEAD yet)
        let repo = try makeGitRepo("Batch3Item09")
        try writeFile("first.txt", content: "alpha\n", in: repo)
        XCTAssertEqual(git(["add", "--", "first.txt"], in: repo).exitCode, 0)

        let unbornStagedAll = GitService.fetchDiffResult(
            source: .uncommittedAll,
            ignoreWhitespace: false,
            hasHead: false,
            in: repo
        )
        guard case .diff(let unbornAllText, let unbornTrunc) = unbornStagedAll else {
            return XCTFail("Expected .diff on unborn branch, got \(unbornStagedAll)")
        }
        XCTAssertFalse(unbornTrunc)
        XCTAssertTrue(unbornAllText.contains("+alpha"))

        try writeFile("first.txt", content: "alpha\nbeta\n", in: repo)
        let unbornSingle = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "first.txt", isUntracked: false),
            ignoreWhitespace: false,
            hasHead: false,
            in: repo
        )
        guard case .diff(let unbornSingleText, _) = unbornSingle else {
            return XCTFail("Expected .diff for single file without HEAD, got \(unbornSingle)")
        }
        XCTAssertTrue(unbornSingleText.contains("+alpha"))
        XCTAssertTrue(unbornSingleText.contains("+beta"))

        // 2. Commit to create HEAD
        XCTAssertEqual(git(["add", "--", "first.txt"], in: repo).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "initial"], in: repo).exitCode, 0)
        let initHash = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // Clean working tree -> .noDiff (NOT an error)
        XCTAssertEqual(
            GitService.fetchDiffResult(source: .uncommittedAll, ignoreWhitespace: false, hasHead: true, in: repo),
            .noDiff
        )

        // 3. Whitespace-only edit: ignoreWhitespace false -> .diff, true -> .noDiff
        try writeFile("first.txt", content: "alpha   \nbeta\n", in: repo)
        let wsOff = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "first.txt", isUntracked: false),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        guard case .diff(let wsOffText, _) = wsOff else {
            return XCTFail("Expected whitespace diff when ignoreWhitespace=false, got \(wsOff)")
        }
        XCTAssertTrue(wsOffText.contains("+alpha   "))

        let wsOn = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "first.txt", isUntracked: false),
            ignoreWhitespace: true,
            hasHead: true,
            in: repo
        )
        XCTAssertEqual(wsOn, .noDiff, "Whitespace-only edit must return .noDiff when ignoreWhitespace=true")

        // 4. Real content edit + special literal-pathspecs filename (*.txt)
        try writeFile("first.txt", content: "alpha\nmodified\n", in: repo)
        try writeFile("*.txt", content: "star-v1\n", in: repo)
        XCTAssertEqual(git(["add", "--", "*.txt"], in: repo, literalPathspecs: true).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "add star file"], in: repo).exitCode, 0)
        try writeFile("*.txt", content: "star-v2\n", in: repo)

        let starSingleDiff = GitService.fetchDiffOutput(
            source: .uncommittedFile(relativePath: "*.txt", isUntracked: false),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        XCTAssertTrue(starSingleDiff.contains("+star-v2"))
        XCTAssertFalse(starSingleDiff.contains("first.txt"), "Literal pathspecs must isolate '*.txt' from 'first.txt'")

        let allDiff = GitService.fetchDiffOutput(
            source: .uncommittedAll,
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        XCTAssertTrue(allDiff.contains("+modified"))
        XCTAssertTrue(allDiff.contains("+star-v2"))

        // 5. Untracked file (`git diff --no-index` returns exit code 1 as normal diff, 0 as empty, >1 as error)
        try writeFile("untracked.txt", content: "brand new\n", in: repo)
        let untrackedRes = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "untracked.txt", isUntracked: true),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        guard case .diff(let untrackedText, _) = untrackedRes else {
            return XCTFail("Expected .diff for non-empty untracked file (exit 1), got \(untrackedRes)")
        }
        XCTAssertTrue(untrackedText.contains("+brand new"))

        try writeFile("empty-untracked.txt", content: "", in: repo)
        let emptyUntracked = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "empty-untracked.txt", isUntracked: true),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        guard case .diff(let emptyText, _) = emptyUntracked else {
            return XCTFail("Expected new-file header .diff for empty untracked file, got \(emptyUntracked)")
        }
        XCTAssertTrue(emptyText.contains("new file mode"))

        let missingUntracked = GitService.fetchDiffResult(
            source: .uncommittedFile(relativePath: "does-not-exist.txt", isUntracked: true),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        if case .error(let code, _, let detail) = missingUntracked {
            XCTAssertNotEqual(code, 0)
            XCTAssertFalse(detail.isEmpty)
        } else {
            XCTFail("Missing untracked file must return .error, got \(missingUntracked)")
        }

        // 6. Commit diff (all, single file, and invalid ref)
        let commitAll = GitService.fetchDiffResult(
            source: .commit(hash: initHash, shortHash: String(initHash.prefix(7)), filePath: nil),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        guard case .diff(let commitAllText, _) = commitAll else {
            return XCTFail("Expected .diff for commit, got \(commitAll)")
        }
        XCTAssertTrue(commitAllText.contains("+alpha"))

        let commitSingle = GitService.fetchDiffResult(
            source: .commit(hash: initHash, shortHash: String(initHash.prefix(7)), filePath: "first.txt"),
            ignoreWhitespace: true,
            hasHead: true,
            in: repo
        )
        guard case .diff(let commitSingleText, _) = commitSingle else {
            return XCTFail("Expected .diff for single-file commit diff, got \(commitSingle)")
        }
        XCTAssertTrue(commitSingleText.contains("+beta"))

        let invalidCommit = GitService.fetchDiffResult(
            source: .commit(hash: "deadbeef999999999999", shortHash: "deadbee", filePath: nil),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        if case .error(let code, _, let detail) = invalidCommit {
            XCTAssertNotEqual(code, 0)
            XCTAssertFalse(detail.isEmpty)
        } else {
            XCTFail("Invalid ref must return .error instead of .noDiff, got \(invalidCommit)")
        }

        // 7. Stash diff (tracked + untracked, ignoreWhitespace on/off, invalid stash ref)
        XCTAssertEqual(git(["stash", "push", "-u", "-m", "wip-batch3"], in: repo).exitCode, 0)
        let stashes = GitService.fetchStashList(in: repo)
        XCTAssertEqual(stashes.count, 1)
        let stashRes = GitService.fetchDiffResult(
            source: .stash(refName: stashes[0].refName, hash: stashes[0].hash),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        guard case .diff(let stashText, _) = stashRes else {
            return XCTFail("Expected .diff for stash, got \(stashRes)")
        }
        XCTAssertTrue(stashText.contains("+modified"))
        XCTAssertTrue(stashText.contains("+brand new"))

        let stashWsOn = GitService.fetchDiffResult(
            source: .stash(refName: stashes[0].refName, hash: stashes[0].hash),
            ignoreWhitespace: true,
            hasHead: true,
            in: repo
        )
        guard case .diff(let stashWsText, _) = stashWsOn else {
            return XCTFail("Expected .diff for stash with -w, got \(stashWsOn)")
        }
        XCTAssertTrue(stashWsText.contains("+modified"))

        let badStash = GitService.fetchDiffResult(
            source: .stash(refName: "stash@{99}", hash: "0000000"),
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        if case .error(let code, _, _) = badStash {
            XCTAssertNotEqual(code, 0)
        } else {
            XCTFail("Invalid stash ref must return .error, got \(badStash)")
        }
    }

    @MainActor
    func testItem09TruncatedErrorAndTimeoutSurfaceDistinctLoadStates() async throws {
        let repo = try makeGitRepo("Batch3Item09States")
        let bigBody = (1...200).map { "line-\($0)-" + String(repeating: "x", count: 40) }.joined(separator: "\n") + "\n"
        try writeFile("big.txt", content: "start\n", in: repo)
        XCTAssertEqual(git(["add", "--", "big.txt"], in: repo).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "init"], in: repo).exitCode, 0)
        try writeFile("big.txt", content: bigBody, in: repo)

        // Truncated outcome when exceeding maxOutputBytes
        let truncatedOutcome = GitService.fetchDiffResult(
            source: .uncommittedAll,
            ignoreWhitespace: false,
            hasHead: true,
            in: repo,
            maxOutputBytes: 512
        )
        guard case .diff(let truncText, let isTruncated) = truncatedOutcome else {
            return XCTFail("Expected truncated .diff, got \(truncatedOutcome)")
        }
        XCTAssertTrue(isTruncated)
        XCTAssertFalse(truncText.contains("[Output truncated at"))
        let parsedTrunc = GitService.parseSideBySideDiff(truncText, isOutputTruncated: isTruncated)
        XCTAssertTrue(parsedTrunc.isTruncatedForPerformance)

        // Error & timeout states in WorkspaceState.openStructuredDiffTab (never treated as no-diff)
        let ws = WorkspaceState(initialURL: repo, userDefaults: makeDefaults())
        defer { ws.teardownResources() }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repo
        ws.gitRepoTopLevelOwnerRootPath = repo.standardized.path
        ws.lastCommitShortHash = "abc1234"

        let errTask = ws.openStructuredDiffTab(
            key: "commit:badref",
            title: "Commit badref",
            source: .commit(hash: "nonexistent-ref-99999", shortHash: "nonexis", filePath: nil)
        )
        await errTask?.value
        let errCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey["commit:badref"])
        if case .failed(let message, _, _) = errCtx.loadState {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected .failed loadState for invalid ref, got \(errCtx.loadState)")
        }
        let errTab = try XCTUnwrap(ws.openTabs.first(where: { $0.virtualKey == "commit:badref" }))
        XCTAssertFalse(errTab.content.contains("No diff output"))

        // Timeout + secret redaction
        ws.gitWorkflow.diffFetcherOverride = { _, _, _, _ in
            .timedOut(detail: "fatal: https://user:secretpass@example.com/repo.git")
        }
        let timeoutTask = ws.openStructuredDiffTab(
            key: "diff:timeout-case",
            title: "Timeout Diff",
            source: .uncommittedAll
        )
        await timeoutTask?.value
        let timeoutCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey["diff:timeout-case"])
        if case .timedOut(let msg) = timeoutCtx.loadState {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Expected .timedOut loadState, got \(timeoutCtx.loadState)")
        }

        // Sanitization on error outcome
        ws.gitWorkflow.diffFetcherOverride = { _, _, _, _ in
            let classified = GitErrorDiagnostics.classify("fatal: Authentication failed for 'https://alice:topsecret@example.com/r.git' token=ghp_1234567890abcdefghij")
            return .error(exitCode: 128, category: classified.category, sanitizedDetail: classified.message)
        }
        let redactedTask = ws.openStructuredDiffTab(
            key: "diff:auth-err",
            title: "Auth Err",
            source: .uncommittedAll
        )
        await redactedTask?.value
        let authCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey["diff:auth-err"])
        if case .failed(let msg, let detail, let cat) = authCtx.loadState {
            XCTAssertEqual(cat, .authFailed)
            XCTAssertFalse(msg.contains("topsecret"))
            XCTAssertFalse(msg.contains("ghp_1234567890abcdefghij"))
            XCTAssertFalse((detail ?? "").contains("topsecret"))
        } else {
            XCTFail("Expected .failed(.authFailed), got \(authCtx.loadState)")
        }
    }

    // MARK: - Item 10: Per-File Sections, Mixed Binary, Special Filenames, Renames & Jump Safety

    @MainActor
    func testItem10MultiFileChineseSpacesRenameMixedBinaryDeletedAndHistoricalJumpSafety() async throws {
        let repo = try makeGitRepo("Batch3Item10")
        try writeFile("a.txt", content: "a1\na2-old\n", in: repo)
        try writeFile("目录/中文 文件.txt", content: "c1\nc2-old\n", in: repo)
        try writeFile("old name.txt", content: (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n", in: repo)
        try writeFile("to delete.txt", content: "bye1\nbye2\n", in: repo)
        XCTAssertEqual(git(["add", "-A"], in: repo).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "seed"], in: repo).exitCode, 0)
        let firstCommit = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // Modify a.txt, modify Chinese+space file, rename old name.txt -> 目录/新 文件.txt, delete to delete.txt, add binary img.bin
        try writeFile("a.txt", content: "a1\na2-new\n", in: repo)
        try writeFile("目录/中文 文件.txt", content: "c1\nc2-new\n", in: repo)
        XCTAssertEqual(git(["mv", "old name.txt", "目录/新 文件.txt"], in: repo).exitCode, 0)
        try writeFile("目录/新 文件.txt", content: (1...10).map { "line \($0)" }.joined(separator: "\n") + "\nrenamed-extra\n", in: repo)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("to delete.txt"))
        try writeBytes("assets/pic.png", data: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x03]), in: repo)
        XCTAssertEqual(git(["add", "--", "assets/pic.png"], in: repo).exitCode, 0)

        let rawMixed = GitService.fetchDiffOutput(
            source: .uncommittedAll,
            ignoreWhitespace: false,
            hasHead: true,
            in: repo
        )
        let parsed = GitService.parseSideBySideDiff(rawMixed)

        // Mixed binary + text must NOT collapse into pure binary and must preserve all text hunks
        XCTAssertFalse(parsed.isBinary, "Mixed binary+text diff must not be marked pure binary")
        XCTAssertTrue(parsed.hasBinaryFiles, "Mixed diff must record binary presence")
        XCTAssertTrue(parsed.isRenamed, "Rename must be detected")
        XCTAssertEqual(parsed.binaryFileSections.map(\.displayPath), ["assets/pic.png"])
        XCTAssertEqual(parsed.fileSections.count, 5, "Expected 5 file sections (a, chinese, renamed, deleted, binary)")
        XCTAssertGreaterThanOrEqual(parsed.hunkRowIndices.count, 4)

        let ws = WorkspaceState(initialURL: repo, userDefaults: makeDefaults())
        defer { ws.teardownResources() }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repo
        ws.gitRepoTopLevelOwnerRootPath = repo.standardized.path
        ws.lastCommitShortHash = String(firstCommit.prefix(7))

        let ctx = GitDiffSessionContext(
            key: "diff:uncommitted",
            title: "Git Diff",
            origin: .git(.uncommittedAll),
            displayMode: .sideBySide,
            ignoreWhitespace: false,
            parsed: parsed
        )

        // Jumping on Chinese + space filename (NOT the first file!)
        let chineseRow = try XCTUnwrap(parsed.rows.first(where: { $0.newText == "c2-new" }))
        let chineseSec = try XCTUnwrap(parsed.fileSection(for: chineseRow))
        XCTAssertEqual(chineseSec.newPath, "目录/中文 文件.txt")
        ws.jumpToSourceFromDiffRow(chineseRow, in: ctx, left: false)
        XCTAssertEqual(ws.focusedTab?.url?.standardized.path, repo.appendingPathComponent("目录/中文 文件.txt").standardized.path)

        // Jumping on renamed file opens the NEW path
        let renamedRow = try XCTUnwrap(parsed.rows.first(where: { $0.newText == "renamed-extra" }))
        let renamedSec = try XCTUnwrap(parsed.fileSection(for: renamedRow))
        XCTAssertTrue(renamedSec.isRenamed)
        XCTAssertEqual(renamedSec.oldPath, "old name.txt")
        XCTAssertEqual(renamedSec.newPath, "目录/新 文件.txt")
        ws.jumpToSourceFromDiffRow(renamedRow, in: ctx, left: false)
        XCTAssertEqual(ws.focusedTab?.url?.standardized.path, repo.appendingPathComponent("目录/新 文件.txt").standardized.path)

        // Deleted file jump MUST be disabled
        let deletedRow = try XCTUnwrap(parsed.rows.first(where: { $0.oldText == "bye1" }))
        let deletedSec = try XCTUnwrap(parsed.fileSection(for: deletedRow))
        XCTAssertTrue(deletedSec.isDeleted)
        XCTAssertNil(deletedSec.navigablePath)
        XCTAssertNil(ws.resolvedDiffJumpTarget(for: deletedRow, in: ctx, left: true))
        XCTAssertNil(ws.resolvedDiffJumpTarget(for: deletedRow, in: ctx, left: false))
        if let deletedHunkIdx = parsed.hunkRowIndices.firstIndex(where: { parsed.fileSection(for: parsed.rows[$0])?.isDeleted == true }) {
            XCTAssertNil(ws.resolvedDiffOpenSourceURL(in: ctx, activeHunkIndex: deletedHunkIdx))
        }

        // Octal-quoted Chinese filename (when core.quotepath=true)
        let quotedDiff = """
        diff --git "a/\\347\\233\\256\\345\\275\\225/\\344\\270\\255\\346\\226\\207 \\346\\226\\207\\344\\273\\266.txt" "b/\\347\\233\\256\\345\\275\\225/\\344\\270\\255\\346\\226\\207 \\346\\226\\207\\344\\273\\266.txt"
        --- "a/\\347\\233\\256\\345\\275\\225/\\344\\270\\255\\346\\226\\207 \\346\\226\\207\\344\\273\\266.txt"\t
        +++ "b/\\347\\233\\256\\345\\275\\225/\\344\\270\\255\\346\\226\\207 \\346\\226\\207\\344\\273\\266.txt"\t
        @@ -1,2 +1,2 @@
         c1
        -c2-old
        +c2-new
        """
        let quotedParsed = GitService.parseSideBySideDiff(quotedDiff)
        XCTAssertEqual(quotedParsed.fileSections.first?.newPath, "目录/中文 文件.txt")
        XCTAssertEqual(quotedParsed.relativePath, "目录/中文 文件.txt")

        // Pure binary diff
        let pureBinary = """
        diff --git a/assets/pic.png b/assets/pic.png
        new file mode 100644
        Binary files /dev/null and b/assets/pic.png differ
        """
        let pureBinParsed = GitService.parseSideBySideDiff(pureBinary)
        XCTAssertTrue(pureBinParsed.isBinary)
        XCTAssertTrue(pureBinParsed.hasBinaryFiles)
        XCTAssertTrue(pureBinParsed.rows.isEmpty)
        XCTAssertEqual(pureBinParsed.binaryFileSections.map(\.displayPath), ["assets/pic.png"])

        // Historical commit diff where files have diverged since `firstCommit`: jump disabled for diverged/deleted files
        let histTask = ws.openStructuredDiffTab(
            key: "commit:\(firstCommit)",
            title: "Commit seed",
            source: .commit(hash: firstCommit, shortHash: String(firstCommit.prefix(7)), filePath: nil)
        )
        await histTask?.value
        let histCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey["commit:\(firstCommit)"])
        let histRowA = try XCTUnwrap(histCtx.parsed.rows.first(where: { $0.newText == "a2-old" }))
        XCTAssertNil(
            ws.resolvedDiffJumpTarget(for: histRowA, in: histCtx, left: false),
            "Historical commit row for a file modified since that commit must not jump misleadingly"
        )

        // Commit current changes so HEAD matches working tree -> jumping to HEAD commit's matching file IS allowed
        XCTAssertEqual(git(["add", "-A"], in: repo).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "second"], in: repo).exitCode, 0)
        let secondCommit = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        ws.lastCommitShortHash = String(secondCommit.prefix(7))
        let headTask = ws.openStructuredDiffTab(
            key: "commit:\(secondCommit)",
            title: "Commit second",
            source: .commit(hash: secondCommit, shortHash: String(secondCommit.prefix(7)), filePath: nil)
        )
        await headTask?.value
        let headCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey["commit:\(secondCommit)"])
        let headRowA = try XCTUnwrap(headCtx.parsed.rows.first(where: { $0.newText == "a2-new" }))
        let headTarget = ws.resolvedDiffJumpTarget(for: headRowA, in: headCtx, left: false)
        XCTAssertEqual(headTarget?.url.standardized.path, repo.appendingPathComponent("a.txt").standardized.path)
        XCTAssertEqual(headTarget?.line, 2)
        // Deleted file inside HEAD commit is STILL disabled
        let headDeletedRow = try XCTUnwrap(headCtx.parsed.rows.first(where: { $0.oldText == "bye1" }))
        XCTAssertNil(ws.resolvedDiffJumpTarget(for: headDeletedRow, in: headCtx, left: true))

        // Normal two-file comparison keeps jumping separately by left/right URLs
        let leftFile = try writeFile("cmp_left.txt", content: "L1\nL2-only\n", in: repo)
        let rightFile = try writeFile("cmp_right.txt", content: "L1\nR2-only\n", in: repo)
        await ws.compareFiles(leftFile, rightFile).value
        let cmpKey = try XCTUnwrap(ws.focusedTab?.virtualKey)
        let cmpCtx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[cmpKey])
        let cmpChangeRow = try XCTUnwrap(cmpCtx.parsed.rows.first(where: { $0.oldText == "L2-only" && $0.newText == "R2-only" }))
        let leftJump = ws.resolvedDiffJumpTarget(for: cmpChangeRow, in: cmpCtx, left: true)
        let rightJump = ws.resolvedDiffJumpTarget(for: cmpChangeRow, in: cmpCtx, left: false)
        XCTAssertEqual(leftJump?.url.standardized.path, leftFile.standardized.path)
        XCTAssertEqual(leftJump?.line, 2)
        XCTAssertEqual(rightJump?.url.standardized.path, rightFile.standardized.path)
        XCTAssertEqual(rightJump?.line, 2)
    }

    // MARK: - Item 11: Project Switch Persistence, Same-Name Isolation, Closed-Tab & Stale-Mode Guards

    @MainActor
    func testItem11ProjectSwitchPreservesDiffsWithoutDiskLeakAndIsolatesSameNamedFiles() async throws {
        let repoA = try makeGitRepo("Batch3SwitchA")
        let repoB = try makeGitRepo("Batch3SwitchB")
        let fileA1 = try writeFile("shared.txt", content: "A-v1\n", in: repoA)
        let fileA2 = try writeFile("other.txt", content: "A-other\n", in: repoA)
        try writeFile("shared.txt", content: "B-v1\n", in: repoB)
        XCTAssertEqual(git(["add", "-A"], in: repoA).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "init A"], in: repoA).exitCode, 0)
        XCTAssertEqual(git(["add", "-A"], in: repoB).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "init B"], in: repoB).exitCode, 0)

        try writeFile("shared.txt", content: "A-v2-unique\n", in: repoA)
        try writeFile("shared.txt", content: "B-v2-unique\n", in: repoB)

        let defaults = makeDefaults()
        let ws = WorkspaceState(initialURL: repoA, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repoA
        ws.gitRepoTopLevelOwnerRootPath = repoA.standardized.path
        ws.lastCommitShortHash = "aaaaaaa"

        // Open file comparison + git diff in Project A
        await ws.compareFiles(fileA1, fileA2).value
        let cmpKeyA = try XCTUnwrap(ws.focusedTab?.virtualKey)
        let sharedDiffKey = "diff:shared.txt"
        await ws.openStructuredDiffTab(
            key: sharedDiffKey,
            title: "Diff: shared.txt",
            source: .uncommittedFile(relativePath: "shared.txt", isUntracked: false),
            preferredMode: .sideBySide
        )?.value
        XCTAssertTrue(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey]?.parsed.rawUnifiedDiff.contains("+A-v2-unique") == true)

        // Switch A -> B
        ws.switchProject(to: repoB)
        XCTAssertNil(ws.gitWorkflow.diffSessionsByKey[cmpKeyA], "Project A comparison must not leak to Project B")
        XCTAssertNil(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey], "Project A diff must not leak to Project B")

        // Verify persisted disk/UserDefaults session for A NEVER contains temporary diff bodies or virtual keys
        let persistedA = SessionPersistence.loadSession(for: repoA, userDefaults: defaults)
        XCTAssertFalse(
            persistedA?.openTabs.contains(where: { $0.path.contains("diff:") || $0.path.contains("compare:") }) == true,
            "Virtual diff tabs must never be persisted to long-term disk/UserDefaults config"
        )
        let rawDefaultsBlob = defaults.data(forKey: "swiftflash.persistedProjectSessions.v1").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(rawDefaultsBlob.contains("A-v2-unique"), "Temporary diff bodies must never be persisted to UserDefaults")

        // Open identically named diff key `diff:shared.txt` in Project B
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repoB
        ws.gitRepoTopLevelOwnerRootPath = repoB.standardized.path
        ws.lastCommitShortHash = "bbbbbbb"
        await ws.openStructuredDiffTab(
            key: sharedDiffKey,
            title: "Diff: shared.txt",
            source: .uncommittedFile(relativePath: "shared.txt", isUntracked: false),
            preferredMode: .unified
        )?.value
        XCTAssertTrue(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey]?.parsed.rawUnifiedDiff.contains("+B-v2-unique") == true)
        XCTAssertFalse(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey]?.parsed.rawUnifiedDiff.contains("+A-v2-unique") == true)

        // Switch B -> A: Project A's diff & comparison sessions must be restored intact without cross-bleed from B!
        ws.switchProject(to: repoA)
        let restoredDiffA = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey])
        let restoredCmpA = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[cmpKeyA])
        XCTAssertEqual(restoredDiffA.displayMode, .sideBySide)
        XCTAssertTrue(restoredDiffA.parsed.rawUnifiedDiff.contains("+A-v2-unique"))
        XCTAssertFalse(restoredDiffA.parsed.rawUnifiedDiff.contains("+B-v2-unique"))
        XCTAssertEqual(restoredCmpA.origin, .files(fileA1, fileA2))
        XCTAssertTrue(ws.openTabs.contains(where: { $0.virtualKey == sharedDiffKey }))
        XCTAssertTrue(ws.openTabs.contains(where: { $0.virtualKey == cmpKeyA }))

        // Switch A -> B again: Project B's diff session is preserved too!
        ws.switchProject(to: repoB)
        let restoredDiffB = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[sharedDiffKey])
        XCTAssertEqual(restoredDiffB.displayMode, .unified)
        XCTAssertTrue(restoredDiffB.parsed.rawUnifiedDiff.contains("+B-v2-unique"))
        XCTAssertFalse(restoredDiffB.parsed.rawUnifiedDiff.contains("+A-v2-unique"))
    }

    @MainActor
    func testItem11ClosingTabInFlightAndRapidIgnoreWhitespaceToggleDropStaleResults() async throws {
        let repo = try makeGitRepo("Batch3AsyncGuards")
        let regularFile = try writeFile("main.swift", content: "let x = 1\n", in: repo)
        XCTAssertEqual(git(["add", "-A"], in: repo).exitCode, 0)
        XCTAssertEqual(git(["commit", "-m", "init"], in: repo).exitCode, 0)

        let ws = WorkspaceState(initialURL: repo, userDefaults: makeDefaults())
        defer { ws.teardownResources() }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repo
        ws.gitRepoTopLevelOwnerRootPath = repo.standardized.path
        ws.lastCommitShortHash = "1234567"
        ws.openFile(url: regularFile)

        // Helper actor to deterministically gate async diff fetches
        actor Gate {
            private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
            private var arrived: Set<Int> = []
            private var arrivalWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

            func waitForRelease(id: Int) async {
                arrived.insert(id)
                arrivalWaiters.removeValue(forKey: id)?.resume()
                await withCheckedContinuation { cont in
                    continuations[id] = cont
                }
            }

            func waitUntilArrived(id: Int) async {
                if arrived.contains(id) { return }
                await withCheckedContinuation { cont in
                    arrivalWaiters[id] = cont
                }
            }

            func release(id: Int) {
                continuations.removeValue(forKey: id)?.resume()
            }
        }

        // Case 1: Closing diff tab while its async load is in flight MUST NOT reopen it or steal focus
        let closeGate = Gate()
        ws.gitWorkflow.diffFetcherOverride = { _, _, _, _ in
            await closeGate.waitForRelease(id: 1)
            return .diff("diff --git a/main.swift b/main.swift\n--- a/main.swift\n+++ b/main.swift\n@@ -1 +1 @@\n-let x = 1\n+let x = 2\n", isTruncated: false)
        }

        let closeKey = "diff:close-in-flight"
        let inFlightTask = ws.openStructuredDiffTab(
            key: closeKey,
            title: "Diff: main.swift",
            source: .uncommittedFile(relativePath: "main.swift", isUntracked: false)
        )
        await closeGate.waitUntilArrived(id: 1)

        let diffTabID = try XCTUnwrap(ws.openTabs.first(where: { $0.virtualKey == closeKey })?.id)
        XCTAssertEqual(ws.closeTab(id: diffTabID), .closed)
        XCTAssertEqual(ws.focusedTab?.url?.standardized.path, regularFile.standardized.path)

        await closeGate.release(id: 1)
        await inFlightTask?.value

        XCTAssertFalse(
            ws.openTabs.contains(where: { $0.virtualKey == closeKey }),
            "Stale async diff load must NEVER reopen a closed tab"
        )
        XCTAssertNil(ws.gitWorkflow.diffSessionsByKey[closeKey])
        XCTAssertEqual(ws.focusedTab?.url?.standardized.path, regularFile.standardized.path, "Stale load must not steal focus")

        // Case 2: Rapid ignoreWhitespace toggle where older request (false) finishes AFTER newer request (true)
        let toggleGate = Gate()
        ws.gitWorkflow.diffFetcherOverride = { _, ignoreWS, _, _ in
            if !ignoreWS {
                await toggleGate.waitForRelease(id: 10)
                return .diff("diff --git a/main.swift b/main.swift\n--- a/main.swift\n+++ b/main.swift\n@@ -1 +1 @@\n-old\n+stale-ws-false\n", isTruncated: false)
            } else {
                await toggleGate.waitForRelease(id: 20)
                return .diff("diff --git a/main.swift b/main.swift\n--- a/main.swift\n+++ b/main.swift\n@@ -1 +1 @@\n-old\n+fresh-ws-true\n", isTruncated: false)
            }
        }

        let toggleKey = "diff:rapid-toggle"
        let reqOld = ws.openStructuredDiffTab(
            key: toggleKey,
            title: "Diff: main.swift",
            source: .uncommittedFile(relativePath: "main.swift", isUntracked: false),
            ignoreWhitespace: false
        )
        await toggleGate.waitUntilArrived(id: 10)

        // Rapidly toggle ignoreWhitespace -> true while false is still in flight
        let reqNew = ws.reloadDiffSession(key: toggleKey, ignoreWhitespace: true)
        await toggleGate.waitUntilArrived(id: 20)

        // Switch focus to regularFile while reload is in flight to verify reload doesn't steal focus
        if let regularTabID = ws.openTabs.first(where: { $0.url?.standardized.path == regularFile.standardized.path })?.id {
            ws.selectTab(id: regularTabID, in: .primary)
        }

        // Complete NEWER request FIRST, then complete STALE OLDER request SECOND!
        await toggleGate.release(id: 20)
        await reqNew?.value
        await toggleGate.release(id: 10)
        await reqOld?.value

        let finalSession = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[toggleKey])
        XCTAssertTrue(finalSession.ignoreWhitespace, "Stale ignoreWhitespace=false request must NOT overwrite newer ignoreWhitespace=true")
        XCTAssertTrue(finalSession.parsed.rawUnifiedDiff.contains("+fresh-ws-true"))
        XCTAssertFalse(finalSession.parsed.rawUnifiedDiff.contains("+stale-ws-false"))
        XCTAssertEqual(ws.focusedTab?.url?.standardized.path, regularFile.standardized.path, "Reload completing in background must not steal focus")
    }
}
