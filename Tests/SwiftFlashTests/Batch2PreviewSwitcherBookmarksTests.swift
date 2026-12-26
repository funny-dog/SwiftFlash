import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SwiftFlash

@MainActor
final class Batch2PreviewSwitcherBookmarksTests: XCTestCase {
    private var baseDir: URL!
    private var rootA: URL!
    private var rootB: URL!
    private var tagsDir: URL!
    private var bookmarksDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var workspace: WorkspaceState!

    override func setUp() async throws {
        baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashBatch2-\(UUID().uuidString)", isDirectory: true)
        rootA = baseDir.appendingPathComponent("ProjectA", isDirectory: true)
        rootB = baseDir.appendingPathComponent("ProjectB", isDirectory: true)
        tagsDir = baseDir.appendingPathComponent("TagsStore", isDirectory: true)
        bookmarksDir = baseDir.appendingPathComponent("BookmarksStore", isDirectory: true)
        for dir in [rootA, rootB, tagsDir, bookmarksDir] {
            try FileManager.default.createDirectory(at: dir!, withIntermediateDirectories: true)
        }
        suiteName = "dev.swiftflash.tests.batch2.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        workspace = makeWorkspace(root: rootA)
    }

    override func tearDown() async throws {
        workspace.teardownResources()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: baseDir)
    }

    private func makeWorkspace(root: URL) -> WorkspaceState {
        WorkspaceState(
            initialURL: root,
            userDefaults: defaults,
            restoreLastProjectIfNil: false,
            fileTagsStorageDirectory: tagsDir,
            bookmarksStorageDirectory: bookmarksDir
        )
    }

    @discardableResult
    private func writeFile(_ relPath: String, content: String = "line1\nline2\nline3\n", in root: URL? = nil) throws -> URL {
        let base = root ?? rootA!
        let url = base.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.standardized
    }

    private func setPreviewEnabled(_ enabled: Bool) throws {
        let prefs = EditingPreferences(enablePreviewTabs: enabled)
        defaults.set(try JSONEncoder().encode(prefs), forKey: "swiftflash.editing")
    }

    // MARK: - 1. Preview Tabs

    func testSequentialPreviewReplacesSingleSlotAndDoubleClickPromotes() throws {
        let a = try writeFile("A.swift", content: "// A\n")
        let b = try writeFile("B.swift", content: "// B\n")
        let c = try writeFile("C.swift", content: "// C\n")

        workspace.openFile(url: a, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertTrue(workspace.openTabs[0].isPreview)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)

        workspace.openFile(url: b, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertTrue(workspace.openTabs[0].isPreview)
        XCTAssertEqual(workspace.activeTab?.url?.path, b.path)

        // Double-click / explicit non-preview open promotes B
        workspace.openFile(url: b, asPreview: false)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertFalse(workspace.openTabs[0].isPreview)

        // Next preview C opens in a new preview slot without replacing B
        workspace.openFile(url: c, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertFalse(workspace.openTabs[0].isPreview)
        XCTAssertTrue(workspace.openTabs[1].isPreview)
        XCTAssertEqual(workspace.activeTab?.url?.path, c.path)
    }

    func testPreviewDisabledUsesLegacyOpenBehavior() throws {
        try setPreviewEnabled(false)
        let a = try writeFile("A.swift")
        let b = try writeFile("B.swift")

        workspace.openFile(url: a, asPreview: true)
        workspace.openFile(url: b, asPreview: true)

        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertFalse(workspace.openTabs[0].isPreview)
        XCTAssertFalse(workspace.openTabs[1].isPreview)
    }

    func testFirstEditPromotesPreviewAndPreventsReplacement() throws {
        let a = try writeFile("A.swift", content: "original A\n")
        let b = try writeFile("B.swift", content: "original B\n")

        workspace.openFile(url: a, asPreview: true)
        let aID = try XCTUnwrap(workspace.activeTabID)
        XCTAssertTrue(workspace.openTabs[0].isPreview)

        workspace.updateTabContent(tabID: aID, newContent: "edited A\n", sourcePane: .primary)
        XCTAssertFalse(workspace.openTabs[0].isPreview)
        XCTAssertTrue(workspace.openTabs[0].isDirty)

        workspace.openFile(url: b, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertEqual(workspace.openTabs[0].content, "edited A\n")
        XCTAssertTrue(workspace.openTabs[0].isDirty)
        XCTAssertEqual(workspace.openTabs[1].url?.path, b.path)
        XCTAssertTrue(workspace.openTabs[1].isPreview)
    }

    func testPreviewNeverReplacesConflictOrSavingTab() throws {
        let a = try writeFile("A.swift", content: "A\n")
        let b = try writeFile("B.swift", content: "B\n")
        let c = try writeFile("C.swift", content: "C\n")

        workspace.openFile(url: a, asPreview: true)
        workspace.openTabs[0].hasExternalConflict = true
        workspace.openFile(url: b, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 2, "Conflicted preview tab must not be replaced")

        let bID = workspace.openTabs[1].id
        workspace.savingTabIDs.insert(bID)
        workspace.openFile(url: c, asPreview: true)
        workspace.savingTabIDs.remove(bID)
        XCTAssertEqual(workspace.openTabs.count, 3, "Saving preview tab must not be replaced")
    }

    func testPinPreviewPromotesAndSurvivesReopen() throws {
        let a = try writeFile("A.swift", content: "A\n")
        let b = try writeFile("B.swift", content: "B\n")

        workspace.openFile(url: a, asPreview: true)
        let aID = try XCTUnwrap(workspace.activeTabID)
        workspace.togglePin(aID)
        XCTAssertTrue(workspace.openTabs[0].isPinned)
        XCTAssertFalse(workspace.openTabs[0].isPreview)

        workspace.openFile(url: b, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertEqual(workspace.openTabs[0].url?.path, a.path)
        XCTAssertTrue(workspace.openTabs[0].isPinned)

        workspace.teardownResources()
        let reopened = makeWorkspace(root: rootA)
        defer { reopened.teardownResources() }
        XCTAssertEqual(reopened.openTabs.first?.url?.path, a.path)
        XCTAssertTrue(reopened.openTabs.first?.isPinned == true)
    }

    func testSplitPanePreviewSlotsAreIndependentAndProtectSharedTab() throws {
        let a = try writeFile("A.swift")
        let b = try writeFile("B.swift")
        let c = try writeFile("C.swift")
        let d = try writeFile("D.swift")

        workspace.openFile(url: a, targetPane: .primary, asPreview: true)
        workspace.toggleSplitEditor()
        workspace.openFile(url: b, targetPane: .secondary, asPreview: true)

        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)
        XCTAssertEqual(workspace.secondaryTab?.url?.path, b.path)

        // Replace primary preview with C; secondary B stays intact
        workspace.openFile(url: c, targetPane: .primary, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertEqual(workspace.activeTab?.url?.path, c.path)
        XCTAssertEqual(workspace.secondaryTab?.url?.path, b.path)

        // Show C in secondary as well; C is now shared by both panes and must not be replaced by D
        workspace.openInSecondaryPane(tabID: try XCTUnwrap(workspace.activeTabID))
        workspace.openFile(url: d, targetPane: .primary, asPreview: true)
        XCTAssertTrue(workspace.openTabs.contains(where: { $0.url?.path == c.path }))
        XCTAssertEqual(workspace.activeTab?.url?.path, d.path)
    }

    func testFailedPreviewOpenPreservesExistingPreview() throws {
        let a = try writeFile("A.swift", content: "keep me\n")
        let missing = rootA.appendingPathComponent("Missing.swift").standardized
        let binary = rootA.appendingPathComponent("Blob.bin").standardized
        try Data([0x00, 0x01, 0x02, 0x03, 0x00]).write(to: binary)

        workspace.openFile(url: a, asPreview: true)
        workspace.openFile(url: missing, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)

        workspace.openFile(url: binary, asPreview: true)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)
        XCTAssertEqual(workspace.activeTab?.content, "keep me\n")
    }

    // MARK: - 2. Ctrl+Tab MRU Switcher

    func testMRUTabSwitcherDisambiguatesNamesAndDoesNotMutateUntilCommit() throws {
        let a = try writeFile("dirA/Index.swift", content: "a\n")
        let b = try writeFile("dirB/Index.swift", content: "b\n")
        let c = try writeFile("Unique.swift", content: "c\n")

        workspace.openExternalURLs([a, b, c])
        let ids = workspace.openTabs.map(\.id)
        // Mark A dirty to verify dirty indicator without triggering save
        workspace.updateTabContent(tabID: ids[0], newContent: "modified a\n", sourcePane: .primary)
        // Visit B -> C -> A so MRU order starts [A, C, B]
        workspace.selectTab(id: ids[1])
        workspace.selectTab(id: ids[2])
        workspace.selectTab(id: ids[0])
        let historyBefore = workspace.tabHistory

        workspace.beginOrStepTabSwitcher(reverse: false)
        let state1 = try XCTUnwrap(workspace.tabSwitcher)
        XCTAssertEqual(state1.candidates.map(\.id), [ids[0], ids[2], ids[1]])
        XCTAssertEqual(state1.selectedIndex, 1)
        XCTAssertEqual(state1.candidates[0].disambiguatingPath, "dirA")
        XCTAssertEqual(state1.candidates[2].disambiguatingPath, "dirB")
        XCTAssertNil(state1.candidates[1].disambiguatingPath)
        XCTAssertTrue(state1.candidates[0].isDirty)

        // Stepping does NOT change focusedTabID or tabHistory
        workspace.beginOrStepTabSwitcher(reverse: false)
        XCTAssertEqual(workspace.tabSwitcher?.selectedIndex, 2)
        XCTAssertEqual(workspace.focusedTabID, ids[0])
        XCTAssertEqual(workspace.tabHistory, historyBefore)

        // Reverse step back to index 1 (C) and commit once
        workspace.beginOrStepTabSwitcher(reverse: true)
        XCTAssertEqual(workspace.tabSwitcher?.selectedIndex, 1)
        workspace.commitTabSwitcher()
        XCTAssertNil(workspace.tabSwitcher)
        XCTAssertEqual(workspace.focusedTabID, ids[2])
        XCTAssertEqual(workspace.tabHistory.first, ids[2])

        // Quick tap toggles right back to A
        workspace.beginOrStepTabSwitcher(reverse: false)
        workspace.commitTabSwitcher()
        XCTAssertEqual(workspace.focusedTabID, ids[0])

        // Adjacent tab order (Cmd+Shift+[ / ]) remains tab-bar order [A, B, C]
        workspace.selectAdjacentTab(delta: 1)
        XCTAssertEqual(workspace.focusedTabID, ids[1])
    }

    func testTabSwitcherCancelsOnFocusLostAndPreservesSplitState() throws {
        let a = try writeFile("A.swift")
        let b = try writeFile("B.swift")
        workspace.openExternalURLs([a, b])
        workspace.openInSecondaryPane(tabID: workspace.openTabs[1].id)
        let originalFocused = workspace.focusedTabID
        let originalPane = workspace.focusedEditorPane

        workspace.beginOrStepTabSwitcher(reverse: false)
        XCTAssertNotNil(workspace.tabSwitcher)

        workspace.handleWindowFocusLost()
        XCTAssertNil(workspace.tabSwitcher)
        XCTAssertEqual(workspace.focusedTabID, originalFocused)
        XCTAssertEqual(workspace.focusedEditorPane, originalPane)
        XCTAssertTrue(workspace.isSplitEditorActive)
    }

    // MARK: - 3. Searchable Navigation History Snapshot

    func testNavigationHistorySnapshotIsReadOnlyAndHandlesDeletedFile() throws {
        let a = try writeFile("A.swift", content: "1\n2\n3\n4\n5\n")
        let b = try writeFile("B.swift", content: "1\n2\n3\n4\n5\n")
        let history = workspace.navigationHistory
        history.record(NavigationLocation(url: a, line: 2, column: 1))
        history.record(NavigationLocation(url: b, line: 4, column: 1))
        _ = history.goBack(from: NavigationLocation(url: a, line: 5, column: 1))

        let beforeBack = history.canGoBack
        let beforeForward = history.canGoForward
        let snap1 = history.snapshot()
        let snap2 = history.snapshot()
        XCTAssertEqual(snap1, snap2)
        XCTAssertEqual(history.canGoBack, beforeBack)
        XCTAssertEqual(history.canGoForward, beforeForward)
        XCTAssertTrue(snap1.contains { $0.direction == .back && $0.location.url.path == a.path && $0.location.line == 2 })
        XCTAssertTrue(snap1.contains { $0.direction == .forward && $0.location.url.path == a.path && $0.location.line == 5 })

        // Jumping to valid entry works
        let validEntry = try XCTUnwrap(snap1.first { $0.location.url.path == a.path && $0.location.line == 2 })
        workspace.jumpToNavigationHistoryEntry(validEntry)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)

        // Jumping to deleted entry is safe
        try FileManager.default.removeItem(at: b)
        let deletedEntry = NavigationHistoryEntry(
            id: "deleted",
            location: NavigationLocation(url: b, line: 3, column: 1),
            direction: .back
        )
        workspace.jumpToNavigationHistoryEntry(deletedEntry)
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)
        XCTAssertFalse(workspace.openTabs.contains { $0.url?.path == b.path })
    }

    // MARK: - 4. Per-Project Line Bookmarks

    func testBookmarksPersistWithoutSourceSnippetsAndIsolateProjects() throws {
        let secret = "let superSecretToken = \"DO_NOT_STORE_IN_BOOKMARKS\""
        let fileA = try writeFile("Secret.swift", content: "line1\n\(secret)\nline3\n", in: rootA)
        let fileB = try writeFile("Other.swift", content: "other\n", in: rootB)

        XCTAssertTrue(workspace.toggleBookmark(at: fileA, line: 2))
        XCTAssertEqual(workspace.projectBookmarks.count, 1)

        // Verify stored JSON contains no source code snippet
        let storeURL = workspace.bookmarksCache.storageURL(for: rootA)
        let rawJSON = try String(contentsOf: storeURL, encoding: .utf8)
        XCTAssertFalse(rawJSON.contains(secret))
        XCTAssertFalse(rawJSON.contains("superSecretToken"))
        XCTAssertTrue(rawJSON.contains("Secret.swift"))

        // Switch to ProjectB — ProjectA bookmarks must not leak
        workspace.switchProject(to: rootB)
        XCTAssertTrue(workspace.projectBookmarks.isEmpty)
        XCTAssertTrue(workspace.toggleBookmark(at: fileB, line: 1))
        XCTAssertEqual(workspace.projectBookmarks.count, 1)

        // Reopen ProjectA — bookmark persists
        workspace.teardownResources()
        let reopenedA = makeWorkspace(root: rootA)
        defer { reopenedA.teardownResources() }
        XCTAssertEqual(reopenedA.projectBookmarks.count, 1)
        XCTAssertEqual(reopenedA.projectBookmarks[0].relativePath, "Secret.swift")
        XCTAssertEqual(reopenedA.projectBookmarks[0].line, 2)
    }

    func testBookmarksTrackLineEditsRenameAndInvalidRemoval() throws {
        let file = try writeFile("Track.swift", content: "l1\nl2\nl3\nl4\n")
        XCTAssertTrue(workspace.toggleBookmark(at: file, line: 3))

        // Insert 2 lines above bookmark (at offset 0) -> line 3 becomes line 5
        let beforeInsert = "l1\nl2\nl3\nl4\n"
        workspace.adjustBookmarksForEdit(
            in: file,
            oldText: beforeInsert,
            editedRange: NSRange(location: 0, length: 0),
            replacement: "new1\nnew2\n"
        )
        XCTAssertEqual(workspace.projectBookmarks.first?.line, 5)

        // Insert newline at column 1 of bookmarked line -> line 5 becomes line 6
        let afterInsert = "new1\nnew2\nl1\nl2\nl3\nl4\n"
        let nsAfter = afterInsert as NSString
        let line5Range = nsAfter.range(of: "l3")
        workspace.adjustBookmarksForEdit(
            in: file,
            oldText: afterInsert,
            editedRange: NSRange(location: line5Range.location, length: 0),
            replacement: "\n"
        )
        XCTAssertEqual(workspace.projectBookmarks.first?.line, 6)

        // Delete 1 line above -> line 6 becomes line 5
        let afterCol1 = nsAfter.replacingCharacters(in: NSRange(location: line5Range.location, length: 0), with: "\n")
        workspace.adjustBookmarksForEdit(
            in: file,
            oldText: afterCol1,
            editedRange: NSRange(location: 0, length: 5), // "new1\n"
            replacement: ""
        )
        XCTAssertEqual(workspace.projectBookmarks.first?.line, 5)

        // Rename file -> bookmark follows new relative path
        let renamed = rootA.appendingPathComponent("Renamed.swift").standardized
        try FileManager.default.moveItem(at: file, to: renamed)
        workspace.updateOpenTabsForRenamedItem(from: file, to: renamed, isDirectory: false)
        XCTAssertEqual(workspace.projectBookmarks.first?.relativePath, "Renamed.swift")
        XCTAssertEqual(workspace.projectBookmarks.first?.line, 5)

        // Delete file -> bookmark reported invalid and removable
        try FileManager.default.removeItem(at: renamed)
        let resolved = workspace.resolvedBookmarks()
        XCTAssertEqual(resolved.count, 1)
        XCTAssertFalse(resolved[0].isValid)
        XCTAssertEqual(workspace.removeInvalidBookmarks(), 1)
        XCTAssertTrue(workspace.projectBookmarks.isEmpty)
    }

    func testBookmarkAdjacentNavigationWrapsAcrossFiles() throws {
        let a = try writeFile("A.swift", content: "1\n2\n3\n4\n")
        let b = try writeFile("B.swift", content: "1\n2\n3\n4\n")
        workspace.openFile(url: a)
        workspace.toggleBookmark(at: a, line: 2)
        workspace.toggleBookmark(at: b, line: 3)

        workspace.editorStatus.cursorLine = 1
        XCTAssertTrue(workspace.jumpToAdjacentBookmark(next: true))
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)
        XCTAssertEqual(workspace.editorStatus.cursorLine, 2)

        XCTAssertTrue(workspace.jumpToAdjacentBookmark(next: true))
        XCTAssertEqual(workspace.activeTab?.url?.path, b.path)
        XCTAssertEqual(workspace.editorStatus.cursorLine, 3)

        // Wrap around to A:2
        XCTAssertTrue(workspace.jumpToAdjacentBookmark(next: true))
        XCTAssertEqual(workspace.activeTab?.url?.path, a.path)
        XCTAssertEqual(workspace.editorStatus.cursorLine, 2)

        // Previous wraps back to B:3
        XCTAssertTrue(workspace.jumpToAdjacentBookmark(next: false))
        XCTAssertEqual(workspace.activeTab?.url?.path, b.path)
        XCTAssertEqual(workspace.editorStatus.cursorLine, 3)
    }

    // MARK: - 5. Localization & Offscreen UI / Gutter Verification

    func testBatch2LocalizationKeysExistInEnglishAndSimplifiedChinese() {
        let keys = [
            "tree.previewTabs",
            "tree.previewTabsNote",
            "tab.preview.hint",
            "tabSwitcher.title",
            "tabSwitcher.current",
            "tabSwitcher.modified",
            "tabSwitcher.hint",
            "navHistory.title",
            "navHistory.searchPlaceholder",
            "navHistory.empty",
            "navHistory.noMatches",
            "navHistory.missingFile",
            "command.showNavigationHistory",
            "bookmarks.title",
            "bookmarks.list",
            "bookmarks.next",
            "bookmarks.previous",
            "bookmarks.searchPlaceholder",
            "bookmarks.empty",
            "bookmarks.noMatches",
            "bookmarks.outOfRange",
            "bookmarks.removeHelp",
            "bookmarks.clearInvalidCountFormat",
            "bookmarks.requiresWorkspace",
            "bookmarks.outsideWorkspace",
            "bookmarks.noneValid",
            "bookmarks.gutter.addFormat",
            "bookmarks.gutter.removeFormat",
            "bookmarks.status.addedFormat",
            "bookmarks.status.removedFormat",
            "bookmarks.status.clearedInvalidFormat",
            "command.toggleBookmark",
            "command.showBookmarks",
            "command.nextBookmark",
            "command.previousBookmark",
            "command.clearInvalidBookmarks"
        ]
        for key in keys {
            XCTAssertNotNil(LocalizationManager.defaultEnglishStrings[key], "Missing EN key: \(key)")
            XCTAssertNotNil(LocalizationManager.fallbackSimplifiedChineseStrings[key], "Missing zh-CN key: \(key)")
        }
    }

    func testOffscreenUIHostingModalsNarrowWindowAndGutterBookmarkMenu() throws {
        let a = try writeFile("dirA/Shared.swift", content: "line1\nline2\nline3\nline4\n")
        let b = try writeFile("dirB/Shared.swift", content: "line1\nline2\nline3\nline4\n")
        workspace.openFile(url: a, asPreview: true)
        workspace.openFile(url: b, asPreview: false)
        workspace.toggleBookmark(at: b, line: 2)
        workspace.navigationHistory.record(NavigationLocation(url: a, line: 1, column: 1))
        workspace.beginOrStepTabSwitcher(reverse: false)

        let narrowSize = NSSize(width: 540, height: 420)
        func layoutOffscreen<V: View>(_ view: V) {
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: narrowSize)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(hosting.fittingSize.width, 0)
            XCTAssertGreaterThan(hosting.fittingSize.height, 0)
        }

        layoutOffscreen(EditorWorkspaceView(workspace: workspace))
        if let state = workspace.tabSwitcher {
            layoutOffscreen(TabSwitcherOverlayView(workspace: workspace, state: state))
        } else {
            XCTFail("Expected tabSwitcher state")
        }
        layoutOffscreen(NavigationHistoryModalView(workspace: workspace))
        layoutOffscreen(BookmarksModalView(workspace: workspace))
        workspace.cancelTabSwitcher()

        // Verify EditorGutterView bookmark context menu does not interfere with selection & draws cleanly
        let container = HighPerformanceEditorContainerView(workspace: workspace, pane: .primary)
        container.frame = NSRect(origin: .zero, size: narrowSize)
        container.syncWithTab(workspace.activeTab)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.gutterView.bookmarkedLines, [1])
        let menu = container.gutterView.onContextMenuForLine?(1)
        XCTAssertNotNil(menu)
        XCTAssertGreaterThanOrEqual(menu?.items.count ?? 0, 5)
        XCTAssertTrue(menu?.items.first?.title.contains("2") == true)
        container.teardown()
    }
}
