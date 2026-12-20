import XCTest
@testable import SwiftFlash

final class Phase3GitTests: XCTestCase {
    private var repoDir: URL!

    override func setUpWithError() throws {
        repoDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashPhase3Git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        _ = GitService.runGit(["init"], in: repoDir)
        _ = GitService.runGit(["config", "user.email", "test@example.com"], in: repoDir)
        _ = GitService.runGit(["config", "user.name", "Test User"], in: repoDir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: repoDir)
    }

    func testErrorClassificationAndSecretRedaction() {
        let authErr = "fatal: Authentication failed for 'https://alice:supersecret@example.com/repo.git' token=ghp_1234567890abcdefghij"
        let (cat, redacted) = GitErrorDiagnostics.classify(authErr)
        XCTAssertEqual(cat, .authFailed)
        XCTAssertFalse(redacted.contains("supersecret"))
        XCTAssertFalse(redacted.contains("ghp_1234567890abcdefghij"))
        XCTAssertTrue(redacted.contains("***:***"))

        XCTAssertEqual(GitErrorDiagnostics.classify("error: failed to push some refs (non-fast-forward)").category, .nonFastForward)
        XCTAssertEqual(GitErrorDiagnostics.classify("fatal: The current branch has no upstream branch.").category, .noUpstream)
        XCTAssertEqual(GitErrorDiagnostics.classify("error: The branch 'feat' is not fully merged.").category, .unmergedBranch)
        XCTAssertEqual(GitErrorDiagnostics.classify("fatal: Could not resolve host: github.com").category, .networkFailed)
        XCTAssertEqual(GitErrorDiagnostics.classify("error: Cannot delete branch checked out at '/tmp/wt'").category, .checkedOutInWorktree)
    }

    func testStashIdentityVerificationAndSpecialPaths() throws {
        let specialFile = repoDir.appendingPathComponent("目录/my file (1).txt")
        try FileManager.default.createDirectory(at: specialFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "v1\n".data(using: .utf8)!.write(to: specialFile)
        _ = GitService.runGit(["add", "--", "目录/my file (1).txt"], in: repoDir)
        _ = GitService.runGit(["commit", "-m", "initial commit"], in: repoDir)

        // Create dirty change and stash it
        try "v2\n".data(using: .utf8)!.write(to: specialFile)
        let stashRes = GitService.runGit(["stash", "push", "-m", "wip special"], in: repoDir)
        XCTAssertEqual(stashRes.exitCode, 0)

        let stashes = GitService.fetchStashList(in: repoDir)
        XCTAssertEqual(stashes.count, 1)
        XCTAssertTrue(GitService.verifyStashIdentity(stashes[0], in: repoDir))

        let forged = GitStashItem(refName: "stash@{0}", hash: "0000000000000000000000000000000000000000", subject: "bad", relativeDate: "now")
        XCTAssertFalse(GitService.verifyStashIdentity(forged, in: repoDir))
    }

    func testCommitHistoryPaginationSearchAndRenameTracking() throws {
        let baseContent = (1...12).map { "unchanged line \($0)" }.joined(separator: "\n") + "\n"
        let f1 = repoDir.appendingPathComponent("old name.txt")
        try baseContent.data(using: .utf8)!.write(to: f1)
        _ = GitService.runGit(["add", "--", "old name.txt"], in: repoDir)
        _ = GitService.runGit(["commit", "-m", "first alpha"], in: repoDir)

        let f2 = repoDir.appendingPathComponent("new name.txt")
        _ = GitService.runGit(["mv", "old name.txt", "new name.txt"], in: repoDir)
        try (baseContent + "appended\n").data(using: .utf8)!.write(to: f2)
        _ = GitService.runGit(["add", "--", "new name.txt"], in: repoDir)
        _ = GitService.runGit(["commit", "-m", "rename beta"], in: repoDir)

        let f3 = repoDir.appendingPathComponent("other.txt")
        try "x\n".data(using: .utf8)!.write(to: f3)
        _ = GitService.runGit(["add", "--", "other.txt"], in: repoDir)
        _ = GitService.runGit(["commit", "-m", "third gamma"], in: repoDir)

        // Page 1 of size 2
        let page1 = GitService.fetchCommitHistoryPage(in: repoDir, skip: 0, limit: 2)
        XCTAssertEqual(page1.items.count, 2)
        XCTAssertTrue(page1.hasMore)

        // Search by message
        let search = GitService.fetchCommitHistoryPage(in: repoDir, skip: 0, limit: 10, query: "beta")
        XCTAssertEqual(search.items.count, 1)
        XCTAssertEqual(search.items[0].subject, "rename beta")

        // Follow renames across `new name.txt`
        let fileHistory = GitService.fetchCommitHistoryPage(in: repoDir, skip: 0, limit: 10, filePath: "new name.txt", followRenames: true)
        XCTAssertEqual(fileHistory.items.count, 2)

        // Commit files parser handles rename
        let files = GitService.fetchCommitFiles(commitHash: search.items[0].hash, in: repoDir)
        XCTAssertTrue(files.contains { $0.status == "R" && $0.path == "new name.txt" })
    }

    func testSideBySideDiffParsingBinaryAndRenameDetection() {
        let diff = """
        diff --git a/a.txt b/b.txt
        similarity index 90%
        rename from a.txt
        rename to b.txt
        --- a/a.txt
        +++ b/b.txt
        @@ -1,2 +1,2 @@
         keep
        -old line
        +new line
        """
        let parsed = GitService.parseSideBySideDiff(diff)
        XCTAssertTrue(parsed.isRenamed)
        XCTAssertFalse(parsed.isBinary)
        XCTAssertEqual(parsed.hunkRowIndices.count, 1)
        let changeRow = parsed.rows.first { $0.oldKind == .deleted && $0.newKind == .added }
        XCTAssertEqual(changeRow?.oldLineNumber, 2)
        XCTAssertEqual(changeRow?.newLineNumber, 2)
        XCTAssertEqual(changeRow?.oldText, "old line")
        XCTAssertEqual(changeRow?.newText, "new line")

        let binDiff = "diff --git a/img.png b/img.png\nBinary files a/img.png and b/img.png differ\n"
        XCTAssertTrue(GitService.parseSideBySideDiff(binDiff).isBinary)
    }

    func testMergeConflictStandardDiff3AndMalformed() {
        let diff3 = """
        top
        <<<<<<< HEAD
        ours
        ||||||| base
        orig
        =======
        theirs
        >>>>>>> feature
        bottom
        """
        let parsed = GitMergeConflictParser.parse(in: diff3)
        XCTAssertFalse(parsed.hasMalformedMarkers)
        XCTAssertEqual(parsed.blocks.count, 1)
        let block = parsed.blocks[0]
        XCTAssertEqual(block.currentLines, ["ours"])
        XCTAssertEqual(block.baseLines, ["orig"])
        XCTAssertEqual(block.incomingLines, ["theirs"])

        XCTAssertEqual(GitMergeConflictParser.resolve(block: block, strategy: .keepCurrent, in: diff3), "top\nours\nbottom")
        XCTAssertEqual(GitMergeConflictParser.resolve(block: block, strategy: .keepIncoming, in: diff3), "top\ntheirs\nbottom")
        XCTAssertEqual(GitMergeConflictParser.resolve(block: block, strategy: .keepBoth, in: diff3), "top\nours\ntheirs\nbottom")

        let malformed = "<<<<<<< HEAD\nno separator or end\n"
        let bad = GitMergeConflictParser.parse(in: malformed)
        XCTAssertTrue(bad.hasMalformedMarkers)
        XCTAssertTrue(bad.blocks.isEmpty)
        XCTAssertTrue(GitMergeConflictParser.hasUnresolvedConflicts(in: malformed))
    }

    func testBranchTrackCountParsing() {
        XCTAssertEqual(GitService.parseBranchTrackCounts("[ahead 3, behind 2]").ahead, 3)
        XCTAssertEqual(GitService.parseBranchTrackCounts("[ahead 3, behind 2]").behind, 2)
        let branches = GitService.parseBranchesDetailed("refs/heads/main|main|*|abc123|origin/main|[ahead 1]")
        XCTAssertEqual(branches.count, 1)
        XCTAssertEqual(branches[0].upstream, "origin/main")
        XCTAssertEqual(branches[0].ahead, 1)
        XCTAssertEqual(branches[0].behind, 0)
    }

    func testPorcelainV2ExtractsUpstreamName() {
        let output = """
        # branch.oid abcdef1234567890
        # branch.head feature/ux-polish
        # branch.upstream origin/feature/ux-polish
        # branch.ab +2 -1
        """
        let parsed = GitService.parsePorcelainV2(output, repoTopLevel: URL(fileURLWithPath: "/tmp/repo"))
        XCTAssertEqual(parsed.branch, "feature/ux-polish")
        XCTAssertEqual(parsed.upstream, "origin/feature/ux-polish")
        XCTAssertTrue(parsed.hasUpstream)
        XCTAssertEqual(parsed.aheadCount, 2)
        XCTAssertEqual(parsed.behindCount, 1)
    }

    func testFormatRemoteURLRedactsCredentials() {
        XCTAssertEqual(
            GitService.formatRemoteURLForDisplay("https://user:ghp_secret1234567890abcdef@github.com/org/repo.git"),
            "github.com/org/repo"
        )
        XCTAssertEqual(
            GitService.formatRemoteURLForDisplay("git@github.com:org/repo.git"),
            "github.com/org/repo"
        )
        XCTAssertEqual(
            GitService.formatRemoteURLForDisplay("https://github.com/org/repo.git"),
            "github.com/org/repo"
        )
    }

    func testResolvePushTargetInfoLocalBareRepoScenarios() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("SwiftFlashPushTarget-\(UUID().uuidString)")
        let bare = base.appendingPathComponent("origin.git")
        let repo = base.appendingPathComponent("work")
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func git(_ args: [String], in dir: URL) {
            let res = GitService.runGit(args, in: dir)
            XCTAssertEqual(res.exitCode, 0, "git \(args.joined(separator: " ")) failed: \(res.stderr)")
        }

        git(["init", "--bare", "-b", "main"], in: bare)
        git(["init", "-b", "main"], in: repo)
        git(["config", "user.email", "test@swiftflash.local"], in: repo)
        git(["config", "user.name", "Test User"], in: repo)
        git(["remote", "add", "origin", bare.path], in: repo)

        let file = repo.appendingPathComponent("README.md")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        git(["add", "README.md"], in: repo)
        git(["commit", "-m", "initial commit"], in: repo)
        // Push once to local bare temp repo only to establish tracking ref for subsequent offline checks.
        git(["push", "-u", "origin", "main"], in: repo)

        try "second\n".write(to: file, atomically: true, encoding: .utf8)
        git(["add", "README.md"], in: repo)
        git(["commit", "-m", "feat: add second line"], in: repo)

        // Scenario 1: Tracked branch ahead by 1.
        let trackedRaw = GitService.runGit(["status", "--porcelain=v2", "--branch"], in: repo).stdout
        let trackedParsed = GitService.parsePorcelainV2(trackedRaw, repoTopLevel: repo)
        let trackedInfo = GitService.resolvePushTargetInfo(parsed: trackedParsed, in: repo)
        XCTAssertEqual(trackedInfo.displayTarget, "origin/main")
        XCTAssertEqual(trackedInfo.remoteName, "origin")
        XCTAssertEqual(trackedInfo.remoteBranch, "main")
        XCTAssertFalse(trackedInfo.willSetUpstream)
        XCTAssertTrue(trackedInfo.canPushDirectly)
        XCTAssertEqual(trackedInfo.aheadCommits.count, 1)
        XCTAssertEqual(trackedInfo.aheadCommits.first?.subject, "feat: add second line")

        // Scenario 2: New branch with slash, no upstream yet -> falls back to origin/<branch> with -u.
        git(["checkout", "-b", "feature/ux-polish"], in: repo)
        let newBranchRaw = GitService.runGit(["status", "--porcelain=v2", "--branch"], in: repo).stdout
        let newBranchParsed = GitService.parsePorcelainV2(newBranchRaw, repoTopLevel: repo)
        let newBranchInfo = GitService.resolvePushTargetInfo(parsed: newBranchParsed, in: repo)
        XCTAssertEqual(newBranchInfo.displayTarget, "origin/feature/ux-polish")
        XCTAssertTrue(newBranchInfo.willSetUpstream)
        XCTAssertTrue(newBranchInfo.canPushDirectly)
        XCTAssertEqual(newBranchInfo.aheadCommits.count, 1)

        // Scenario 3: Multiple remotes without upstream and no origin -> unavailableReasonKey set.
        git(["remote", "rename", "origin", "upstream"], in: repo)
        git(["remote", "add", "mirror", bare.path], in: repo)
        let multiRemoteInfo = GitService.resolvePushTargetInfo(parsed: newBranchParsed, in: repo)
        XCTAssertFalse(multiRemoteInfo.canPushDirectly)
        XCTAssertEqual(multiRemoteInfo.unavailableReasonKey, "git.push.multipleRemotesNoUpstream")

        // Scenario 4: Detached HEAD -> unavailableReasonKey set.
        git(["checkout", "--detach", "HEAD"], in: repo)
        let detachedRaw = GitService.runGit(["status", "--porcelain=v2", "--branch"], in: repo).stdout
        let detachedParsed = GitService.parsePorcelainV2(detachedRaw, repoTopLevel: repo)
        let detachedInfo = GitService.resolvePushTargetInfo(parsed: detachedParsed, in: repo)
        XCTAssertTrue(detachedInfo.isDetached)
        XCTAssertFalse(detachedInfo.canPushDirectly)
        XCTAssertEqual(detachedInfo.unavailableReasonKey, "git.push.detachedHead")

        // Scenario 5: Split upstream ref with slash in branch name and remote name.
        let split = GitService.splitUpstreamRef("my-remote/feature/nested/branch", remotes: ["origin", "my-remote"])
        XCTAssertEqual(split.remoteName, "my-remote")
        XCTAssertEqual(split.remoteBranch, "feature/nested/branch")
    }
}
