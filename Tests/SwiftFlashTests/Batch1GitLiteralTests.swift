import XCTest
@testable import SwiftFlash

final class Batch1GitLiteralTests: XCTestCase {
    private var repoDir: URL!

    private let specialFilenames: [String] = [
        "*.txt",
        "[a].txt",
        ":colon.txt",
        "-dash.txt",
        "中文.txt",
        "a b.txt"
    ]

    private let siblingFilenames: [String] = [
        "keep.txt",
        "a.txt"
    ]

    override func setUpWithError() throws {
        repoDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashBatch1GitLiteral-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        XCTAssertEqual(GitService.runGit(["init"], in: repoDir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@example.com"], in: repoDir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "Test User"], in: repoDir).exitCode, 0)
    }

    override func tearDownWithError() throws {
        if let repoDir {
            try? FileManager.default.removeItem(at: repoDir)
        }
    }

    // MARK: - Helpers

    private struct FileByteSnapshot: Equatable {
        let worktree: Data?
        let index: Data?
    }

    @discardableResult
    private func writeBytes(_ text: String, to relPath: String) throws -> Data {
        let data = Data(text.utf8)
        let url = repoDir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return data
    }

    private func readWorktreeBytes(_ relPath: String) -> Data? {
        try? Data(contentsOf: repoDir.appendingPathComponent(relPath))
    }

    private func readAllIndexOIDs() -> [String: String] {
        let ls = GitService.runGit(["--no-optional-locks", "ls-files", "-s", "-z"], in: repoDir)
        guard ls.exitCode == 0 else { return [:] }
        var map: [String: String] = [:]
        for entry in ls.stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            guard let tabIdx = entry.firstIndex(of: "\t") else { continue }
            let path = String(entry[entry.index(after: tabIdx)...])
            let meta = entry[..<tabIdx].split(separator: " ")
            if meta.count >= 2 {
                map[path] = String(meta[1])
            }
        }
        return map
    }

    private func readIndexBytes(_ relPath: String) -> Data? {
        let ls = GitService.runGit(
            ["--no-optional-locks", "ls-files", "-s", "-z", "--", relPath],
            in: repoDir,
            literalPathspecs: true
        )
        guard ls.exitCode == 0, !ls.stdout.isEmpty else { return nil }
        guard let entry = ls.stdout.split(separator: "\0", omittingEmptySubsequences: true).first,
              let tabIdx = entry.firstIndex(of: "\t") else {
            return nil
        }
        let pathPart = String(entry[entry.index(after: tabIdx)...])
        guard pathPart == relPath else { return nil }
        let meta = entry[..<tabIdx].split(separator: " ")
        guard meta.count >= 2 else { return nil }
        let blob = GitService.runGit(["--no-optional-locks", "cat-file", "blob", String(meta[1])], in: repoDir)
        guard blob.exitCode == 0 else { return nil }
        return blob.stdoutData
    }

    private func captureSnapshots(for paths: [String]) -> [String: FileByteSnapshot] {
        let indexOIDs = readAllIndexOIDs()
        var blobCache: [String: Data] = [:]
        var result: [String: FileByteSnapshot] = [:]
        for path in paths {
            let indexData: Data?
            if let oid = indexOIDs[path] {
                if let cached = blobCache[oid] {
                    indexData = cached
                } else {
                    let blob = GitService.runGit(["--no-optional-locks", "cat-file", "blob", oid], in: repoDir)
                    let data = blob.exitCode == 0 ? blob.stdoutData : nil
                    if let data { blobCache[oid] = data }
                    indexData = data
                }
            } else {
                indexData = nil
            }
            result[path] = FileByteSnapshot(
                worktree: readWorktreeBytes(path),
                index: indexData
            )
        }
        return result
    }

    private func assertSnapshotsUnchanged(
        _ expected: [String: FileByteSnapshot],
        excluding target: String,
        context: String
    ) {
        let current = captureSnapshots(for: Array(expected.keys))
        for (path, snapshot) in expected where path != target {
            XCTAssertEqual(
                current[path]?.worktree,
                snapshot.worktree,
                "[\(context)] Worktree bytes of sibling '\(path)' changed when operating on '\(target)'"
            )
            XCTAssertEqual(
                current[path]?.index,
                snapshot.index,
                "[\(context)] Index bytes of sibling '\(path)' changed when operating on '\(target)'"
            )
        }
    }

    private func gitAddLiteral(_ paths: [String]) {
        let res = GitService.runGit(["add", "--"] + paths, in: repoDir, literalPathspecs: true)
        XCTAssertEqual(res.exitCode, 0, "setup add failed: \(res.stderr)")
    }

    private func gitCommit(_ message: String) {
        let res = GitService.runGit(["commit", "-m", message], in: repoDir)
        XCTAssertEqual(res.exitCode, 0, "setup commit failed: \(res.stderr)")
    }

    // MARK: - 1. Command Scope & Effective Arguments

    func testEffectiveArgumentsLiteralPathspecsScope() {
        // Explicit literal pathspecs for exact file operations
        XCTAssertEqual(
            GitService.effectiveGitArguments(["add", "--", "*.txt"], literalPathspecs: true),
            ["--literal-pathspecs", "add", "--", "*.txt"]
        )
        // Edge case: file literally named `--literal-pathspecs` after `--` must still prepend the global option
        XCTAssertEqual(
            GitService.effectiveGitArguments(["add", "--", "--literal-pathspecs"], literalPathspecs: true),
            ["--literal-pathspecs", "add", "--", "--literal-pathspecs"]
        )
        // Does not duplicate when already present before `--`
        XCTAssertEqual(
            GitService.effectiveGitArguments(["--literal-pathspecs", "add", "--", "*.txt"], literalPathspecs: true),
            ["--literal-pathspecs", "add", "--", "*.txt"]
        )

        // Implicit literal pathspecs for exact file-scoped log/diff/show queries
        XCTAssertEqual(
            GitService.effectiveGitArguments(["--no-optional-locks", "log", "--follow", "--", "*.txt"]),
            ["--literal-pathspecs", "--no-optional-locks", "log", "--follow", "--", "*.txt"]
        )
        XCTAssertEqual(
            GitService.effectiveGitArguments(["--no-optional-locks", "diff", "HEAD", "--", ":colon.txt"]),
            ["--literal-pathspecs", "--no-optional-locks", "diff", "HEAD", "--", ":colon.txt"]
        )
        XCTAssertEqual(
            GitService.effectiveGitArguments(["--no-optional-locks", "show", "--patch", "HEAD", "--", "[a].txt"]),
            ["--literal-pathspecs", "--no-optional-locks", "show", "--patch", "HEAD", "--", "[a].txt"]
        )

        // Preserve "all files" and non-pathspec commands untouched
        let unchangedCommands: [[String]] = [
            ["add", "-A"],
            ["add", "-u"],
            ["reset", "-q", "HEAD"],
            ["rm", "-r", "--cached", "-q", "."],
            ["checkout", "--", "."],
            ["clean", "-fd"],
            ["--no-optional-locks", "diff", "HEAD"],
            ["--no-optional-locks", "diff", "--cached"],
            ["--no-optional-locks", "diff", "HEAD", "--", "."],
            ["--no-optional-locks", "log", "-n", "40"],
            ["push", "-u", "--", "origin", "main"],
            ["checkout", "-b", "--", "feature/foo"],
            ["branch", "-d", "--", "feature/foo"]
        ]
        for cmd in unchangedCommands {
            XCTAssertEqual(
                GitService.effectiveGitArguments(cmd),
                cmd,
                "Command should preserve original scope without --literal-pathspecs: \(cmd)"
            )
        }
    }

    // MARK: - 2. Stage & Unstage (With HEAD)

    func testStageAndUnstageWithHeadIsolateAllSpecialFilenamesByteForByte() throws {
        let allFiles = specialFilenames + siblingFilenames
        for name in allFiles {
            try writeBytes("head-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        gitCommit("initial commit")

        // Give every file distinct staged bytes and distinct worktree bytes.
        for name in allFiles {
            try writeBytes("staged-v1-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        for name in allFiles {
            try writeBytes("worktree-v2-\(name)\n", to: name)
        }

        for target in specialFilenames {
            let beforeStage = captureSnapshots(for: allFiles)
            let stageRes = GitService.stageFiles([target], in: repoDir)
            XCTAssertEqual(stageRes.exitCode, 0, "stageFiles('\(target)') failed: \(stageRes.stderr)")
            XCTAssertEqual(readIndexBytes(target), Data("worktree-v2-\(target)\n".utf8))
            assertSnapshotsUnchanged(beforeStage, excluding: target, context: "stageWithHead:\(target)")

            let beforeUnstage = captureSnapshots(for: allFiles)
            let unstageRes = GitService.unstageFiles([target], hasHead: true, in: repoDir)
            XCTAssertEqual(unstageRes.exitCode, 0, "unstageFiles('\(target)') failed: \(unstageRes.stderr)")
            XCTAssertEqual(readIndexBytes(target), Data("head-\(target)\n".utf8))
            XCTAssertEqual(readWorktreeBytes(target), Data("worktree-v2-\(target)\n".utf8))
            assertSnapshotsUnchanged(beforeUnstage, excluding: target, context: "unstageWithHead:\(target)")

            // Restore target staged state before next iteration
            try writeBytes("staged-v1-\(target)\n", to: target)
            gitAddLiteral([target])
            try writeBytes("worktree-v2-\(target)\n", to: target)
        }
    }

    // MARK: - 3. Stage & Unstage (Unborn Repo / No HEAD)

    func testStageAndUnstageWithoutHeadIsolateAllSpecialFilenamesByteForByte() throws {
        let allFiles = specialFilenames + siblingFilenames
        for name in allFiles {
            try writeBytes("unborn-\(name)\n", to: name)
        }
        // Keep siblings staged so unstage (`rm --cached`) is proven not to touch staged siblings either.
        gitAddLiteral(siblingFilenames)

        for target in specialFilenames {
            let beforeStage = captureSnapshots(for: allFiles)
            let stageRes = GitService.stageFiles([target], in: repoDir)
            XCTAssertEqual(stageRes.exitCode, 0, "unborn stageFiles('\(target)') failed: \(stageRes.stderr)")
            XCTAssertEqual(readIndexBytes(target), Data("unborn-\(target)\n".utf8))
            assertSnapshotsUnchanged(beforeStage, excluding: target, context: "unbornStage:\(target)")

            let beforeUnstage = captureSnapshots(for: allFiles)
            let unstageRes = GitService.unstageFiles([target], hasHead: false, in: repoDir)
            XCTAssertEqual(unstageRes.exitCode, 0, "unborn unstageFiles('\(target)') failed: \(unstageRes.stderr)")
            XCTAssertNil(readIndexBytes(target), "'\(target)' should be removed from index after unborn unstage")
            XCTAssertEqual(readWorktreeBytes(target), Data("unborn-\(target)\n".utf8))
            assertSnapshotsUnchanged(beforeUnstage, excluding: target, context: "unbornUnstage:\(target)")
        }
    }

    // MARK: - 4. Untracked Clean Dry-Run & Discard Isolation

    func testUntrackedCleanDryRunAndDiscardIsolateAllSpecialFilenamesByteForByte() throws {
        try writeBytes("seed\n", to: "seed.txt")
        gitAddLiteral(["seed.txt"])
        gitCommit("seed")

        // Stage a sibling modification to ensure index stays untouched too.
        try writeBytes("staged-seed\n", to: "seed.txt")
        gitAddLiteral(["seed.txt"])
        try writeBytes("worktree-seed\n", to: "seed.txt")

        let allTrackedAndUntracked = ["seed.txt"] + specialFilenames + siblingFilenames
        for name in specialFilenames + siblingFilenames {
            try writeBytes("untracked-\(name)\n", to: name)
        }

        // First verify the raw bug condition in isolation (without literalPathspecs, clean -nd -- *.txt leaks siblings)
        let rawDryRun = GitService.runGit(["clean", "-nd", "--", "*.txt"], in: repoDir, literalPathspecs: false)
        XCTAssertEqual(rawDryRun.exitCode, 0)
        XCTAssertTrue(
            rawDryRun.stdout.contains("Would remove keep.txt"),
            "Sanity check: raw git clean without --literal-pathspecs expands *.txt to siblings"
        )

        for target in specialFilenames {
            let beforeDryRun = captureSnapshots(for: allTrackedAndUntracked)

            // Safe dry-run verification first
            let dryRun = GitService.previewCleanUntrackedFile(relativePath: target, in: repoDir)
            XCTAssertEqual(dryRun.exitCode, 0, "previewCleanUntrackedFile('\(target)') failed: \(dryRun.stderr)")
            let dryRunLines = dryRun.stdout
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { !$0.isEmpty }
            XCTAssertEqual(
                dryRunLines.count,
                1,
                "Dry-run clean for '\(target)' must list ONLY 1 entry, got: \(dryRunLines)"
            )
            XCTAssertTrue(dryRunLines[0].hasPrefix("Would remove "), "Unexpected dry-run line: \(dryRunLines[0])")
            // Dry-run must not delete anything
            XCTAssertEqual(captureSnapshots(for: allTrackedAndUntracked), beforeDryRun)

            // Actual single-file untracked discard (`clean -fd` with `--literal-pathspecs`)
            let discardRes = GitService.discardFileChanges(
                relativePath: target,
                isUntracked: true,
                indexStatus: "?",
                isStaged: false,
                in: repoDir
            )
            XCTAssertEqual(discardRes.exitCode, 0, "discard untracked '\(target)' failed: \(discardRes.stderr)")
            XCTAssertNil(readWorktreeBytes(target), "Untracked target '\(target)' should be removed")
            assertSnapshotsUnchanged(beforeDryRun, excluding: target, context: "discardUntracked:\(target)")
        }

        // Recreate check: sibling files keep.txt & a.txt must still exist intact
        XCTAssertEqual(readWorktreeBytes("keep.txt"), Data("untracked-keep.txt\n".utf8))
        XCTAssertEqual(readWorktreeBytes("a.txt"), Data("untracked-a.txt\n".utf8))
    }

    // MARK: - 5. Discard Tracked (Unstaged, Staged Modified, Newly Added Staged)

    func testDiscardTrackedAndAddedFilesIsolateAllSpecialFilenamesByteForByte() throws {
        let allFiles = specialFilenames + siblingFilenames
        for name in allFiles {
            try writeBytes("head-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        gitCommit("base")

        // 5a. Discard unstaged modification (`checkout -- <target>`)
        for name in allFiles {
            try writeBytes("staged-a-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        for name in allFiles {
            try writeBytes("unstaged-b-\(name)\n", to: name)
        }

        for target in specialFilenames {
            let before = captureSnapshots(for: allFiles)
            let res = GitService.discardFileChanges(
                relativePath: target,
                isUntracked: false,
                indexStatus: " ",
                isStaged: false,
                in: repoDir
            )
            XCTAssertEqual(res.exitCode, 0, "unstaged discard '\(target)' failed: \(res.stderr)")
            XCTAssertEqual(readWorktreeBytes(target), Data("staged-a-\(target)\n".utf8))
            XCTAssertEqual(readIndexBytes(target), Data("staged-a-\(target)\n".utf8))
            assertSnapshotsUnchanged(before, excluding: target, context: "discardUnstaged:\(target)")
        }

        // 5b. Discard staged + modified file (`reset -q HEAD` then `checkout`)
        for name in allFiles {
            try writeBytes("staged-c-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        for name in allFiles {
            try writeBytes("worktree-d-\(name)\n", to: name)
        }

        for target in specialFilenames {
            let before = captureSnapshots(for: allFiles)
            let res = GitService.discardFileChanges(
                relativePath: target,
                isUntracked: false,
                indexStatus: "M",
                isStaged: true,
                in: repoDir
            )
            XCTAssertEqual(res.exitCode, 0, "staged discard '\(target)' failed: \(res.stderr)")
            XCTAssertEqual(readWorktreeBytes(target), Data("head-\(target)\n".utf8))
            XCTAssertEqual(readIndexBytes(target), Data("head-\(target)\n".utf8))
            assertSnapshotsUnchanged(before, excluding: target, context: "discardStaged:\(target)")
        }

        // 5c. Discard newly added staged files (`indexStatus == "A"`, `rm -f`)
        let addedSpecials = [
            "new-*.txt",
            "new-[a].txt",
            ":new-colon.txt",
            "-new-dash.txt",
            "新建中文.txt",
            "new space.txt"
        ]
        let addedSiblings = ["new-keep.txt", "new-a.txt"]
        let allAdded = addedSpecials + addedSiblings
        for name in allAdded {
            try writeBytes("added-\(name)\n", to: name)
        }
        gitAddLiteral(allAdded)

        let trackedSet = allFiles + allAdded
        for target in addedSpecials {
            let before = captureSnapshots(for: trackedSet)
            let res = GitService.discardFileChanges(
                relativePath: target,
                isUntracked: false,
                indexStatus: "A",
                isStaged: true,
                in: repoDir
            )
            XCTAssertEqual(res.exitCode, 0, "discard added '\(target)' failed: \(res.stderr)")
            XCTAssertNil(readWorktreeBytes(target))
            XCTAssertNil(readIndexBytes(target))
            assertSnapshotsUnchanged(before, excluding: target, context: "discardAdded:\(target)")
        }
    }

    // MARK: - 6. Staged-File Discard Stops Immediately When Reset Fails

    func testStagedFileDiscardStopsImmediatelyWhenResetFails() throws {
        try writeBytes("head-v1\n", to: "*.txt")
        try writeBytes("keep-v1\n", to: "keep.txt")
        gitAddLiteral(["*.txt", "keep.txt"])
        gitCommit("initial")

        try writeBytes("staged-v2\n", to: "*.txt")
        gitAddLiteral(["*.txt"])
        try writeBytes("worktree-v3\n", to: "*.txt")

        // Case A: Real git failure via `.git/index.lock`
        let lockURL = repoDir.appendingPathComponent(".git/index.lock")
        try Data("locked".utf8).write(to: lockURL)
        defer { try? FileManager.default.removeItem(at: lockURL) }

        var recordedCommandsA: [[String]] = []
        let lockRes = GitService.discardFileChanges(
            relativePath: "*.txt",
            isUntracked: false,
            indexStatus: "M",
            isStaged: true,
            in: repoDir
        ) { args, dir, literal in
            recordedCommandsA.append(args)
            XCTAssertTrue(literal)
            return GitService.runGit(args, in: dir, literalPathspecs: literal)
        }

        XCTAssertNotEqual(lockRes.exitCode, 0, "Expected reset to fail while index.lock exists")
        XCTAssertEqual(recordedCommandsA, [["reset", "-q", "HEAD", "--", "*.txt"]], "Must NOT proceed to checkout when reset fails")
        try? FileManager.default.removeItem(at: lockURL)
        XCTAssertEqual(readWorktreeBytes("*.txt"), Data("worktree-v3\n".utf8), "Worktree edits must remain intact after reset failure")
        XCTAssertEqual(readIndexBytes("*.txt"), Data("staged-v2\n".utf8), "Index must remain intact after reset failure")

        // Case B: Even when checkout WOULD succeed (no lock file) and overwrite worktree-v3 with staged-v2,
        // a failed reset must stop immediately and return the reset error.
        var recordedCommandsB: [[String]] = []
        let simulatedRes = GitService.discardFileChanges(
            relativePath: "*.txt",
            isUntracked: false,
            indexStatus: "M",
            isStaged: true,
            in: repoDir
        ) { args, dir, literal in
            recordedCommandsB.append(args)
            if args.first == "reset" {
                return ProcessRunResult(
                    exitCode: 128,
                    stdoutData: Data(),
                    stderrData: Data("fatal: simulated reset failure".utf8),
                    timedOut: false
                )
            }
            return GitService.runGit(args, in: dir, literalPathspecs: literal)
        }

        XCTAssertEqual(simulatedRes.exitCode, 128)
        XCTAssertTrue(simulatedRes.stderr.contains("simulated reset failure"))
        XCTAssertEqual(recordedCommandsB, [["reset", "-q", "HEAD", "--", "*.txt"]])
        XCTAssertEqual(readWorktreeBytes("*.txt"), Data("worktree-v3\n".utf8), "checkout must NOT have overwritten worktree-v3 with staged-v2")
        XCTAssertEqual(readIndexBytes("*.txt"), Data("staged-v2\n".utf8))

        // Case C: Timeout during reset must also stop immediately.
        var recordedCommandsC: [[String]] = []
        let timeoutRes = GitService.discardFileChanges(
            relativePath: "*.txt",
            isUntracked: false,
            indexStatus: "M",
            isStaged: true,
            in: repoDir
        ) { args, _, _ in
            recordedCommandsC.append(args)
            return ProcessRunResult(exitCode: 0, stdoutData: Data(), stderrData: Data(), timedOut: true)
        }
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertEqual(recordedCommandsC, [["reset", "-q", "HEAD", "--", "*.txt"]])
    }

    // MARK: - 7. Hunk Queries Isolation

    func testUnstagedAndStagedHunkQueriesIsolateLiteralFilenames() throws {
        let allFiles = specialFilenames + siblingFilenames
        for name in allFiles {
            try writeBytes("base-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        gitCommit("initial commit")

        for name in allFiles {
            try writeBytes("staged-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        for name in allFiles {
            try writeBytes("worktree-\(name)\n", to: name)
        }

        for target in specialFilenames {
            let unstaged = GitService.fetchUnstagedDiffHunks(relativePath: target, in: repoDir)
            XCTAssertEqual(unstaged.count, 1, "Expected exactly 1 unstaged hunk for literal '\(target)', got \(unstaged.count)")
            XCTAssertTrue(
                unstaged.first?.bodyLines.contains("+worktree-\(target)") == true,
                "Expected unstaged hunk for '\(target)' to contain its own edit, got \(unstaged)"
            )

            let staged = GitService.fetchStagedDiffHunks(relativePath: target, in: repoDir)
            XCTAssertEqual(staged.count, 1, "Expected exactly 1 staged hunk for literal '\(target)', got \(staged.count)")
            XCTAssertTrue(
                staged.first?.bodyLines.contains("+staged-\(target)") == true,
                "Expected staged hunk for '\(target)' to contain its own edit, got \(staged)"
            )
        }
    }

    // MARK: - 8. Commit History File Filter Isolation

    func testCommitHistoryFileFilterIsolatesLiteralFilenames() throws {
        for name in siblingFilenames {
            try writeBytes("sibling-\(name)\n", to: name)
        }
        gitAddLiteral(siblingFilenames)
        gitCommit("sibling commit")

        for name in specialFilenames {
            try writeBytes("special-\(name)\n", to: name)
        }
        gitAddLiteral(specialFilenames)
        gitCommit("special commit")

        for target in specialFilenames {
            let page = GitService.fetchCommitHistoryPage(
                in: repoDir,
                skip: 0,
                limit: 10,
                filePath: target,
                followRenames: true
            )
            XCTAssertEqual(
                page.items.map(\.subject),
                ["special commit"],
                "History filter for literal '\(target)' should only match 'special commit', got \(page.items.map(\.subject))"
            )

            // Also test author/query search path with file filter
            let authorFiltered = GitService.fetchCommitHistoryPage(
                in: repoDir,
                skip: 0,
                limit: 10,
                query: "Test User",
                filePath: target,
                followRenames: true
            )
            XCTAssertEqual(
                authorFiltered.items.map(\.subject),
                ["special commit"],
                "Author-filtered history for literal '\(target)' leaked siblings: \(authorFiltered.items.map(\.subject))"
            )
        }
    }

    // MARK: - 9. File Diff Isolation & "All Files" Scope Preserved

    func testFileDiffAndShowQueriesIsolateLiteralFilenamesAndPreserveAllFilesScope() throws {
        let allFiles = specialFilenames + siblingFilenames
        for name in allFiles {
            try writeBytes("v1-\(name)\n", to: name)
        }
        gitAddLiteral(allFiles)
        gitCommit("v1")

        for name in allFiles {
            try writeBytes("v2-\(name)\n", to: name)
        }

        // Single-file diff & commit show queries through GitService.runGit isolate each literal filename
        for target in specialFilenames {
            let diffRes = GitService.runGit(
                ["--no-optional-locks", "-c", "core.quotepath=false", "diff", "HEAD", "--", target],
                in: repoDir
            )
            XCTAssertEqual(diffRes.exitCode, 0, "diff failed for '\(target)': \(diffRes.stderr)")
            let diffHeaders = diffRes.stdout
                .split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("diff --git ") }
            XCTAssertEqual(diffHeaders.count, 1, "Single-file diff for '\(target)' leaked siblings: \(diffHeaders)")
            XCTAssertTrue(diffRes.stdout.contains("+v2-\(target)"))

            let showRes = GitService.runGit(
                ["--no-optional-locks", "-c", "core.quotepath=false", "show", "--patch", "HEAD", "--", target],
                in: repoDir
            )
            XCTAssertEqual(showRes.exitCode, 0, "show failed for '\(target)': \(showRes.stderr)")
            let showHeaders = showRes.stdout
                .split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("diff --git ") }
            XCTAssertEqual(showHeaders.count, 1, "Single-file show for '\(target)' leaked siblings: \(showHeaders)")
            XCTAssertTrue(showRes.stdout.contains("+v1-\(target)"))
        }

        // Untracked file diff via GitService.fetchDiffOutput
        try writeBytes("untracked-star\n", to: "extra-*.txt")
        let untrackedDiff = GitService.fetchDiffOutput(
            source: .uncommittedFile(relativePath: "extra-*.txt", isUntracked: true),
            ignoreWhitespace: false,
            hasHead: true,
            in: repoDir
        )
        XCTAssertTrue(untrackedDiff.contains("+untracked-star"))
        XCTAssertFalse(untrackedDiff.contains("keep.txt"))

        // Preserve "all files" scope: `add -A` stages all, `reset -q HEAD` unstages all, `checkout -- .` restores all, `clean -fd` removes untracked
        XCTAssertEqual(GitService.runGit(["add", "-A"], in: repoDir).exitCode, 0)
        XCTAssertEqual(readIndexBytes("keep.txt"), Data("v2-keep.txt\n".utf8))
        XCTAssertEqual(readIndexBytes("extra-*.txt"), Data("untracked-star\n".utf8))

        XCTAssertEqual(GitService.runGit(["reset", "-q", "HEAD"], in: repoDir).exitCode, 0)
        XCTAssertEqual(readIndexBytes("keep.txt"), Data("v1-keep.txt\n".utf8))
        XCTAssertNil(readIndexBytes("extra-*.txt"))

        XCTAssertEqual(GitService.runGit(["checkout", "--", "."], in: repoDir).exitCode, 0)
        XCTAssertEqual(readWorktreeBytes("keep.txt"), Data("v1-keep.txt\n".utf8))
        XCTAssertEqual(readWorktreeBytes("*.txt"), Data("v1-*.txt\n".utf8))

        XCTAssertEqual(GitService.runGit(["clean", "-fd"], in: repoDir).exitCode, 0)
        XCTAssertNil(readWorktreeBytes("extra-*.txt"))
    }

    // MARK: - 10. WorkspaceState Stage & Unstage Integration

    @MainActor
    func testWorkspaceStageAndUnstageSingleAndMultiFilesIsolateSiblings() async throws {
        try writeBytes("seed\n", to: "seed.txt")
        gitAddLiteral(["seed.txt"])
        gitCommit("seed")

        let expectedKeep = try writeBytes("keep-untracked\n", to: "keep.txt")
        let expectedA = try writeBytes("a-untracked\n", to: "a.txt")
        let expectedChinese = try writeBytes("chinese-untracked\n", to: "中文.txt")
        let expectedStar = try writeBytes("star-untracked\n", to: "*.txt")
        let expectedBracket = try writeBytes("bracket-untracked\n", to: "[a].txt")

        let suite = "Batch1GitLiteralTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let ws = WorkspaceState(initialURL: repoDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repoDir.resolvingSymlinksInPath().standardized
        ws.gitRepoTopLevelOwnerRootPath = ws.rootURL.standardized.path
        ws.lastCommitShortHash = "1234567"

        func waitForGitIdle() async throws {
            for _ in 0..<200 {
                if !ws.isGitOperationInProgress { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("Timed out waiting for git operation to finish")
        }

        func makeItem(_ relPath: String, staged: Bool = false) -> GitChangedFileItem {
            GitChangedFileItem(
                id: relPath,
                url: repoDir.appendingPathComponent(relPath),
                relativePath: relPath,
                fileName: (relPath as NSString).lastPathComponent,
                indexStatus: staged ? "A" : "?",
                worktreeStatus: staged ? " " : "?",
                isStaged: staged,
                hasUnstagedChanges: !staged,
                isUntracked: !staged,
                displayStatus: staged ? "A" : "?"
            )
        }

        // Single-file stage `*.txt`
        ws.stageGitFile(makeItem("*.txt"))
        try await waitForGitIdle()

        XCTAssertEqual(readIndexBytes("*.txt"), expectedStar)
        XCTAssertNil(readIndexBytes("keep.txt"), "keep.txt must NOT be staged when staging literal *.txt")
        XCTAssertNil(readIndexBytes("a.txt"), "a.txt must NOT be staged when staging literal *.txt")
        XCTAssertNil(readIndexBytes("中文.txt"), "中文.txt must NOT be staged when staging literal *.txt")
        XCTAssertNil(readIndexBytes("[a].txt"), "[a].txt must NOT be staged when staging literal *.txt")

        // Multi-file stage `["[a].txt"]` must not stage `a.txt`
        ws.stageGitFiles([makeItem("[a].txt")])
        try await waitForGitIdle()

        XCTAssertEqual(readIndexBytes("[a].txt"), expectedBracket)
        XCTAssertNil(readIndexBytes("a.txt"), "a.txt must NOT be staged when staging literal [a].txt")

        // Single-file unstage `*.txt` must leave `[a].txt` staged and all siblings untouched
        ws.unstageGitFile(makeItem("*.txt", staged: true))
        try await waitForGitIdle()

        XCTAssertNil(readIndexBytes("*.txt"))
        XCTAssertEqual(readIndexBytes("[a].txt"), expectedBracket)
        XCTAssertEqual(readWorktreeBytes("keep.txt"), expectedKeep)
        XCTAssertEqual(readWorktreeBytes("a.txt"), expectedA)
        XCTAssertEqual(readWorktreeBytes("中文.txt"), expectedChinese)

        // Multi-file unstage `["[a].txt"]`
        ws.unstageGitFiles([makeItem("[a].txt", staged: true)])
        try await waitForGitIdle()

        XCTAssertNil(readIndexBytes("[a].txt"))
        XCTAssertEqual(readWorktreeBytes("keep.txt"), expectedKeep)
        XCTAssertEqual(readWorktreeBytes("a.txt"), expectedA)
        XCTAssertEqual(readWorktreeBytes("中文.txt"), expectedChinese)
    }
}
