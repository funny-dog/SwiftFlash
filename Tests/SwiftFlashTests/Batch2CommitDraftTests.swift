import Foundation
import XCTest
@testable import SwiftFlash

@MainActor
final class Batch2CommitDraftTests: XCTestCase {

    private func makeIsolatedWorkspace(at repoDir: URL) -> (WorkspaceState, () -> Void) {
        let suite = "dev.swiftflash.tests.commitdraft.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let workspace = WorkspaceState(
            initialURL: repoDir,
            userDefaults: defaults,
            restoreLastProjectIfNil: false
        )
        workspace.isGitRepository = true
        workspace.gitRepoTopLevel = repoDir
        workspace.gitRepoTopLevelOwnerRootPath = repoDir.standardized.path
        return (workspace, { defaults.removePersistentDomain(forName: suite) })
    }

    private func makeTempGitRepo(hookScript: String? = nil) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-commit-draft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(GitService.runGit(["init", "-q"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "SwiftFlash Test"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@swiftflash.local"], in: dir).exitCode, 0)
        try "initial\n".write(to: dir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-qm", "chore: initial"], in: dir).exitCode, 0)

        if let hookScript {
            let hookURL = dir.appendingPathComponent(".git/hooks/pre-commit")
            try hookScript.write(to: hookURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookURL.path)
        }
        return dir
    }

    private func makeSampleChange(in repoDir: URL, relativePath: String = "file.txt", staged: Bool = true) -> GitChangedFileItem {
        let url = repoDir.appendingPathComponent(relativePath)
        return GitChangedFileItem(
            id: relativePath,
            url: url,
            relativePath: relativePath,
            fileName: url.lastPathComponent,
            indexStatus: staged ? "M" : " ",
            worktreeStatus: staged ? " " : "M",
            isStaged: staged,
            hasUnstagedChanges: !staged,
            isUntracked: false,
            displayStatus: "M"
        )
    }

    private let offlineConfig = CommitMessageAIConfig(
        sourceLabel: "OfflineMock",
        providerName: "offline-test",
        apiURL: "http://127.0.0.1:11434/v1",
        model: "mock-model",
        apiKeyEnvVar: ""
    )

    private actor AsyncGate<T: Sendable> {
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var hasEntered = false
        private var resultContinuation: CheckedContinuation<Result<T, Error>, Never>?
        private var pendingResult: Result<T, Error>?

        func enterAndAwait() async throws -> T {
            hasEntered = true
            enteredContinuation?.resume()
            enteredContinuation = nil

            let result: Result<T, Error>
            if let pending = pendingResult {
                pendingResult = nil
                result = pending
            } else {
                result = await withCheckedContinuation { cont in
                    resultContinuation = cont
                }
            }
            return try result.get()
        }

        func waitUntilEntered() async {
            if hasEntered { return }
            await withCheckedContinuation { cont in
                enteredContinuation = cont
            }
        }

        func resolve(_ result: Result<T, Error>) {
            if let cont = resultContinuation {
                resultContinuation = nil
                cont.resume(returning: result)
            } else {
                pendingResult = result
            }
        }
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 3.0, condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - Revision Counter

    func testCommitDraftRevisionTracksUserEditsClearsAndProjectSwitches() throws {
        let repoA = try makeTempGitRepo()
        let repoB = try makeTempGitRepo()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoA)
        defer { cleanup() }

        let rev0 = workspace.commitDraftRevision
        workspace.updateCommitMessageDraft("first edit")
        let rev1 = workspace.commitDraftRevision
        XCTAssertGreaterThan(rev1, rev0)

        // Writing identical text does not spuriously bump revision.
        workspace.updateCommitMessageDraft("first edit")
        XCTAssertEqual(workspace.commitDraftRevision, rev1)

        // Explicit clear bumps revision.
        workspace.clearCommitMessageDraft()
        let rev2 = workspace.commitDraftRevision
        XCTAssertGreaterThan(rev2, rev1)
        XCTAssertEqual(workspace.gitCommitMessage, "")

        // Project switch bumps revision even when both projects have empty drafts.
        workspace.resetGitState(for: repoB, savingDraftFor: repoA)
        let rev3 = workspace.commitDraftRevision
        XCTAssertGreaterThan(rev3, rev2)
    }

    // MARK: - Delayed AI Generation vs User Edits

    func testDelayedAIGenerationSuccessDoesNotOverwriteUserEdits() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }
        try "changed\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoDir)]

        let gate = AsyncGate<String>()
        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gate.enterAndAwait()
        }

        workspace.generateDraftCommitMessage()
        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        await gate.waitUntilEntered()

        // User hand-types commit message while AI generation is still in flight.
        workspace.updateCommitMessageDraft("fix: hand-typed commit message")

        await gate.resolve(.success("feat: delayed AI suggestion"))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }

        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
        XCTAssertEqual(
            workspace.gitCommitMessage,
            "fix: hand-typed commit message",
            "Delayed AI generation success must NOT overwrite hand-typed commit message"
        )
        XCTAssertEqual(workspace.statusMessage, L10n("status.aiCommitSkippedDraftModified"))

        // Also verify edit-and-revert to original text still increments revision and prevents overwrite.
        workspace.updateCommitMessageDraft("initial")
        let gate2 = AsyncGate<String>()
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gate2.enterAndAwait()
        }
        workspace.generateDraftCommitMessage()
        await gate2.waitUntilEntered()
        workspace.updateCommitMessageDraft("initial edited")
        workspace.updateCommitMessageDraft("initial")

        await gate2.resolve(.success("feat: should still be skipped"))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }
        XCTAssertEqual(workspace.gitCommitMessage, "initial")
    }

    func testDelayedAIGenerationFailureFallbackDoesNotOverwriteUserEdits() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }
        try "changed\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoDir)]

        let gate = AsyncGate<String>()
        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gate.enterAndAwait()
        }

        workspace.generateDraftCommitMessage()
        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        await gate.waitUntilEntered()

        workspace.updateCommitMessageDraft("fix: manual draft kept on error")

        await gate.resolve(.failure(CommitMessageGeneratorError.httpError(statusCode: 503, message: "offline")))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }

        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
        XCTAssertEqual(
            workspace.gitCommitMessage,
            "fix: manual draft kept on error",
            "Delayed AI failure fallback must NOT overwrite hand-typed commit message"
        )
        XCTAssertEqual(workspace.statusMessage, L10n("status.aiCommitSkippedDraftModified"))
    }

    func testDelayedAIGenerationAppliesResultAndFallbackWhenDraftUntouched() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }
        try "changed\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoDir)]

        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }

        // 1. Untouched draft receives AI success result.
        let gate1 = AsyncGate<String>()
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gate1.enterAndAwait()
        }
        workspace.generateDraftCommitMessage()
        await gate1.waitUntilEntered()
        await gate1.resolve(.success("feat: clean AI commit"))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }
        XCTAssertEqual(workspace.gitCommitMessage, "feat: clean AI commit")

        // 2. Untouched draft receives fallback template on AI failure.
        let gate2 = AsyncGate<String>()
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gate2.enterAndAwait()
        }
        workspace.generateDraftCommitMessage()
        await gate2.waitUntilEntered()
        await gate2.resolve(.failure(CommitMessageGeneratorError.emptyResponse))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }
        XCTAssertEqual(workspace.gitCommitMessage, "chore: update file.txt")
    }

    // MARK: - In-Flight Commit vs Draft Edits

    func testEditingDraftDuringInFlightCommitIsNotClearedOnSuccess() async throws {
        let gateFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-commit-gate-\(UUID().uuidString)")
        let enteredFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-commit-entered-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: gateFile)
            try? FileManager.default.removeItem(at: enteredFile)
        }

        let hook = """
        #!/bin/sh
        touch "\(enteredFile.path)"
        i=0
        while [ ! -f "\(gateFile.path)" ] && [ $i -lt 100 ]; do
          sleep 0.05
          i=$((i + 1))
        done
        exit 0
        """
        let repoDir = try makeTempGitRepo(hookScript: hook)
        defer { try? FileManager.default.removeItem(at: repoDir) }

        try "updated\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitCommitActionMode = .commitStaged
        workspace.updateCommitMessageDraft("feat: first commit message")

        workspace.commitGitChanges()

        for _ in 0..<80 where !FileManager.default.fileExists(atPath: enteredFile.path) {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: enteredFile.path), "pre-commit hook should have started")

        // User edits draft while commit is still running.
        workspace.updateCommitMessageDraft("feat: next commit typed while committing")

        try "go".write(to: gateFile, atomically: true, encoding: .utf8)

        await waitUntil { !workspace.isGitOperationInProgress }
        XCTAssertFalse(workspace.isGitOperationInProgress)
        XCTAssertEqual(
            workspace.gitCommitMessage,
            "feat: next commit typed while committing",
            "In-flight commit completion must NOT clear a draft edited after commit started"
        )
    }

    func testUntouchedDraftIsClearedOnCommitSuccessWhileEditAndRevertIsPreserved() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitCommitActionMode = .commitStaged

        // 1. Untouched draft clears on commit success.
        let gate1 = AsyncGate<ProcessRunResult>()
        workspace.commitGitRunner = { _, _, _ in
            (try? await gate1.enterAndAwait()) ?? ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data(), timedOut: false)
        }
        workspace.updateCommitMessageDraft("feat: untouched commit")
        workspace.commitGitChanges()
        await gate1.waitUntilEntered()
        await gate1.resolve(.success(ProcessRunResult(exitCode: 0, stdoutData: Data(), stderrData: Data(), timedOut: false)))
        await waitUntil { !workspace.isGitOperationInProgress }
        XCTAssertEqual(workspace.gitCommitMessage, "", "Untouched draft should clear after successful commit")

        // 2. Draft edited and reverted to identical text still bumps revision and is NOT cleared.
        let gate2 = AsyncGate<ProcessRunResult>()
        workspace.commitGitRunner = { _, _, _ in
            (try? await gate2.enterAndAwait()) ?? ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data(), timedOut: false)
        }
        workspace.updateCommitMessageDraft("feat: reused text")
        workspace.commitGitChanges()
        await gate2.waitUntilEntered()
        workspace.updateCommitMessageDraft("feat: reused text v2")
        workspace.updateCommitMessageDraft("feat: reused text")
        await gate2.resolve(.success(ProcessRunResult(exitCode: 0, stdoutData: Data(), stderrData: Data(), timedOut: false)))
        await waitUntil { !workspace.isGitOperationInProgress }
        XCTAssertEqual(
            workspace.gitCommitMessage,
            "feat: reused text",
            "Revision change during in-flight commit must protect draft even if final text matches"
        )
    }

    // MARK: - Project Switch & Return

    func testSwitchingProjectAndReturningPreservesDraftAndIgnoresStaleGeneration() async throws {
        let repoA = try makeTempGitRepo()
        let repoB = try makeTempGitRepo()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }
        try "change A\n".write(to: repoA.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoA).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoA)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoA)]

        let gateA = AsyncGate<String>()
        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            try await gateA.enterAndAwait()
        }

        workspace.generateDraftCommitMessage()
        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        await gateA.waitUntilEntered()

        // Switch from Project A -> Project B -> back to Project A.
        workspace.rootURL = repoB
        workspace.resetGitState(for: repoB, savingDraftFor: repoA)
        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
        workspace.updateCommitMessageDraft("chore: project B draft")

        workspace.rootURL = repoA
        workspace.resetGitState(for: repoA, savingDraftFor: repoB)
        workspace.isGitRepository = true
        workspace.gitRepoTopLevel = repoA
        workspace.gitRepoTopLevelOwnerRootPath = repoA.standardized.path
        workspace.updateCommitMessageDraft("fix: project A draft after return")

        // Stale generation from before switching away finishes now.
        await gateA.resolve(.success("feat: stale project A generation"))
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(
            workspace.gitCommitMessage,
            "fix: project A draft after return",
            "Stale generation from prior project session must not overwrite draft after returning"
        )
        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
    }

    // MARK: - Overlapping Generation Tasks

    func testOverlappingGenerationTasksStaleCompletionDoesNotClearNewerBusyFlag() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }
        try "changed\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoDir)]

        let gate1 = AsyncGate<String>()
        let gate2 = AsyncGate<String>()
        let callCounter = LockedCounter()
        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            let index = callCounter.next()
            if index == 1 {
                return try await gate1.enterAndAwait()
            } else {
                return try await gate2.enterAndAwait()
            }
        }

        // Start Task 1.
        workspace.generateDraftCommitMessage()
        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        await gate1.waitUntilEntered()

        // Cancel Task 1 and start Task 2 while Task 1 is still winding down.
        workspace.cancelDraftCommitMessageGeneration()
        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)

        workspace.generateDraftCommitMessage()
        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        await gate2.waitUntilEntered()

        // Stale Task 1 finishes (even with a non-cancellation result!) — MUST NOT clear Task 2's busy flag or write draft.
        await gate1.resolve(.success("feat: stale task 1 result"))
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertTrue(
            workspace.gitDraft.isGeneratingCommitMessage,
            "Stale cancelled task finishing must NOT clear newer task's busy/generating flag"
        )
        XCTAssertEqual(workspace.gitCommitMessage, "", "Stale task 1 must not write to draft")

        // Now Task 2 finishes — busy flag clears and Task 2's result applies.
        await gate2.resolve(.success("feat: fresh task 2 result"))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }

        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
        XCTAssertEqual(workspace.gitCommitMessage, "feat: fresh task 2 result")
    }

    func testOverlappingGenerationStaleErrorAndCancellationDoNotClearNewerBusyFlag() async throws {
        let repoDir = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(at: repoDir) }
        try "changed\n".write(to: repoDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "file.txt"], in: repoDir).exitCode, 0)

        let (workspace, cleanup) = makeIsolatedWorkspace(at: repoDir)
        defer { cleanup() }
        workspace.gitChanges = [makeSampleChange(in: repoDir)]

        let gate1 = AsyncGate<String>()
        let gate2 = AsyncGate<String>()
        let callCounter = LockedCounter()
        let cfg = offlineConfig
        workspace.commitMessageConfigProvider = { cfg }
        workspace.commitMessageGeneratorHandler = { _, _, _, _, _ in
            let index = callCounter.next()
            if index == 1 {
                return try await gate1.enterAndAwait()
            } else {
                return try await gate2.enterAndAwait()
            }
        }

        workspace.generateDraftCommitMessage()
        await gate1.waitUntilEntered()
        workspace.cancelDraftCommitMessageGeneration()

        workspace.generateDraftCommitMessage()
        await gate2.waitUntilEntered()

        // Stale Task 1 fails with an error — must NOT clear Task 2's busy flag or write fallback template.
        await gate1.resolve(.failure(CancellationError()))
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertTrue(workspace.gitDraft.isGeneratingCommitMessage)
        XCTAssertEqual(workspace.gitCommitMessage, "")

        await gate2.resolve(.success("feat: task 2 after stale cancel"))
        await waitUntil { !workspace.gitDraft.isGeneratingCommitMessage }

        XCTAssertFalse(workspace.gitDraft.isGeneratingCommitMessage)
        XCTAssertEqual(workspace.gitCommitMessage, "feat: task 2 after stale cancel")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
