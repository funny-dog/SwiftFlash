import Foundation
import XCTest
@testable import SwiftFlash

@MainActor
final class Phase1StabilityRegressionTests: XCTestCase {
    private var createdTempDirs: [URL] = []
    private var createdSuites: [String] = []

    override func tearDown() async throws {
        let fm = FileManager.default
        for dir in createdTempDirs {
            try? fm.removeItem(at: dir)
        }
        createdTempDirs.removeAll()
        for suite in createdSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        createdSuites.removeAll()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-p1-\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        createdTempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.tests.p1.\(UUID().uuidString)"
        createdSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func initGitRepo(at dir: URL) throws {
        XCTAssertEqual(GitService.runGit(["init"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@swiftflash.dev"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "SwiftFlash Test"], in: dir).exitCode, 0)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    // MARK: - P0-01: Git Repo Top-Level Isolation

    func testSwitchGitReposIsolatesTopLevelChangesAndDrafts() async throws {
        let repoA = try makeTempDir("repoA")
        let repoB = try makeTempDir("repoB")
        try initGitRepo(at: repoA)
        try initGitRepo(at: repoB)

        try "alpha\n".write(to: repoA.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "a.txt"], in: repoA).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init A"], in: repoA).exitCode, 0)
        try "alpha-dirty\n".write(to: repoA.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        try "beta\n".write(to: repoB.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "b.txt"], in: repoB).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init B"], in: repoB).exitCode, 0)
        try "beta-dirty\n".write(to: repoB.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: repoA, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        let loadedA = await waitUntil {
            ws.verifiedGitRepoTopLevel()?.path == repoA.resolvingSymlinksInPath().standardized.path
                && ws.gitChanges.contains(where: { $0.relativePath == "a.txt" })
        }
        XCTAssertTrue(loadedA)
        ws.gitCommitMessage = "draft for repo A"

        ws.switchProject(to: repoB)
        // Immediately after switching, old repo A state must be invalidated.
        XCTAssertNil(ws.verifiedGitRepoTopLevel())
        XCTAssertEqual(ws.gitCommitMessage, "")
        XCTAssertTrue(ws.gitChanges.isEmpty)

        let loadedB = await waitUntil {
            ws.verifiedGitRepoTopLevel()?.path == repoB.resolvingSymlinksInPath().standardized.path
                && ws.gitChanges.contains(where: { $0.relativePath == "b.txt" })
        }
        XCTAssertTrue(loadedB)
        let bChange = try XCTUnwrap(ws.gitChanges.first(where: { $0.relativePath == "b.txt" }))
        XCTAssertEqual(
            bChange.url.resolvingSymlinksInPath().standardized.path,
            repoB.appendingPathComponent("b.txt").resolvingSymlinksInPath().standardized.path
        )

        // Switching back to A restores A's draft and resolves A again.
        ws.gitCommitMessage = "draft for repo B"
        ws.switchProject(to: repoA)
        XCTAssertEqual(ws.gitCommitMessage, "draft for repo A")
        let loadedAAgain = await waitUntil {
            ws.verifiedGitRepoTopLevel()?.path == repoA.resolvingSymlinksInPath().standardized.path
        }
        XCTAssertTrue(loadedAAgain)
    }

    func testSwitchGitRepoToNonGitDirectoryClearsGitState() async throws {
        let repoA = try makeTempDir("repoA-nongit")
        let plainDir = try makeTempDir("plain")
        try initGitRepo(at: repoA)
        try "hello\n".write(to: repoA.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoA).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init"], in: repoA).exitCode, 0)

        let ws = WorkspaceState(initialURL: repoA, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        let loadedA = await waitUntil { ws.isGitRepository && ws.verifiedGitRepoTopLevel() != nil }
        XCTAssertTrue(loadedA)

        ws.switchProject(to: plainDir)
        let settled = await waitUntil { ws.gitMetadataTask != nil && !ws.isGitRepository }
        XCTAssertTrue(settled)
        XCTAssertFalse(ws.isGitRepository)
        XCTAssertNil(ws.gitRepoTopLevel)
        XCTAssertNil(ws.verifiedGitRepoTopLevel())
        XCTAssertEqual(ws.gitBranch, "no-git")
        XCTAssertTrue(ws.gitChanges.isEmpty)
        XCTAssertTrue(ws.gitBranches.isEmpty)
        XCTAssertTrue(ws.gitWorktrees.isEmpty)
        XCTAssertTrue(ws.gitCommitHistory.isEmpty)
    }

    func testGitSubdirectoryAndLinkedWorktreeResolveTopLevel() async throws {
        let repo = try makeTempDir("repo-sub-wt")
        try initGitRepo(at: repo)
        let subDir = repo.appendingPathComponent("nested/sub")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "sub\n".write(to: subDir.appendingPathComponent("s.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "."], in: repo).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init"], in: repo).exitCode, 0)

        let wtDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-p1-wt-\(UUID().uuidString)")
        createdTempDirs.append(wtDir)
        XCTAssertEqual(GitService.runGit(["worktree", "add", "-b", "feat-wt", wtDir.path], in: repo).exitCode, 0)
        defer { _ = GitService.runGit(["worktree", "remove", "--force", wtDir.path], in: repo) }

        let ws = WorkspaceState(initialURL: subDir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        let loadedSub = await waitUntil {
            ws.verifiedGitRepoTopLevel()?.path == repo.resolvingSymlinksInPath().standardized.path
        }
        XCTAssertTrue(loadedSub)

        ws.switchProject(to: wtDir)
        let loadedWT = await waitUntil {
            ws.verifiedGitRepoTopLevel()?.path == wtDir.resolvingSymlinksInPath().standardized.path
        }
        XCTAssertTrue(loadedWT)
    }

    // MARK: - P0-02: Auto-Save External Conflict Protection

    func testAutoSaveDoesNotOverwriteExternalEditAcrossProjectSwitch() throws {
        let projA = try makeTempDir("p002-a")
        let projB = try makeTempDir("p002-b")
        let fileA = projA.appendingPathComponent("doc.txt")
        try "original".write(to: fileA, atomically: true, encoding: .utf8)

        let prevMode = ThemeManager.shared.autoSaveMode
        ThemeManager.shared.autoSaveMode = .off
        defer { ThemeManager.shared.autoSaveMode = prevMode }

        let ws = WorkspaceState(initialURL: projA, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: fileA)
        ws.updateActiveTabContent("my edits")
        XCTAssertTrue(ws.activeTab?.isDirty == true)

        ws.switchProject(to: projB)
        try "external".write(to: fileA, atomically: true, encoding: .utf8)

        ws.switchProject(to: projA)
        let tab = try XCTUnwrap(ws.activeTab)
        XCTAssertTrue(tab.hasExternalConflict)
        XCTAssertTrue(tab.isDirty)
        XCTAssertEqual(tab.content, "my edits")

        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tab.id))
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "external")
        XCTAssertEqual(ws.activeTab?.content, "my edits")
    }

    func testAutoSaveDoesNotRecreateDeletedFileAndSelfSaveHasNoFalseConflict() throws {
        let dir = try makeTempDir("p002-del")
        let file = dir.appendingPathComponent("note.txt")
        try "v1".write(to: file, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: file)
        let tabID = try XCTUnwrap(ws.activeTabID)

        // Self-save followed by external event batch must not trigger conflict.
        ws.updateActiveTabContent("v2")
        XCTAssertTrue(ws.saveTab(id: tabID))
        ws.handleExternalFileChangeBatch(WorkspaceFileChangeBatch(modifiedFilePaths: [file.path]))
        XCTAssertFalse(ws.activeTab?.hasExternalConflict ?? true)
        XCTAssertFalse(ws.activeTab?.isDirty ?? true)

        // External delete prevents auto-save from recreating file.
        ws.updateActiveTabContent("v3")
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(ws.activeTab?.isDeletedOnDisk == true)
        XCTAssertEqual(ws.activeTab?.content, "v3")
    }

    func testKeepLocalAllowsSaveAndDetectsSubsequentExternalEdit() throws {
        let dir = try makeTempDir("p002-keep")
        let file = dir.appendingPathComponent("data.txt")
        try "orig".write(to: file, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: file)
        let tabID = try XCTUnwrap(ws.activeTabID)
        ws.updateActiveTabContent("local")
        try "ext1".write(to: file, atomically: true, encoding: .utf8)

        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabID))
        XCTAssertTrue(ws.activeTab?.hasExternalConflict == true)

        ws.keepLocalChangesForTab(id: tabID)
        XCTAssertFalse(ws.activeTab?.hasExternalConflict ?? true)

        // Another external edit after keeping local must be detected again.
        try "ext2".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabID))
        XCTAssertTrue(ws.activeTab?.hasExternalConflict == true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "ext2")

        // Explicit manual overwrite succeeds when user approves.
        ws.externalConflictPromptHandler = { _, _, _ in true }
        XCTAssertTrue(ws.saveTab(id: tabID))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local\n")
        XCTAssertFalse(ws.activeTab?.isDirty ?? true)
    }

    func testManualSaveConflictCancelAndBackgroundSessionProtection() throws {
        let projA = try makeTempDir("p002-bg-a")
        let projB = try makeTempDir("p002-bg-b")
        let fileA = projA.appendingPathComponent("bg.txt")
        try "orig".write(to: fileA, atomically: true, encoding: .utf8)

        let prevMode = ThemeManager.shared.autoSaveMode
        ThemeManager.shared.autoSaveMode = .off
        defer { ThemeManager.shared.autoSaveMode = prevMode }

        let ws = WorkspaceState(initialURL: projA, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: fileA)
        ws.updateActiveTabContent("unsaved-a")
        ws.switchProject(to: projB)

        try "external-a".write(to: fileA, atomically: true, encoding: .utf8)
        var promptCount = 0
        ws.externalConflictPromptHandler = { _, _, isDeleted in
            promptCount += 1
            XCTAssertFalse(isDeleted)
            return false
        }

        XCTAssertFalse(ws.saveAllDirtyTabsAcrossSessions())
        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "external-a")
    }

    // MARK: - P0-03: Split Pane Focus & Find/Replace Binding

    func testSplitPaneFocusSwitchPreventsCrossFileReplace() throws {
        let dir = try makeTempDir("p003")
        let leftFile = dir.appendingPathComponent("left.txt")
        let rightFile = dir.appendingPathComponent("right.txt")
        try "my edits".write(to: leftFile, atomically: true, encoding: .utf8)
        try "foo foo".write(to: rightFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        var lastReplaced: (pane: EditorPane, range: NSRange, text: String)?
        ws.registerEditorHandlers(
            EditorPaneHandlers(replaceText: { range, text in
                lastReplaced = (.primary, range, text)
            }),
            for: .primary
        )
        ws.registerEditorHandlers(
            EditorPaneHandlers(replaceText: { range, text in
                lastReplaced = (.secondary, range, text)
            }),
            for: .secondary
        )

        ws.openFile(url: leftFile)
        ws.openFile(url: rightFile)
        let leftID = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "left.txt" })?.id)
        let rightID = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "right.txt" })?.id)

        ws.activeTabID = leftID
        ws.secondaryTabID = rightID
        ws.isSplitEditorActive = true
        ws.focusedEditorPane = .secondary

        ws.findState.isFindBarVisible = true
        ws.findState.isReplaceExpanded = true
        ws.findState.findQuery = "foo"
        ws.findState.replaceQuery = "bar"
        ws.recomputeFindMatches()
        XCTAssertEqual(ws.findState.matches.count, 2)
        XCTAssertEqual(ws.findState.matchesTabID, rightID)

        ws.focusPane(.primary)
        XCTAssertEqual(ws.focusedTabID, leftID)
        XCTAssertEqual(ws.findState.matchesTabID, leftID)
        XCTAssertTrue(ws.findState.matches.isEmpty)

        ws.replaceCurrentInActiveFile()
        XCTAssertNil(lastReplaced)
        XCTAssertEqual(ws.activeTab?.content, "my edits")
        XCTAssertEqual(ws.secondaryTab?.content, "foo foo")
    }

    func testFindAndReplaceRejectVirtualTabAndHandleUnicodeRegex() throws {
        let dir = try makeTempDir("p003-unicode")
        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        let file = dir.appendingPathComponent("uni.txt")
        try "你好 😀 foo=123 bar".write(to: file, atomically: true, encoding: .utf8)
        ws.openFile(url: file)

        ws.findState.findQuery = "(foo)=(\\d+)"
        ws.findState.replaceQuery = "$1:$2"
        ws.findState.isRegex = true
        ws.recomputeFindMatches()
        XCTAssertEqual(ws.findState.matches.count, 1)

        var appliedText: String?
        ws.registerEditorHandlers(
            EditorPaneHandlers(replaceAllText: { text in
                appliedText = text
            }),
            for: .primary
        )
        ws.replaceAllInActiveFile()
        XCTAssertEqual(appliedText, "你好 😀 foo:123 bar")

        // Virtual diff tab must never be modified by replace.
        appliedText = nil
        ws.openVirtualDiffTab(key: "diff:test", title: "Diff", content: "foo=123")
        ws.findState.findQuery = "foo"
        ws.recomputeFindMatches()
        ws.replaceCurrentInActiveFile()
        ws.replaceAllInActiveFile()
        XCTAssertNil(appliedText)
    }

    // MARK: - P0-04: Test Shortcut Strict Semantics & Save Gate

    func testRunDefaultTestDoesNotFallbackToShellScript() async throws {
        let dir = try makeTempDir("p004-sh")
        let script = dir.appendingPathComponent("f.sh")
        let marker = dir.appendingPathComponent("ran.marker")
        try "echo sideeffect > '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: script)
        ws.refreshTasksForCurrentContext()
        XCTAssertFalse(ws.taskRunner.detectedTasks.contains(where: { $0.kind == .test }))

        ws.runDefaultTestTask()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(ws.taskRunner.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testRunTaskAbortsWhenSaveFailsDueToConflict() async throws {
        let dir = try makeTempDir("p004-savegate")
        let script = dir.appendingPathComponent("run.sh")
        let marker = dir.appendingPathComponent("ran.marker")
        try "echo old > '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: script)
        ws.updateActiveTabContent("echo new > '\(marker.path)'\n")
        try "echo external\n".write(to: script, atomically: true, encoding: .utf8)
        ws.externalConflictPromptHandler = { _, _, _ in false }

        ws.runDefaultRunTask()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(ws.taskRunner.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - P0-05: Safe Git Hunk Revert

    func testGitHunkRevertProtectsDirtyFileAndRevertsCleanFile() async throws {
        let dir = try makeTempDir("p005")
        try initGitRepo(at: dir)
        let file = dir.appendingPathComponent("code.txt")
        try "one\ntwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "code.txt"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init"], in: dir).exitCode, 0)

        try "one\nTWO_MOD\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        let ready = await waitUntil { ws.verifiedGitRepoTopLevel() != nil }
        XCTAssertTrue(ready)

        ws.openFile(url: file)
        let tabID = try XCTUnwrap(ws.activeTabID)
        let hunks = GitService.fetchFileDiffHunks(for: file, repoTopLevel: dir)
        XCTAssertEqual(hunks.count, 1)

        // Dirty buffer must block revert.
        ws.updateActiveTabContent("one\nTWO_MOD\nthree_unsaved\n")
        let blocked = ws.prepareGitHunkRevert(tabID: tabID, fileURL: file)
        if case .blocked = blocked {
            // expected
        } else {
            XCTFail("Expected revert preflight to block dirty buffer")
        }

        // Reload clean file, then revert succeeds.
        ws.reloadConflictedTab(id: tabID)
        var revertedOK: Bool?
        ws.revertGitHunkSafely(hunk: hunks[0], forTabID: tabID, fileURL: file) { ok in
            revertedOK = ok
        }
        let done = await waitUntil { revertedOK != nil }
        XCTAssertTrue(done)
        XCTAssertEqual(revertedOK, true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one\ntwo\nthree\n")
        XCTAssertEqual(ws.activeTab?.content, "one\ntwo\nthree\n")
        XCTAssertFalse(ws.activeTab?.isDirty ?? true)
    }

    // MARK: - P1-01: Global Search & Replace Consistency

    func testGlobalSearchCountsOccurrencesLineAnchorsAndSpaces() async throws {
        let dir = try makeTempDir("p101")
        let file = dir.appendingPathComponent("sample.txt")
        try "foo foo\nfoo\n abc \nabc\n   \n".write(to: file, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        // 1. Line count vs occurrence count
        let fallback = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: WorkspaceSearchOptions(),
            files: [file],
            rootPath: dir.path
        )
        XCTAssertEqual(fallback.matches.count, 2)
        XCTAssertEqual(fallback.matches.reduce(0) { $0 + $1.matchCount }, 3)

        // 2. Regex ^foo matches and replaces BOTH lines (only the leading foo on each line)
        ws.searchUseRegex = true
        let regexPlan = await ws.buildReplacePreviewPlan(from: fallback.matches, query: "^foo", replacement: "bar")
        let regexFile = try XCTUnwrap(regexPlan?.files.first)
        let regexReplace = await regexFile.buildUpdatedText()
        XCTAssertEqual(regexReplace.appliedCount, 2)
        XCTAssertEqual(regexReplace.text, "bar foo\nbar\n abc \nabc\n   \n")

        // 3. Literal query preserves leading/trailing spaces
        let spaceMatches = try WorkspaceSearchEngine.searchFallbackBatch(
            query: " abc ",
            options: WorkspaceSearchOptions(),
            files: [file],
            rootPath: dir.path
        )
        XCTAssertEqual(spaceMatches.matches.count, 1)
        XCTAssertEqual(spaceMatches.matches.first?.lineNumber, 3)

        // 4. Plain text replacement with $ and \ stays literal
        ws.searchUseRegex = false
        let literalPlan = await ws.buildReplacePreviewPlan(from: fallback.matches, query: "foo", replacement: "$1\\n")
        let literalFile = try XCTUnwrap(literalPlan?.files.first)
        let dollarReplace = await literalFile.buildUpdatedText()
        XCTAssertEqual(dollarReplace.text, "$1\\n $1\\n\n$1\\n\n abc \nabc\n   \n")

        // 5. Pure-space query matches whitespace-only line
        let pureSpace = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "   ",
            options: WorkspaceSearchOptions(),
            files: [file],
            rootPath: dir.path
        )
        XCTAssertEqual(pureSpace.matches.count, 1)
        XCTAssertEqual(pureSpace.matches.first?.lineNumber, 5)
    }

    func testRipgrepJSONHandlesColonFilenameOccurrenceCountsAndTruncation() throws {
        guard LSPManager.findExecutableInCommonPaths("rg") != nil else {
            return
        }
        let dir = try makeTempDir("p101-rg")
        let colonFile = dir.appendingPathComponent("a:b.txt")
        try "foo foo\nfoo\nfoo\n".write(to: colonFile, atomically: true, encoding: .utf8)

        let batch = try XCTUnwrap(WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
            query: "foo",
            options: WorkspaceSearchOptions(),
            rootURL: dir,
            maxMatches: 10
        ))
        XCTAssertEqual(batch.matches.count, 3)
        XCTAssertEqual(batch.matches.reduce(0) { $0 + $1.matchCount }, 4)
        XCTAssertEqual(batch.matches.first?.relativePath, "a:b.txt")
        XCTAssertFalse(batch.isTruncated)

        let truncated = try XCTUnwrap(WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
            query: "foo",
            options: WorkspaceSearchOptions(),
            rootURL: dir,
            maxMatches: 2
        ))
        XCTAssertEqual(truncated.matches.count, 2)
        XCTAssertTrue(truncated.isTruncated)
    }

    func testGlobalReplaceProtectsDirtyConflictedAndOutsideWorkspace() async throws {
        let dir = try makeTempDir("p101-replace")
        let outsideDir = try makeTempDir("p101-outside")
        let dirtyFile = dir.appendingPathComponent("dirty.txt")
        let conflictFile = dir.appendingPathComponent("conflict.txt")
        let outsideFile = outsideDir.appendingPathComponent("ext.txt")
        try "foo\n".write(to: dirtyFile, atomically: true, encoding: .utf8)
        try "foo\n".write(to: conflictFile, atomically: true, encoding: .utf8)
        try "foo\n".write(to: outsideFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: dirtyFile)
        ws.updateActiveTabContent("foo dirty\n")

        ws.openFile(url: conflictFile)
        if let idx = ws.openTabs.firstIndex(where: { $0.url?.lastPathComponent == "conflict.txt" }) {
            ws.openTabs[idx].hasExternalConflict = true
        }

        ws.searchQuery = "foo"
        ws.globalReplaceQuery = "bar"
        let result = await ws.buildReplacePreviewPlan(from: [dirtyFile, conflictFile, outsideFile].map {
            SearchMatch(url: $0, relativePath: $0.lastPathComponent, lineNumber: 1, linePreview: "")
        }, query: ws.searchQuery, replacement: ws.globalReplaceQuery, preview: false)
        let plan = try XCTUnwrap(result)
        let summary = await ws.executeReplacePlan(plan)
        XCTAssertEqual(summary.filesModified, 1)
        XCTAssertEqual(summary.filesSkipped, 2)
        XCTAssertTrue(summary.outcomes.contains { $0.kind == .skippedModifiedAfterPreview })
        XCTAssertTrue(summary.outcomes.contains { $0.kind == .skippedOutsideWorkspace })
        XCTAssertEqual(try String(contentsOf: dirtyFile, encoding: .utf8), "foo\n")
        XCTAssertEqual(ws.openTabs.first(where: { $0.url?.lastPathComponent == "dirty.txt" })?.content, "bar dirty\n")
        XCTAssertEqual(try String(contentsOf: conflictFile, encoding: .utf8), "foo\n")
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "foo\n")
    }

    // MARK: - P1-02: Git Partial Stage & Revert Against Index

    func testGitPartialStageAndRevertWithStagedAndUnstagedSameLine() throws {
        let dir = try makeTempDir("p102")
        try initGitRepo(at: dir)
        let file = dir.appendingPathComponent("my file.sh")

        try "echo one".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "--", "my file.sh"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "init"], in: dir).exitCode, 0)

        try "echo two".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "--", "my file.sh"], in: dir).exitCode, 0)

        try "echo three".write(to: file, atomically: true, encoding: .utf8)

        let hunks = GitService.fetchFileDiffHunks(for: file, repoTopLevel: dir)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertTrue(hunks[0].bodyLines.contains("-echo two"))
        XCTAssertTrue(hunks[0].bodyLines.contains("+echo three"))

        // Revert unstaged hunk must preserve staged "echo two".
        let revRes = GitService.revertHunk(hunks[0], relativePath: "my file.sh", in: dir)
        XCTAssertEqual(revRes.exitCode, 0, revRes.stderr)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "echo two")
        XCTAssertEqual(GitService.runGit(["show", ":my file.sh"], in: dir).stdout, "echo two")

        // Now modify again to "echo four" and stage hunk against Index.
        try "echo four".write(to: file, atomically: true, encoding: .utf8)
        let hunks2 = GitService.fetchFileDiffHunks(for: file, repoTopLevel: dir)
        XCTAssertEqual(hunks2.count, 1)
        let stageRes = GitService.stageHunk(hunks2[0], relativePath: "my file.sh", in: dir)
        XCTAssertEqual(stageRes.exitCode, 0, stageRes.stderr)
        XCTAssertEqual(GitService.runGit(["show", ":my file.sh"], in: dir).stdout, "echo four")
    }

    // MARK: - P1-03: Terminal Directory Sync

    func testSyncWorkspaceDirectoryRespectsStartedSession() throws {
        let dirA = try makeTempDir("p103-a")
        let dirB = try makeTempDir("p103-b")
        let mgr = TerminalTabManager(workingDirectory: dirA)
        defer { mgr.shutdownAll() }

        // Before starting, syncing updates directory honestly.
        mgr.syncWorkspaceDirectory(dirB)
        XCTAssertEqual(mgr.activeTab?.currentDirectory.standardized.path, dirB.standardized.path)

        // Once started, switching workspace must NOT forge currentDirectory or title.
        let tab = try XCTUnwrap(mgr.activeTab)
        tab.startIfNeeded(cols: 80, rows: 24)
        mgr.syncWorkspaceDirectory(dirA)
        XCTAssertEqual(tab.currentDirectory.standardized.path, dirB.standardized.path)
        XCTAssertEqual(tab.title, dirB.lastPathComponent)
    }

    // MARK: - P1-04: Batch Tab Close Cancellation

    func testBatchCloseStopsOnCancel() throws {
        let dir = try makeTempDir("p104")
        let f1 = dir.appendingPathComponent("1.txt")
        let f2 = dir.appendingPathComponent("2.txt")
        let f3 = dir.appendingPathComponent("3.txt")
        try "1".write(to: f1, atomically: true, encoding: .utf8)
        try "2".write(to: f2, atomically: true, encoding: .utf8)
        try "3".write(to: f3, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: f1)
        ws.openFile(url: f2)
        ws.openFile(url: f3)
        for idx in ws.openTabs.indices {
            _ = ws.openTabs[idx].updateBufferContent("dirty-\(idx)")
        }

        let id1 = ws.openTabs[0].id
        var promptCalls = 0
        ws.unsavedChangesPromptHandler = { _, _ in
            promptCalls += 1
            return .cancel
        }
        XCTAssertEqual(ws.closeTabsToRight(of: id1), .cancelled)
        XCTAssertEqual(promptCalls, 1)
        XCTAssertEqual(ws.openTabs.count, 3)

        var step = 0
        ws.unsavedChangesPromptHandler = { _, _ in
            step += 1
            return step == 1 ? .dontSave : .cancel
        }
        XCTAssertEqual(ws.closeTabsToRight(of: id1), .cancelled)
        XCTAssertEqual(step, 2)
        XCTAssertEqual(ws.openTabs.count, 2)
    }

    // MARK: - P1-05: Auto-Save Consistency Across Navigation Paths

    func testFocusChangeAutoSaveCoversOpenFileAndFocusPane() throws {
        let dir = try makeTempDir("p105")
        let f1 = dir.appendingPathComponent("a.txt")
        let f2 = dir.appendingPathComponent("b.txt")
        try "a0".write(to: f1, atomically: true, encoding: .utf8)
        try "b0".write(to: f2, atomically: true, encoding: .utf8)

        let prevMode = ThemeManager.shared.autoSaveMode
        ThemeManager.shared.autoSaveMode = .onFocusChange
        defer { ThemeManager.shared.autoSaveMode = prevMode }

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: f1)
        ws.updateActiveTabContent("a1")
        ws.openFile(url: f2)
        XCTAssertEqual(try String(contentsOf: f1, encoding: .utf8), "a1\n")

        let id1 = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "a.txt" })?.id)
        let id2 = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "b.txt" })?.id)
        ws.activeTabID = id1
        ws.secondaryTabID = id2
        ws.isSplitEditorActive = true
        ws.focusedEditorPane = .secondary
        ws.updateActiveTabContent("b1")
        ws.focusPane(.primary)
        XCTAssertEqual(try String(contentsOf: f2, encoding: .utf8), "b1\n")

        ws.updateActiveTabContent("a2")
        ws.createNewUntitledFile()
        XCTAssertEqual(try String(contentsOf: f1, encoding: .utf8), "a2\n")
    }

    // MARK: - P1-06: External File Sync & Rescan

    func testExternalModificationAndRescanSyncLineEndingAndDeletion() throws {
        let dir = try makeTempDir("p106")
        let file = dir.appendingPathComponent("sync.txt")
        try "line1\nline2\n".write(to: file, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults())
        defer { ws.teardownResources() }

        ws.openFile(url: file)
        XCTAssertEqual(ws.activeTab?.lineEnding, .lineFeed)

        try "line1\r\nline2\r\n".write(to: file, atomically: true, encoding: .utf8)
        // Structure change simulates FSEvents drop/rescan.
        ws.handleExternalFileChangeBatch(WorkspaceFileChangeBatch(structureChanged: true))
        XCTAssertEqual(ws.activeTab?.content, "line1\r\nline2\r\n")
        XCTAssertEqual(ws.activeTab?.lineEnding, .carriageReturnLineFeed)
        XCTAssertFalse(ws.activeTab?.isDirty ?? true)

        try FileManager.default.removeItem(at: file)
        ws.handleExternalFileChangeBatch(WorkspaceFileChangeBatch(structureChanged: true))
        XCTAssertTrue(ws.activeTab?.isDeletedOnDisk == true)
    }
}
