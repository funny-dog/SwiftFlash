import AppKit
@preconcurrency import CodeEditTextView
import XCTest
@testable import SwiftFlash

final class Batch2AIChatAndSafetyTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String = #function) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-batch2-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "SwiftFlashTests.Batch2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeFakeConfig(
        provider: String = "OfflineMock",
        apiURL: String = "http://127.0.0.1:9/v1",
        model: String = "mock-model"
    ) -> CommitMessageAIConfig {
        CommitMessageAIConfig(
            sourceLabel: "Mock",
            providerName: provider,
            apiURL: apiURL,
            model: model,
            apiKeyEnvVar: ""
        )
    }

    @MainActor
    private func makeEditorHost(
        workspace: WorkspaceState,
        tab: EditorTab
    ) -> HighPerformanceEditorContainerView {
        if !workspace.openTabs.contains(where: { $0.id == tab.id }) {
            workspace.openTabs.append(tab)
        }
        workspace.activeTabID = tab.id

        let container = HighPerformanceEditorContainerView(workspace: workspace, pane: .primary)
        container.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        container.syncWithTab(tab)

        let handlers = EditorPaneHandlers(
            replaceText: { [weak container] range, replacement in
                _ = container?.replaceRange(range, with: replacement)
            },
            applyVerifiedTextReplacement: { [weak container] tabID, expectedVersion, range, expectedOriginal, replacement in
                container?.applyVerifiedReplacement(
                    tabID: tabID,
                    expectedVersion: expectedVersion,
                    range: range,
                    expectedOriginal: expectedOriginal,
                    replacement: replacement
                ) ?? false
            },
            selectedRange: { [weak container] in
                container?.textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
            },
            openInlineAI: { [weak container] prompt, autoSend in
                container?.openInlineAI(initialPrompt: prompt, autoSend: autoSend)
            }
        )
        workspace.registerEditorHandlers(handlers, for: .primary)
        return container
    }

    // MARK: - Thread-safe offline capture box & delayed gate

    private final class CapturedRequestsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(config: CommitMessageAIConfig, messages: [[String: String]])] = []

        func append(config: CommitMessageAIConfig, messages: [[String: String]]) {
            lock.lock()
            items.append((config, messages))
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return items.count
        }

        func all() -> [(config: CommitMessageAIConfig, messages: [[String: String]])] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private final class MutableBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initial: Value) {
            self.storage = initial
        }

        var value: Value {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                storage = newValue
                lock.unlock()
            }
        }
    }

    private actor AsyncGate {
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var didEnter = false
        private var didRelease = false

        func enterAndWait() async throws {
            didEnter = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            if didRelease { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if didRelease {
                        cont.resume()
                    } else {
                        releaseWaiter = cont
                    }
                }
            } onCancel: {
                Task { await self.release() }
            }
            try Task.checkCancellation()
        }

        func waitUntilEntered() async {
            if didEnter { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if didEnter {
                    cont.resume()
                } else {
                    enteredWaiter = cont
                }
            }
        }

        func release() {
            didRelease = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    // MARK: - Item 05: Auto-attached sensitive path, symlink, inline completion & Git Diff virtual tab

    func testItem05_SymlinkToSensitiveFileBrokenAndLoopSymlinksAreBlocked() throws {
        let dir = try makeTempDir("symlink")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envURL = dir.appendingPathComponent(".env")
        try "FAKE_TOKEN_05=synthetic_secret_value\n".write(to: envURL, atomically: true, encoding: .utf8)

        let normalURL = dir.appendingPathComponent("App.swift")
        try "let ok = 1\n".write(to: normalURL, atomically: true, encoding: .utf8)

        let aliasURL = dir.appendingPathComponent("safe_alias.swift")
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: envURL)

        let brokenURL = dir.appendingPathComponent("dangling_alias.swift")
        try FileManager.default.createSymbolicLink(
            atPath: brokenURL.path,
            withDestinationPath: dir.appendingPathComponent("missing_target").path
        )

        let loopA = dir.appendingPathComponent("loop_a.swift")
        let loopB = dir.appendingPathComponent("loop_b.swift")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: loopB.path)
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: loopA.path)

        XCTAssertFalse(InlineCompletionEngine.isSensitive(path: normalURL.path))
        XCTAssertTrue(InlineCompletionEngine.isSensitive(path: envURL.path))
        XCTAssertTrue(InlineCompletionEngine.isSensitive(path: aliasURL.path), "Symlink to .env must be sensitive")
        XCTAssertTrue(InlineCompletionEngine.isSensitive(path: brokenURL.path), "Broken symlink must fail closed")
        XCTAssertTrue(InlineCompletionEngine.isSensitive(path: loopA.path), "Symlink loop must fail closed")
    }

    @MainActor
    func testItem05_SidebarChatSuppressesAutoAttachedSensitiveContentButAllowsUserMessage() async throws {
        let dir = try makeTempDir("sidebar-sensitive")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envURL = dir.appendingPathComponent(".env.local")
        let fakeSecret = "FAKE_SIDEBAR_SECRET_MARKER_777"
        try "SECRET=\(fakeSecret)\n".write(to: envURL, atomically: true, encoding: .utf8)

        let symlinkURL = dir.appendingPathComponent("public_view.swift")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: envURL)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        let tab = EditorTab(
            id: UUID(),
            url: symlinkURL,
            title: "public_view.swift",
            content: "SECRET=\(fakeSecret)\n",
            savedContent: "SECRET=\(fakeSecret)\n",
            language: .swift
        )
        ws.openTabs = [tab]
        ws.activeTabID = tab.id

        let capture = CapturedRequestsBox()
        ws.aiChatStore.isChatEnabledProvider = { true }
        ws.aiChatStore.configProvider = { self.makeFakeConfig() }
        ws.aiChatStore.chatTransport = { config, messages, _, _, _ in
            capture.append(config: config, messages: messages)
            return AIChatResponse(content: "Rotate secrets via your vault.", finishReason: "stop")
        }

        let explicitUserPrompt = "How should I structure environment variables?"
        let task = ws.aiChatStore.send(explicitUserPrompt, workspace: ws)
        await task?.value

        XCTAssertEqual(capture.count, 1)
        let sentPayload = capture.all()[0].messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(sentPayload.contains(explicitUserPrompt), "User-typed text must still be allowed")
        XCTAssertFalse(sentPayload.contains(fakeSecret), "Auto-attached secret via symlink must be suppressed")
        XCTAssertEqual(ws.aiChatStore.contextNotice, L10n("ai.chat.sensitiveContextSkipped"))
    }

    @MainActor
    func testItem05_GitDiffAndComparisonVirtualTabsSuppressSensitivePathsAndFailClosed() async throws {
        let dir = try makeTempDir("gitdiff-virtual")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envURL = dir.appendingPathComponent(".env")
        try "TOKEN=abc\n".write(to: envURL, atomically: true, encoding: .utf8)
        let aliasURL = dir.appendingPathComponent("alias_in_diff.swift")
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: envURL)
        let safeURL = dir.appendingPathComponent("App.swift")
        try "let app = 1\n".write(to: safeURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        // 1. Multi-file Git Diff virtual tab containing .env
        let diffKey = "git-diff:uncommitted"
        let fakeSecret = "FAKE_ENV_SECRET_DIFF_TOKEN_999"
        let rawDiff = """
        diff --git a/App.swift b/App.swift
        --- a/App.swift
        +++ b/App.swift
        @@ -1 +1 @@
        -let app = 1
        +let app = 2
        diff --git a/.env b/.env
        --- a/.env
        +++ b/.env
        @@ -1 +1 @@
        -API_KEY=old
        +API_KEY=\(fakeSecret)
        """
        ws.gitWorkflow.diffSessionsByKey[diffKey] = GitDiffSessionContext(
            key: diffKey,
            title: "Uncommitted Changes",
            origin: .git(.uncommittedAll),
            displayMode: .unified,
            ignoreWhitespace: false,
            parsed: GitService.parseSideBySideDiff(rawDiff, relativePath: nil),
            currentHunkIndex: 0
        )
        ws.openVirtualDiffTab(key: diffKey, title: "Uncommitted Changes", content: rawDiff)
        let ctx1 = try XCTUnwrap(ws.aiEditorContext())
        XCTAssertTrue(ctx1.isSensitiveContext)
        XCTAssertEqual(ctx1.surroundingText, "")
        XCTAssertNil(ctx1.selection)

        // Verify sidebar send never transmits fakeSecret
        let capture = CapturedRequestsBox()
        ws.aiChatStore.isChatEnabledProvider = { true }
        ws.aiChatStore.configProvider = { self.makeFakeConfig() }
        ws.aiChatStore.chatTransport = { config, messages, _, _, _ in
            capture.append(config: config, messages: messages)
            return AIChatResponse(content: "ok", finishReason: "stop")
        }
        await ws.aiChatStore.send("Review this diff", workspace: ws)?.value
        let diffPayload = capture.all().last?.messages.map { $0["content"] ?? "" }.joined(separator: "\n") ?? ""
        XCTAssertFalse(diffPayload.contains(fakeSecret))

        // 2. Renamed sensitive file in diff (old path sensitive)
        let renameDiff = """
        diff --git a/.env b/public_notes.txt
        similarity index 90%
        rename from .env
        rename to public_notes.txt
        --- a/.env
        +++ b/public_notes.txt
        @@ -1 +1 @@
        +SECRET_RENAMED=1
        """
        XCTAssertTrue(InlineCompletionEngine.isSensitiveDiffText(renameDiff, repoRoot: dir))

        // 3. Symlink alias inside diff text
        let symlinkDiff = """
        diff --git a/alias_in_diff.swift b/alias_in_diff.swift
        --- a/alias_in_diff.swift
        +++ b/alias_in_diff.swift
        @@ -1 +1 @@
        +TOKEN=leaked
        """
        XCTAssertTrue(InlineCompletionEngine.isSensitiveDiffText(symlinkDiff, repoRoot: dir))

        // 4. Malformed diff header fails closed
        let malformedDiff = "diff --git \"a/unterminated_quote b/foo.swift\n+secret"
        XCTAssertTrue(InlineCompletionEngine.isSensitiveDiffText(malformedDiff, repoRoot: dir))

        // 5. File comparison virtual tab with symlink to .env fails closed
        let cmpKey = "compare:safe|alias"
        ws.gitWorkflow.diffSessionsByKey[cmpKey] = GitDiffSessionContext(
            key: cmpKey,
            title: "App.swift ↔ alias_in_diff.swift",
            origin: .files(safeURL, aliasURL),
            displayMode: .sideBySide,
            ignoreWhitespace: false,
            parsed: GitService.parseSideBySideDiff(""),
            currentHunkIndex: 0
        )
        ws.openVirtualDiffTab(key: cmpKey, title: "App.swift ↔ alias_in_diff.swift", content: "+TOKEN=leaked")
        XCTAssertTrue(try XCTUnwrap(ws.aiEditorContext()).isSensitiveContext)

        // 6. Clean diff tab with only App.swift is allowed
        let cleanKey = "git-diff:clean"
        let cleanDiff = """
        diff --git a/App.swift b/App.swift
        --- a/App.swift
        +++ b/App.swift
        @@ -1 +1 @@
        -let app = 1
        +let app = 2
        """
        ws.gitWorkflow.diffSessionsByKey[cleanKey] = GitDiffSessionContext(
            key: cleanKey,
            title: "App.swift Diff",
            origin: .git(.uncommittedFile(relativePath: "App.swift", isUntracked: false)),
            displayMode: .unified,
            ignoreWhitespace: false,
            parsed: GitService.parseSideBySideDiff(cleanDiff, relativePath: "App.swift"),
            currentHunkIndex: 0
        )
        ws.openVirtualDiffTab(key: cleanKey, title: "App.swift Diff", content: cleanDiff)
        let cleanCtx = try XCTUnwrap(ws.aiEditorContext())
        XCTAssertFalse(cleanCtx.isSensitiveContext)
        XCTAssertTrue(cleanCtx.surroundingText.contains("let app = 2"))

        // 7. Virtual diff tab missing session metadata fails closed
        ws.gitWorkflow.diffSessionsByKey.removeValue(forKey: cleanKey)
        XCTAssertTrue(try XCTUnwrap(ws.aiEditorContext()).isSensitiveContext)
    }

    @MainActor
    func testItem05_InlineCompletionNeverCallsModelForSensitiveOrSymlinkedFile() async throws {
        let dir = try makeTempDir("inline-completion-sensitive")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envURL = dir.appendingPathComponent(".env")
        try "SECRET=123\n".write(to: envURL, atomically: true, encoding: .utf8)
        let aliasURL = dir.appendingPathComponent("config_alias.swift")
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: envURL)
        let normalURL = dir.appendingPathComponent("Normal.swift")
        try "let value = \n".write(to: normalURL, atomically: true, encoding: .utf8)

        let tv = FlashTextView(
            string: "let value = ",
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .white,
            lineHeightMultiplier: 1.4,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        tv.frame = NSRect(x: 0, y: 0, width: 500, height: 200)
        tv.selectionManager.setSelectedRange(NSRange(location: 12, length: 0))

        let controller = InlineCompletionController(textView: tv)
        let calls = CapturedRequestsBox()
        controller.configProvider = { self.makeFakeConfig() }
        controller.completionTransport = { config, system, user, _ in
            calls.append(config: config, messages: [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ])
            return "42"
        }

        // Symlink to .env -> must NOT invoke transport
        controller.contextProvider = {
            InlineCompletionController.FileContext(
                fileName: aliasURL.lastPathComponent,
                path: aliasURL.path,
                url: aliasURL,
                language: "Swift"
            )
        }
        controller.startRequest(bypassFirstResponderCheck: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.count, 0, "Inline completion must not call model for symlink to .env")

        // Normal file -> MUST invoke transport
        controller.contextProvider = {
            InlineCompletionController.FileContext(
                fileName: normalURL.lastPathComponent,
                path: normalURL.path,
                url: normalURL,
                language: "Swift"
            )
        }
        controller.startRequest(bypassFirstResponderCheck: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(calls.count, 1, "Inline completion should still work for normal files")
    }

    @MainActor
    func testItem05_InlineAISuppressesSensitiveSnippetAndForbidsReplace() async throws {
        let dir = try makeTempDir("inline-ai-sensitive")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envURL = dir.appendingPathComponent(".env")
        let fakeSecret = "FAKE_INLINE_SECRET_987"
        try "TOKEN=\(fakeSecret)\n".write(to: envURL, atomically: true, encoding: .utf8)
        let aliasURL = dir.appendingPathComponent("helper.swift")
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: envURL)

        let state = InlineAIChatState()
        let capture = CapturedRequestsBox()
        state.isChatEnabledProvider = { true }
        state.configProvider = { self.makeFakeConfig() }
        state.chatTransport = { config, messages, _, _, _ in
            capture.append(config: config, messages: messages)
            return AIChatResponse(content: "```swift\nlet safe = true\n```", finishReason: "stop")
        }

        state.openDialog(
            tabID: UUID(),
            range: NSRange(location: 0, length: 28),
            selectedText: "TOKEN=\(fakeSecret)",
            fileName: "helper.swift",
            language: "Swift",
            fileURL: aliasURL,
            documentVersion: 1,
            intent: .edit
        )
        await state.send("Explain how to load config safely")?.value

        XCTAssertEqual(capture.count, 1)
        let sentText = capture.all()[0].messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(sentText.contains("Explain how to load config safely"))
        XCTAssertFalse(sentText.contains(fakeSecret), "Sensitive snippet via symlink must not be attached")

        let reply = try XCTUnwrap(state.messages.last(where: { $0.role == .assistant }))
        XCTAssertEqual(reply.selectionContextState, .sensitiveSuppressed)
        XCTAssertEqual(
            AICodeText.evaluateInlineApply(message: reply, code: "let safe = true"),
            .blocked(reasonKey: "ai.apply.blockedSensitiveContext")
        )
    }

    // MARK: - Item 06: Inline AI selection isolation, 6th+ turn history, cross-window & project isolation

    @MainActor
    func testItem06_InlineAIShowPillDoesNotBleedAndSameRangeDifferentContentResets() {
        let state = InlineAIChatState()
        let tabA = UUID()
        let tabB = UUID()

        // Start session on Selection A
        state.openDialog(
            tabID: tabA,
            range: NSRange(location: 0, length: 9),
            selectedText: "let a = 1",
            fileName: "A.swift",
            language: "Swift",
            documentVersion: 1
        )
        state.messages.append(AIChatMessage(role: .user, text: "Explain A"))
        state.messages.append(AIChatMessage(role: .assistant, text: "A is 1"))
        state.input = "Unfinished draft for A"
        state.dismiss()

        // Hover pill on B must NOT mutate activeSession
        state.showPill(
            tabID: tabB,
            range: NSRange(location: 20, length: 9),
            selectedText: "let b = 2",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 1
        )

        // Re-opening A without having opened B preserves A's continuation
        state.openDialog(
            tabID: tabA,
            range: NSRange(location: 0, length: 9),
            selectedText: "let a = 1",
            fileName: "A.swift",
            language: "Swift",
            documentVersion: 1
        )
        XCTAssertEqual(state.messages.count, 2, "Re-opening exact same selection should keep conversation")
        state.dismiss()

        // Hover pill on B then open B -> MUST reset messages & draft
        state.showPill(
            tabID: tabB,
            range: NSRange(location: 20, length: 9),
            selectedText: "let b = 2",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 1
        )
        state.openDialog(
            tabID: tabB,
            range: NSRange(location: 20, length: 9),
            selectedText: "let b = 2",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 1
        )
        XCTAssertTrue(state.messages.isEmpty, "Selection B must not inherit Selection A's messages")
        XCTAssertTrue(state.input.isEmpty, "Selection B must not inherit Selection A's draft input")

        // Same tab + same range, but different exact text (or canonical Unicode difference é vs e+combining) -> MUST reset
        state.messages.append(AIChatMessage(role: .user, text: "For B"))
        state.input = "draft B"
        state.dismiss()

        state.openDialog(
            tabID: tabB,
            range: NSRange(location: 20, length: 9),
            selectedText: "let b = 9",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 2
        )
        XCTAssertTrue(state.messages.isEmpty, "Same range with different content/version must reset messages")
        XCTAssertTrue(state.input.isEmpty, "Same range with different content/version must reset draft")

        // Same tab + same range + same version, canonical Unicode equivalent ("é" vs "e\u{0301}") must NOT match
        state.openDialog(
            tabID: tabB,
            range: NSRange(location: 0, length: 1),
            selectedText: "\u{00E9}",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 3
        )
        state.messages.append(AIChatMessage(role: .user, text: "NFC"))
        state.dismiss()
        state.openDialog(
            tabID: tabB,
            range: NSRange(location: 0, length: 2),
            selectedText: "e\u{0301}",
            fileName: "B.swift",
            language: "Swift",
            documentVersion: 3
        )
        XCTAssertTrue(state.messages.isEmpty, "DocumentPolicy.identical mismatch (NFC vs NFD) must reset session")
    }

    @MainActor
    func testItem06_InlineAI6thAnd7thTurnStillAttachSelectionAndStartWithUserMessage() async throws {
        let state = InlineAIChatState()
        let capture = CapturedRequestsBox()
        state.isChatEnabledProvider = { true }
        state.configProvider = { self.makeFakeConfig() }
        state.chatTransport = { config, messages, _, _, _ in
            capture.append(config: config, messages: messages)
            return AIChatResponse(content: "Reply \(capture.count)", finishReason: "stop")
        }

        let markerSnippet = "func uniqueSelectionSnippet6thTurn() -> Int { 42 }"
        state.openDialog(
            tabID: UUID(),
            range: NSRange(location: 0, length: (markerSnippet as NSString).length),
            selectedText: markerSnippet,
            fileName: "Demo.swift",
            language: "Swift",
            documentVersion: 1,
            intent: .edit
        )

        for turn in 1...7 {
            await state.send("Turn \(turn) question")?.value
        }

        XCTAssertEqual(state.messages.count, 14) // 7 user + 7 assistant (> 10 messages)
        XCTAssertEqual(capture.count, 7)

        for turnIndex in [5, 6] { // 6th and 7th turns (0-based)
            let sent = capture.all()[turnIndex].messages
            XCTAssertEqual(sent.first?["role"], "system")
            XCTAssertGreaterThanOrEqual(sent.count, 2)
            XCTAssertEqual(sent[1]["role"], "user", "Retained history on turn \(turnIndex + 1) must begin with a user turn")
            XCTAssertTrue(
                sent[1]["content"]?.contains(markerSnippet) == true,
                "Selection snippet must remain attached on turn \(turnIndex + 1) after history window truncation"
            )
        }

        // Switching provider/endpoint in inline AI must NOT auto-forward old provider history
        state.configProvider = { self.makeFakeConfig(provider: "OtherProvider", apiURL: "http://127.0.0.1:9999/v1") }
        await state.send("Turn 8 on new provider")?.value
        let turn8Sent = capture.all().last!.messages
        let turn8Payload = turn8Sent.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(turn8Payload.contains("Turn 8 on new provider"))
        XCTAssertTrue(turn8Payload.contains(markerSnippet))
        XCTAssertFalse(turn8Payload.contains("Turn 7 question"), "Inline AI provider switch must not auto-forward old history")
        XCTAssertFalse(turn8Payload.contains("Reply 7"))
    }

    @MainActor
    func testItem06_CrossWindowDelayedInterleavedRequestsClearCancelProjectAndProviderSwitchAndMoveToSidebar() async throws {
        let dirA1 = try makeTempDir("winA-proj1")
        let dirA2 = try makeTempDir("winA-proj2")
        let dirB = try makeTempDir("winB-projB")
        defer {
            try? FileManager.default.removeItem(at: dirA1)
            try? FileManager.default.removeItem(at: dirA2)
            try? FileManager.default.removeItem(at: dirB)
        }

        let wsA = WorkspaceState(initialURL: dirA1, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        let wsB = WorkspaceState(initialURL: dirB, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer {
            wsA.teardownResources()
            wsB.teardownResources()
        }

        let tabA = EditorTab(
            id: UUID(),
            url: dirA1.appendingPathComponent("Alpha.swift"),
            title: "Alpha.swift",
            content: "let ALPHA_CODE_MARKER = 100\n",
            savedContent: "let ALPHA_CODE_MARKER = 100\n",
            language: .swift
        )
        wsA.openTabs = [tabA]
        wsA.activeTabID = tabA.id

        let tabB = EditorTab(
            id: UUID(),
            url: dirB.appendingPathComponent("Beta.swift"),
            title: "Beta.swift",
            content: "let BETA_CODE_MARKER = 200\n",
            savedContent: "let BETA_CODE_MARKER = 200\n",
            language: .swift
        )
        wsB.openTabs = [tabB]
        wsB.activeTabID = tabB.id

        let gateA = AsyncGate()
        let gateB = AsyncGate()
        let captureA = CapturedRequestsBox()
        let captureB = CapturedRequestsBox()

        var configA = makeFakeConfig(provider: "ProviderOne", apiURL: "http://127.0.0.1:1001/v1")
        let configB = makeFakeConfig(provider: "ProviderOne", apiURL: "http://127.0.0.1:1001/v1")

        wsA.aiChatStore.isChatEnabledProvider = { true }
        wsA.aiChatStore.configProvider = { configA }
        wsA.aiChatStore.chatTransport = { config, messages, _, _, _ in
            captureA.append(config: config, messages: messages)
            if captureA.count == 1 {
                try await gateA.enterAndWait()
            }
            return AIChatResponse(content: "ReplyA-\(captureA.count)", finishReason: "stop")
        }

        wsB.aiChatStore.isChatEnabledProvider = { true }
        wsB.aiChatStore.configProvider = { configB }
        wsB.aiChatStore.chatTransport = { config, messages, _, _, _ in
            captureB.append(config: config, messages: messages)
            if captureB.count == 1 {
                try await gateB.enterAndWait()
            }
            return AIChatResponse(content: "ReplyB-\(captureB.count)", finishReason: "stop")
        }

        // Draft and focus isolation
        wsA.aiChatStore.input = "Draft A"
        wsB.aiChatStore.input = "Draft B"
        let bFocusBefore = wsB.aiChatStore.focusNonce
        wsA.showAIChat()
        XCTAssertEqual(wsB.aiChatStore.focusNonce, bFocusBefore)
        XCTAssertEqual(wsB.aiChatStore.input, "Draft B")

        // Interleave Window A and Window B delayed requests
        let taskA = wsA.aiChatStore.send("Question from Window A", workspace: wsA)
        let taskB = wsB.aiChatStore.send("Question from Window B", workspace: wsB)
        await gateA.waitUntilEntered()
        await gateB.waitUntilEntered()

        // Cancel Window A while Window B is still in flight -> Window B must complete unaffected!
        wsA.aiChatStore.cancel()
        await gateB.release()
        await taskA?.value
        await taskB?.value

        XCTAssertFalse(wsA.aiChatStore.isSending)
        XCTAssertFalse(wsB.aiChatStore.isSending)
        XCTAssertEqual(wsA.aiChatStore.messages.filter { $0.role == .assistant }.count, 0)
        XCTAssertEqual(wsB.aiChatStore.messages.last?.text, "ReplyB-1")

        // Verify zero cross-leak in captured request bodies
        let bodyA1 = captureA.all()[0].messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        let bodyB1 = captureB.all()[0].messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(bodyA1.contains("ALPHA_CODE_MARKER"))
        XCTAssertFalse(bodyA1.contains("BETA_CODE_MARKER"))
        XCTAssertTrue(bodyB1.contains("BETA_CODE_MARKER"))
        XCTAssertFalse(bodyB1.contains("ALPHA_CODE_MARKER"))

        // Complete a turn in Window A (Project 1)
        await wsA.aiChatStore.send("Second question in Project 1", workspace: wsA)?.value
        XCTAssertEqual(wsA.aiChatStore.messages.last?.text, "ReplyA-2")

        // Clear Window B does NOT touch Window A
        wsB.aiChatStore.clear()
        XCTAssertTrue(wsB.aiChatStore.messages.isEmpty)
        XCTAssertFalse(wsA.aiChatStore.messages.isEmpty)

        // Provider/endpoint switch in Window A must NOT auto-forward old ProviderOne history to ProviderTwo
        configA = makeFakeConfig(provider: "ProviderTwo", apiURL: "http://127.0.0.1:2002/v1")
        await wsA.aiChatStore.send("Fresh question on ProviderTwo", workspace: wsA)?.value
        let bodyProviderTwo = captureA.all().last!.messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(bodyProviderTwo.contains("Fresh question on ProviderTwo"))
        XCTAssertFalse(bodyProviderTwo.contains("ReplyA-2"), "Provider switch must not auto-forward prior endpoint history")
        XCTAssertFalse(bodyProviderTwo.contains("Second question in Project 1"))

        // Switch project inside Window A (Project 1 -> Project 2) must NOT forward Project 1 history
        wsA.switchProject(to: dirA2)
        XCTAssertTrue(wsA.aiChatStore.messages.isEmpty, "Switching to a new project must isolate chat history")
        await wsA.aiChatStore.send("Question in Project 2", workspace: wsA)?.value
        let bodyProject2 = captureA.all().last!.messages.map { $0["content"] ?? "" }.joined(separator: "\n")
        XCTAssertTrue(bodyProject2.contains("Question in Project 2"))
        XCTAssertFalse(bodyProject2.contains("Fresh question on ProviderTwo"), "Project switch must not forward old project history")
        XCTAssertFalse(bodyProject2.contains("ALPHA_CODE_MARKER"))

        // Move to Sidebar from Window A's editor migrates ONLY to Window A's current project store, NOT Window B
        let editorA = makeEditorHost(workspace: wsA, tab: EditorTab(
            id: UUID(),
            url: dirA2.appendingPathComponent("P2.swift"),
            title: "P2.swift",
            content: "let p2 = 2\n",
            savedContent: "let p2 = 2\n",
            language: .swift
        ))
        defer { editorA.teardown() }
        editorA.inlineAIState.openDialog(
            tabID: wsA.focusedTabID!,
            range: NSRange(location: 0, length: 10),
            selectedText: "let p2 = 2",
            fileName: "P2.swift",
            language: "Swift",
            projectRootPath: wsA.aiProjectScopeKey
        )
        editorA.inlineAIState.messages.append(AIChatMessage(role: .user, text: "Inline P2 ask"))
        editorA.inlineAIState.messages.append(AIChatMessage(role: .assistant, text: "Inline P2 answer"))
        editorA.moveInlineAIToSidebar()

        XCTAssertEqual(wsA.aiChatStore.messages.map(\.text), ["Inline P2 ask", "Inline P2 answer"])
        XCTAssertTrue(wsB.aiChatStore.messages.isEmpty, "Move to sidebar in Window A must not touch Window B")
    }

    // MARK: - Item 07: Long selection truncation, emoji, truncated/empty response, tab switch & unmounted guard

    @MainActor
    func testItem07_InlineApplyBoundary5999_6000_6001WithEmojiAndUndoIntegrity() async throws {
        let dir = try makeTempDir("boundary-emoji")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        // Test 5,999 chars (5,998 'a' + 1 emoji '😀' -> 5,999 Characters, 6,000 UTF-16 units): ALLOWED
        let text5999 = String(repeating: "a", count: 5_998) + "😀"
        XCTAssertEqual(text5999.count, 5_999)
        XCTAssertEqual((text5999 as NSString).length, 6_000)

        let tab5999 = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("T5999.swift"),
            title: "T5999.swift",
            content: text5999,
            savedContent: text5999,
            language: .swift
        )
        let editor = makeEditorHost(workspace: ws, tab: tab5999)
        defer { editor.teardown() }

        editor.inlineAIState.isChatEnabledProvider = { true }
        editor.inlineAIState.configProvider = { self.makeFakeConfig() }
        editor.inlineAIState.chatTransport = { _, _, _, _, _ in
            AIChatResponse(content: "```swift\nlet replaced5999 = \"🎉\"\n```", finishReason: "stop")
        }

        editor.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: (text5999 as NSString).length))
        editor.openInlineAI(intent: .edit, initialPrompt: nil, autoSend: false)
        await editor.inlineAIState.send("Rewrite")?.value
        let reply5999 = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertEqual(AICodeText.evaluateInlineApply(message: reply5999, code: "let replaced5999 = \"🎉\""), .allowed)
        XCTAssertTrue(editor.applyInlineAICode("let replaced5999 = \"🎉\"", from: reply5999))
        XCTAssertEqual(editor.textView.string, "let replaced5999 = \"🎉\"")
        XCTAssertEqual(ws.statusMessage, L10n("ai.edit.applied"))

        // Test 6,000 chars (5,999 'b' + 1 emoji '😀' -> 6,000 Characters, 6,001 UTF-16 units): ALLOWED
        let text6000 = String(repeating: "b", count: 5_999) + "😀"
        XCTAssertEqual(text6000.count, 6_000)
        XCTAssertEqual((text6000 as NSString).length, 6_001)
        let tab6000 = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("T6000.swift"),
            title: "T6000.swift",
            content: text6000,
            savedContent: text6000,
            language: .swift
        )
        ws.openTabs.append(tab6000)
        ws.activeTabID = tab6000.id
        editor.syncWithTab(tab6000)
        editor.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: (text6000 as NSString).length))
        editor.openInlineAI(intent: .edit, initialPrompt: nil, autoSend: false)
        await editor.inlineAIState.send("Rewrite")?.value
        let reply6000 = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertEqual(AICodeText.evaluateInlineApply(message: reply6000, code: "let replaced6000 = true"), .allowed)
        XCTAssertTrue(editor.applyInlineAICode("let replaced6000 = true", from: reply6000))
        XCTAssertEqual(editor.textView.string, "let replaced6000 = true")

        // Test 6,001 chars (6,000 'c' + 1 emoji '😀' -> 6,001 Characters): FORBIDDEN, text & undo stack unchanged!
        let text6001 = String(repeating: "c", count: 6_000) + "😀"
        XCTAssertEqual(text6001.count, 6_001)
        let tab6001 = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("T6001.swift"),
            title: "T6001.swift",
            content: text6001,
            savedContent: text6001,
            language: .swift
        )
        ws.openTabs.append(tab6001)
        ws.activeTabID = tab6001.id
        editor.syncWithTab(tab6001)
        editor.textView._undoManager?.clearStack()
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        editor.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: (text6001 as NSString).length))
        editor.openInlineAI(intent: .edit, initialPrompt: nil, autoSend: false)
        await editor.inlineAIState.send("Rewrite")?.value
        let reply6001 = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))

        XCTAssertEqual(
            AICodeText.evaluateInlineApply(message: reply6001, code: "let bad = 1"),
            .blocked(reasonKey: "ai.apply.blockedTruncatedSelection")
        )
        let applied6001 = editor.applyInlineAICode("let bad = 1", from: reply6001)
        XCTAssertFalse(applied6001, "6,001-char truncated selection must forbid one-click replace")
        XCTAssertEqual(editor.textView.string, text6001, "Buffer text must be completely unchanged")
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false, "Undo stack must be completely unchanged")
        XCTAssertEqual(ws.statusMessage, L10n("ai.apply.blockedTruncatedSelection"))
    }

    @MainActor
    func testItem07_ExplanationTruncatedUnclosedFenceEmptyResponseTabSwitchAndUnmountedEditorRefuseApply() async throws {
        // 1. Parse finish_reason == "length" from raw OpenAI JSON
        let lengthJSON = Data(#"{"choices":[{"finish_reason":"length","message":{"content":"```swift\nlet a = 1\n```"}}]}"#.utf8)
        let parsedLength = try AIChatClient.parseChatResponse(from: lengthJSON)
        XCTAssertTrue(parsedLength.isTruncatedByLength)
        XCTAssertTrue(AICodeText.hasUnclosedCodeFence(in: "```swift\nlet x = 1\n"))
        XCTAssertFalse(AICodeText.hasUnclosedCodeFence(in: "```swift\nlet x = 1\n```"))

        let dir = try makeTempDir("apply-guards")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        let initialCode = "func greet() { print(\"hi\") }"
        let tabA = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("A.swift"),
            title: "A.swift",
            content: initialCode,
            savedContent: initialCode,
            language: .swift
        )
        let tabB = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("B.swift"),
            title: "B.swift",
            content: "let otherTab = true",
            savedContent: "let otherTab = true",
            language: .swift
        )
        ws.openTabs = [tabA, tabB]
        let editor = makeEditorHost(workspace: ws, tab: tabA)
        editor.textView._undoManager?.clearStack()

        let fullRange = NSRange(location: 0, length: (initialCode as NSString).length)
        editor.textView.selectionManager.setSelectedRange(fullRange)

        let nextResponse = MutableBox(AIChatResponse(content: "```swift\nlet example = 1\n```", finishReason: "stop"))
        editor.inlineAIState.isChatEnabledProvider = { true }
        editor.inlineAIState.configProvider = { self.makeFakeConfig() }
        editor.inlineAIState.chatTransport = { _, _, _, _, _ in nextResponse.value }

        // 2. Explanation intent must forbid one-click replace
        editor.openInlineAI(intent: .explain, initialPrompt: L10n("ai.chat.explainPrompt"), autoSend: false)
        await editor.inlineAIState.send(L10n("ai.chat.explainPrompt"), intent: .explain)?.value
        let explainMsg = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertFalse(editor.applyInlineAICode("let example = 1", from: explainMsg))
        XCTAssertEqual(ws.statusMessage, L10n("ai.apply.blockedExplanationOnly"))
        XCTAssertEqual(editor.textView.string, initialCode)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // 3. Truncated response (finish_reason == "length") refused in inline AND sidebar
        nextResponse.value = AIChatResponse(content: "```swift\nfunc partial() {}\n```", finishReason: "length")
        editor.openInlineAI(intent: .edit, initialPrompt: nil, autoSend: false)
        await editor.inlineAIState.send("Refactor", intent: .edit)?.value
        let lengthMsg = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertTrue(lengthMsg.isTruncatedResponse)
        XCTAssertFalse(editor.applyInlineAICode("func partial() {}", from: lengthMsg))
        XCTAssertFalse(ws.aiApplyCode("func partial() {}", from: lengthMsg))
        XCTAssertEqual(editor.textView.string, initialCode)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // 4. Unclosed code fence refused in inline AND sidebar
        nextResponse.value = AIChatResponse(content: "```swift\nfunc cutOff() {\n    let x = 1", finishReason: "stop")
        await editor.inlineAIState.send("Refactor again", intent: .edit)?.value
        let unclosedMsg = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertTrue(unclosedMsg.isTruncatedResponse)
        XCTAssertFalse(editor.applyInlineAICode("func cutOff() {\n    let x = 1", from: unclosedMsg))
        XCTAssertFalse(ws.aiApplyCode("func cutOff() {\n    let x = 1", from: unclosedMsg))
        XCTAssertEqual(editor.textView.string, initialCode)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // 5. Empty response refused (recorded as error; applying empty code also blocked)
        nextResponse.value = AIChatResponse(content: "<think>thinking only</think>   \n  ", finishReason: "stop")
        await editor.inlineAIState.send("Try empty", intent: .edit)?.value
        XCTAssertEqual(editor.inlineAIState.messages.last?.role, .error)
        XCTAssertEqual(editor.inlineAIState.messages.last?.text, L10n("ai.chat.emptyReply"))
        XCTAssertFalse(ws.aiApplyCode("   \n"))
        XCTAssertEqual(editor.textView.string, initialCode)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // 6. Valid edit reply, then TAB SWITCH before apply -> refused, neither tab mutated!
        nextResponse.value = AIChatResponse(content: "```swift\nfunc greet() { print(\"hello\") }\n```", finishReason: "stop")
        await editor.inlineAIState.send("Say hello", intent: .edit)?.value
        let validMsg = try XCTUnwrap(editor.inlineAIState.messages.last(where: { $0.role == .assistant }))
        XCTAssertEqual(AICodeText.evaluateInlineApply(message: validMsg, code: "func greet() { print(\"hello\") }"), .allowed)

        ws.activeTabID = tabB.id
        editor.syncWithTab(tabB)
        editor.textView._undoManager?.clearStack()
        XCTAssertFalse(editor.applyInlineAICode("func greet() { print(\"hello\") }", from: validMsg))
        XCTAssertEqual(editor.textView.string, "let otherTab = true")
        XCTAssertEqual(ws.openTabs[0].content, initialCode)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // 7. Unmounted / torn-down editor refuses both inline and sidebar apply without claiming success
        ws.activeTabID = tabA.id
        editor.syncWithTab(tabA)
        ws.unregisterEditorHandlers(for: .primary)
        editor.teardown()
        ws.statusMessage = ""
        XCTAssertFalse(editor.applyInlineAICode("func greet() { print(\"hello\") }", from: validMsg))
        XCTAssertFalse(ws.aiApplyCode("func greet() { print(\"hello\") }", from: validMsg))
        XCTAssertNotEqual(ws.statusMessage, L10n("ai.edit.applied"))
        XCTAssertEqual(ws.openTabs[0].content, initialCode)
    }

    @MainActor
    func testItem07_SidebarExplicitApplyAllowsNormalSelectionAndGuardsOverlongSelection() throws {
        let dir = try makeTempDir("sidebar-apply")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        let longText = String(repeating: "z", count: 6_001)
        let tab = EditorTab(
            id: UUID(),
            url: dir.appendingPathComponent("SidebarApply.swift"),
            title: "SidebarApply.swift",
            content: longText,
            savedContent: longText,
            language: .swift
        )
        let editor = makeEditorHost(workspace: ws, tab: tab)
        defer { editor.teardown() }
        editor.textView._undoManager?.clearStack()

        // Selecting all 6,001 chars without confirmation -> refused, buffer & undo stack untouched
        editor.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: (longText as NSString).length))
        var confirmCalls = 0
        ws.aiOverlongApplyConfirmationHandler = { selectedChars, maxChars in
            confirmCalls += 1
            XCTAssertEqual(selectedChars, 6_001)
            XCTAssertEqual(maxChars, 6_000)
            return false
        }
        XCTAssertFalse(ws.aiApplyCode("let short = 1"))
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertEqual(editor.textView.string, longText)
        XCTAssertFalse(editor.textView._undoManager?.canUndo ?? false)

        // Normal small selection (10 chars) applies cleanly without prompting
        editor.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 10))
        XCTAssertTrue(ws.aiApplyCode("0123456789"))
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertTrue(editor.textView.string.hasPrefix("0123456789"))
        XCTAssertEqual(ws.statusMessage, L10n("ai.edit.applied"))
    }

    @MainActor
    func testBatch2_NewLocalizationKeysHaveEnglishAndChineseFallbacks() {
        let keys = [
            "ai.chat.contextSensitiveFormat",
            "ai.chat.sensitiveContextSkipped",
            "ai.chat.selectionTruncatedNoticeFormat",
            "ai.apply.blockedTruncatedSelection",
            "ai.apply.blockedSensitiveContext",
            "ai.apply.blockedSelectionNotSent",
            "ai.apply.blockedTruncatedResponse",
            "ai.apply.blockedExplanationOnly",
            "ai.apply.overlongConfirmTitle",
            "ai.apply.overlongConfirmMessageFormat",
            "ai.apply.overlongConfirmReplace"
        ]
        for key in keys {
            let en = LocalizationManager.defaultEnglishStrings[key]
            let zh = LocalizationManager.fallbackSimplifiedChineseStrings[key]
            XCTAssertNotNil(en, "Missing EN fallback for \(key)")
            XCTAssertNotNil(zh, "Missing ZH fallback for \(key)")
            XCTAssertFalse(en?.isEmpty ?? true)
            XCTAssertFalse(zh?.isEmpty ?? true)
            if let en, let zh {
                XCTAssertTrue(
                    LocalizationManager.hasMatchingFormatSpecifiers(zh, reference: en),
                    "Mismatched format specifiers between EN and ZH for \(key)"
                )
            }
        }
    }
}
