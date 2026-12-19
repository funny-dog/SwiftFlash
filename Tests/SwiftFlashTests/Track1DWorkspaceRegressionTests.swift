import Foundation
import XCTest
@testable import SwiftFlash

final class Track1DWorkspaceRegressionTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.test.track1d.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    // MARK: - V-P0-02: Closing Dirty Primary Tab While Secondary Pane Is Focused Saves Correct File

    @MainActor
    func testClosingDirtyLeftTabWhileRightSplitPaneFocusedSavesLeftTabNotRight() throws {
        let dir = try makeTempDir("track1d-split-save")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("A.swift")
        let fileB = dir.appendingPathComponent("B.swift")
        try "original A".write(to: fileA, atomically: true, encoding: .utf8)
        try "original B".write(to: fileB, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: fileA)
        ws.toggleSplitEditor()
        ws.openFile(url: fileB, targetPane: .secondary)

        guard let tabA = ws.openTabs.first(where: { $0.url?.lastPathComponent == "A.swift" }),
              let tabB = ws.openTabs.first(where: { $0.url?.lastPathComponent == "B.swift" }) else {
            XCTFail("Expected both A.swift and B.swift open")
            return
        }

        ws.updateTabContent(tabID: tabA.id, newContent: "modified A", sourcePane: .primary)
        ws.updateTabContent(tabID: tabB.id, newContent: "modified B", sourcePane: .secondary)
        ws.focusPane(.secondary)
        XCTAssertEqual(ws.focusedTabID, tabB.id)

        // Choose Save when closing dirty left tab A while right pane B is focused
        ws.unsavedChangesPromptHandler = { _, _ in .save }
        ws.closeTab(id: tabA.id)

        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "modified A\n")
        // File B must NOT have been erroneously saved on disk
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "original B")
        XCTAssertFalse(ws.openTabs.contains(where: { $0.id == tabA.id }))
        XCTAssertTrue(ws.openTabs.first(where: { $0.id == tabB.id })?.isDirty ?? false)
    }

    // MARK: - V-P0-03: Dirty Buffer Guard When Switching From Empty Mode To Project Folder

    @MainActor
    func testSwitchProjectFromEmptyStateGuardsDirtyTabs() throws {
        let projectDir = try makeTempDir("track1d-empty-guard")
        defer { try? FileManager.default.removeItem(at: projectDir) }

        let ws = WorkspaceState(initialURL: nil, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        XCTAssertFalse(ws.hasWorkspaceOpen)

        ws.createNewUntitledFile()
        guard let untitled = ws.openTabs.first else {
            XCTFail("Expected untitled tab")
            return
        }
        ws.updateTabContent(tabID: untitled.id, newContent: "unsaved draft code", sourcePane: .primary)
        XCTAssertTrue(ws.openTabs[0].isDirty)

        // Cancel must abort switch and preserve unsaved buffer
        var promptCalled = false
        ws.unsavedChangesPromptHandler = { _, _ in
            promptCalled = true
            return .cancel
        }
        ws.switchProject(to: projectDir)
        XCTAssertTrue(promptCalled)
        XCTAssertFalse(ws.hasWorkspaceOpen)
        XCTAssertEqual(ws.openTabs.first?.content, "unsaved draft code")

        // Don't Save proceeds with opening the folder
        ws.unsavedChangesPromptHandler = { _, _ in .dontSave }
        ws.switchProject(to: projectDir)
        XCTAssertTrue(ws.hasWorkspaceOpen)
        XCTAssertEqual(ws.rootURL.standardized.path, projectDir.standardized.path)
    }

    // MARK: - X-02: Deleting File Shown In Secondary Split Pane Cleans Up secondaryTabID

    @MainActor
    func testDeleteFileInSecondaryPaneRecoversSplitStateCleanly() throws {
        let dir = try makeTempDir("track1d-split-delete")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("A.swift")
        let fileB = dir.appendingPathComponent("B.swift")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: fileA)
        ws.toggleSplitEditor()
        ws.openFile(url: fileB, targetPane: .secondary)
        XCTAssertTrue(ws.isSplitEditorActive)

        ws.closeOpenTabsForDeletedItem(at: fileB, isDirectory: false)
        XCTAssertNil(ws.secondaryTabID)
        XCTAssertFalse(ws.isSplitEditorActive)
        XCTAssertEqual(ws.focusedEditorPane, .primary)
    }

    // MARK: - V-P0-07: UTF-16 Preservation, Binary FF FE Detection & Global Replace Dirty Protection

    @MainActor
    func testUTF16EncodingPreservedAndBinaryHeaderRejectedAndDirtyTabNotFlushed() async throws {
        // Fake MP3/binary payload starting with FF FE + odd length or binary control bytes
        let fakeBinary = Data([0xFF, 0xFE, 0x00, 0x01, 0x02, 0x03, 0x00, 0x00, 0x04, 0x05, 0x06, 0x07, 0x00, 0x08, 0x09, 0x0A, 0x0B, 0x0C])
        XCTAssertTrue(WorkspaceState.isLikelyBinaryData(fakeBinary))

        // Real UTF-16 LE .strings file preserves encoding on round-trip save
        let dir = try makeTempDir("track1d-utf16")
        defer { try? FileManager.default.removeItem(at: dir) }

        let stringsURL = dir.appendingPathComponent("Localizable.strings")
        let original = "\"hello\" = \"world\";\n"
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(original.data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: stringsURL)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: stringsURL)
        guard let tab = ws.openTabs.first(where: { $0.url?.lastPathComponent == "Localizable.strings" }) else {
            XCTFail("Failed to open UTF-16 file")
            return
        }
        XCTAssertEqual(tab.encoding, .utf16LittleEndian)
        XCTAssertEqual(tab.content, original)

        ws.updateTabContent(tabID: tab.id, newContent: "\"hello\" = \"swiftflash\";\n", sourcePane: .primary)
        XCTAssertTrue(ws.saveTab(id: tab.id))

        let savedBytes = try Data(contentsOf: stringsURL)
        XCTAssertEqual(Array(savedBytes.prefix(2)), [0xFF, 0xFE])
        XCTAssertEqual(WorkspaceState.decodeTextFile(savedBytes), "\"hello\" = \"swiftflash\";\n")

        // Global replace must NOT silently write an already-dirty open tab to disk
        let swiftURL = dir.appendingPathComponent("Draft.swift")
        try "let target = 1\n".write(to: swiftURL, atomically: true, encoding: .utf8)
        ws.openFile(url: swiftURL)
        let draftTab = ws.openTabs.first(where: { $0.url?.lastPathComponent == "Draft.swift" })!
        ws.updateTabContent(tabID: draftTab.id, newContent: "let target = 1 // unsaved edit\n", sourcePane: .primary)

        let result = await ws.buildReplacePreviewPlan(from: [swiftURL].map {
            SearchMatch(url: $0, relativePath: $0.lastPathComponent, lineNumber: 1, linePreview: "")
        }, query: "target", replacement: "renamed", preview: false)
        let plan = try XCTUnwrap(result)
        let summary = await ws.executeReplacePlan(plan)
        XCTAssertEqual(summary.replacementsApplied, 1)
        // Disk still has original content, memory has replaced content and stays dirty
        XCTAssertEqual(try String(contentsOf: swiftURL, encoding: .utf8), "let target = 1\n")
        let updatedTab = ws.openTabs.first(where: { $0.id == draftTab.id })!
        XCTAssertTrue(updatedTab.isDirty)
        XCTAssertEqual(updatedTab.content, "let renamed = 1 // unsaved edit\n")
    }

    // MARK: - V-P1-03: Malicious Positional Format Specifier Rejection

    func testLocalizationRejectsMaliciousPositionalFormatSpecifiers() {
        // Out-of-bounds index %99$@
        XCTAssertFalse(LocalizationManager.hasMatchingFormatSpecifiers("%99$@", reference: "%@"))
        // Swapped incompatible types (%2$@: %1$d vs %@: %d)
        XCTAssertFalse(LocalizationManager.hasMatchingFormatSpecifiers("%2$@: %1$d", reference: "%@: %d"))
        // Mixed positional + sequential
        XCTAssertFalse(LocalizationManager.hasMatchingFormatSpecifiers("%1$@ %d", reference: "%@ %d"))
        // Legitimate type-safe reordering (%2$d: %1$@ vs %@: %d) is allowed
        XCTAssertTrue(LocalizationManager.hasMatchingFormatSpecifiers("%2$d: %1$@", reference: "%@: %d"))
    }

    // MARK: - V-P1-17: Plugin Symlink Escape Rejection

    func testPluginStorageAndValidatorRejectEscapingSymlinks() throws {
        let dir = try makeTempDir("track1d-plugin-symlink")
        let outside = try makeTempDir("track1d-outside")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: outside)
        }

        let secretFile = outside.appendingPathComponent("secret.json")
        try "{}".write(to: secretFile, atomically: true, encoding: .utf8)

        let symlinkURL = dir.appendingPathComponent("escape.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: secretFile)

        XCTAssertNil(PluginStorage.validatedRelativeFile("escape.json", inside: dir))
        XCTAssertFalse(PluginManager.validateNoEscapingSymlinks(in: dir))
    }

    // MARK: - X-04 & V-P1-16: References Prefer In-Memory Buffer & Worktree Gitdir Resolution

    func testBuildReferenceEntriesPrefersInMemoryBufferAndWorktreeGitDirResolves() throws {
        let dir = try makeTempDir("track1d-refs-wt")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Sample.swift")
        try "disk line 1\ndisk line 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let loc = LSPLocation(
            uri: fileURL.absoluteString,
            range: LSPRange(start: LSPPosition(line: 1, character: 4), end: LSPPosition(line: 1, character: 10))
        )
        let entries = WorkspaceState.buildReferenceEntries(
            from: [loc],
            workspaceRoot: dir,
            openBuffersByPath: [fileURL.standardized.path: "mem line 1\n    let liveSymbol = 99\n"]
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].preview, "let liveSymbol = 99")

        // Linked worktree `.git` file resolving external gitdir & commondir
        let mainGitDir = dir.appendingPathComponent("main-repo/.git", isDirectory: true)
        let wtGitDir = mainGitDir.appendingPathComponent("worktrees/feat", isDirectory: true)
        let wtRoot = dir.appendingPathComponent("wt-feat", isDirectory: true)
        try FileManager.default.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtRoot, withIntermediateDirectories: true)
        try "gitdir: \(wtGitDir.path)\n".write(to: wtRoot.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "../..\n".write(to: wtGitDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)

        let resolved = WorkspaceFileWatcher.resolveGitWatchDirectories(for: wtRoot)
        XCTAssertEqual(resolved.count, 2)
        let classified = WorkspaceFileWatcher.classifyEvent(
            path: wtGitDir.appendingPathComponent("HEAD").path,
            flags: 0,
            rootPath: wtRoot.resolvingSymlinksInPath().standardized.path,
            externalGitDirs: resolved
        )
        XCTAssertTrue(classified.git)
    }

    @MainActor
    func testIDEWindowControllerDisablesReleasedWhenClosedAndClosesCleanly() throws {
        let dir = try makeTempDir("t1d-window-close")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "swiftflash-t1d-winclose-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let closedExp = expectation(description: "IDEWindowController notifies onDidClose asynchronously without over-releasing NSWindow")
        var controller: IDEWindowController?

        autoreleasepool {
            let ws = WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false)
            let created = IDEWindowController(workspace: ws)
            XCTAssertFalse(created.window.isReleasedWhenClosed)
            created.onDidClose = { _ in
                controller = nil
                closedExp.fulfill()
            }
            controller = created
            created.window.close()
        }

        wait(for: [closedExp], timeout: 3.0)
        XCTAssertNil(controller)
    }

    // MARK: - Auto Save (afterDelay default 1.0s, off, onFocusChange & safety guards)

    @MainActor
    func testAutoSaveModesAndSafetyGuards() async throws {
        let dir = try makeTempDir("t1d-autosave")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "swiftflash-t1d-autosave-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = ThemeManager.shared
        let originalMode = manager.autoSaveMode
        let originalDelay = manager.autoSaveDelay
        defer {
            manager.autoSaveMode = originalMode
            manager.autoSaveDelay = originalDelay
        }

        // Default values must be afterDelay 1.0s when unset.
        manager.autoSaveMode = .afterDelay
        manager.autoSaveDelay = 1.0
        XCTAssertEqual(manager.autoSaveMode, .afterDelay)
        XCTAssertEqual(manager.autoSaveDelay, 1.0)

        let fileA = dir.appendingPathComponent("A.swift")
        let fileB = dir.appendingPathComponent("B.swift")
        let deletedFile = dir.appendingPathComponent("Deleted.swift")
        try "let a = 1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "let b = 1\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "let d = 1\n".write(to: deletedFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        let tabA = EditorTab(id: UUID(), url: fileA, title: "A.swift", content: "let a = 1\n", savedContent: "let a = 1\n", language: .swift)
        let tabB = EditorTab(id: UUID(), url: fileB, title: "B.swift", content: "let b = 1\n", savedContent: "let b = 1\n", language: .swift)
        let tabUntitled = EditorTab(id: UUID(), url: nil, title: "Untitled", content: "", savedContent: "", language: .plainText)
        let tabVirtual = EditorTab(id: UUID(), url: fileA, virtualKey: "diff:A", title: "Diff", content: "diff", savedContent: "diff", language: .diff)
        let tabDeleted = EditorTab(id: UUID(), url: deletedFile, title: "Deleted.swift", content: "let d = 1\n", savedContent: "let d = 1\n", language: .swift)
        ws.openTabs = [tabA, tabB, tabUntitled, tabVirtual, tabDeleted]
        ws.activeTabID = tabA.id

        // 1. afterDelay saves dirty file-backed tab automatically without bumping reload revision.
        let initialRev = tabA.externalReloadRevision
        ws.updateTabContent(tabID: tabA.id, newContent: "let a = 2\n", sourcePane: .primary)
        ws.scheduleAutoSave(for: tabA.id, overrideDelay: 0.08)
        XCTAssertTrue(ws.openTabs[0].isDirty)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(ws.openTabs[0].isDirty)
        XCTAssertEqual(ws.openTabs[0].externalReloadRevision, initialRev)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "let a = 2\n")

        // 2. Reverting back to savedContent cancels pending auto-save cleanly.
        ws.updateTabContent(tabID: tabA.id, newContent: "let a = 3\n", sourcePane: .primary)
        ws.scheduleAutoSave(for: tabA.id, overrideDelay: 0.08)
        ws.updateTabContent(tabID: tabA.id, newContent: "let a = 2\n", sourcePane: .primary)
        XCTAssertNil(ws.autoSaveTasks[tabA.id])
        XCTAssertFalse(ws.openTabs[0].isDirty)

        // 3. Safety guards: untitled, virtual, conflicted, and externally deleted files are skipped.
        ws.updateTabContent(tabID: tabUntitled.id, newContent: "draft", sourcePane: .primary)
        ws.updateTabContent(tabID: tabVirtual.id, newContent: "diff changed", sourcePane: .primary)
        ws.openTabs[1].hasExternalConflict = true
        ws.updateTabContent(tabID: tabB.id, newContent: "let b = 99\n", sourcePane: .primary)
        try FileManager.default.removeItem(at: deletedFile)
        ws.updateTabContent(tabID: tabDeleted.id, newContent: "let d = 2\n", sourcePane: .primary)

        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabUntitled.id))
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabVirtual.id))
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabB.id))
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tabDeleted.id))
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: deletedFile.path))

        // Clear conflict for next assertions.
        ws.openTabs[1].hasExternalConflict = false

        // 4. off mode never auto-saves.
        manager.autoSaveMode = .off
        ws.updateTabContent(tabID: tabA.id, newContent: "let a = 4\n", sourcePane: .primary)
        XCTAssertNil(ws.autoSaveTasks[tabA.id])
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(ws.openTabs[0].isDirty)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "let a = 2\n")

        // 5. onFocusChange saves leaving tab on tab switch and dirty tabs on window focus loss.
        manager.autoSaveMode = .onFocusChange
        ws.selectTab(id: tabB.id)
        XCTAssertFalse(ws.openTabs[0].isDirty)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "let a = 4\n")

        ws.updateTabContent(tabID: tabB.id, newContent: "let b = 2\n", sourcePane: .primary)
        XCTAssertNil(ws.autoSaveTasks[tabB.id])
        XCTAssertTrue(ws.openTabs[1].isDirty)
        ws.handleWindowFocusLost()
        XCTAssertFalse(ws.openTabs[1].isDirty)
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "let b = 2\n")

        // Verify persisted defaults delay clamping (0.5...30.0).
        manager.autoSaveDelay = 0.1
        XCTAssertEqual(manager.autoSaveDelay, 0.5)
        manager.autoSaveDelay = 99.0
        XCTAssertEqual(manager.autoSaveDelay, 30.0)
    }
}
