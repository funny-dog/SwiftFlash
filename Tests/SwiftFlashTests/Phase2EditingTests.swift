import AppKit
import SwiftUI
import XCTest
@testable import SwiftFlash

@MainActor
final class Phase2EditingTests: XCTestCase {
    private let suite = "swiftflash.editing.tests." + UUID().uuidString
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ name: String, _ text: String = "value") throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testCompareFilesUsesUnsavedBuffersOutsideGit() async throws {
        let left = try write("a/同名.txt", "original\n")
        let right = try write("b/同名.txt", "disk\n")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: left)
        ws.updateActiveTabContent("-- old\n")
        ws.openFile(url: right)
        ws.updateActiveTabContent("++ b/new\n")
        await ws.compareFiles(left, right).value
        let key = try XCTUnwrap(ws.focusedTab?.virtualKey)
        let ctx = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey[key])
        XCTAssertEqual(ctx.displayMode, .sideBySide)
        XCTAssertEqual(ctx.origin, .files(left, right))
        XCTAssertNil(ctx.parsed.relativePath)
        XCTAssertEqual(ctx.parsed.rows.last?.oldText, "-- old")
        XCTAssertEqual(ctx.parsed.rows.last?.newText, "++ b/new")
        XCTAssertEqual(ws.openTabs.filter(\.isDirty).count, 2)
        XCTAssertEqual(try String(contentsOf: left, encoding: .utf8), "original\n")
        XCTAssertEqual(try String(contentsOf: right, encoding: .utf8), "disk\n")
        ws.setDiffDisplayMode(key: key, mode: .unified)
        await ws.compareFiles(left, right).value
        XCTAssertEqual(ws.openTabs.count, 3)
        XCTAssertEqual(ws.gitWorkflow.diffSessionsByKey[key]?.displayMode, .unified)
    }

    func testCompareDiskFilesDecodesTextAndHandlesWhitespaceAndBinary() async throws {
        let left = try write("left.txt", "你好 A\n")
        let right = try write("right.txt")
        try "你好  A\n".write(to: right, atomically: true, encoding: .utf16)
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        await ws.compareFiles(left, right).value
        let key = try XCTUnwrap(ws.focusedTab?.virtualKey)
        XCTAssertEqual(ws.gitWorkflow.diffSessionsByKey[key]?.parsed.rows.last?.newText, "你好  A")
        ws.reloadDiffSession(key: key, ignoreWhitespace: true)
        await ws.gitWorkflow.comparisonTask?.value
        XCTAssertEqual(ws.gitWorkflow.diffSessionsByKey[key]?.parsed.rawUnifiedDiff, "")
        let binary = try write("binary", "a\u{0}b")
        await ws.compareFiles(left, binary).value
        XCTAssertEqual(ws.openTabs.count, 1)
        XCTAssertEqual(ws.statusMessage, L10n("compare.failed"))
    }

    func testFileDiffCapsLongLinesAndKeepsUnifiedContent() async throws {
        let line = String(repeating: "abc", count: 1600)
        let left = try write("before", "first\r\n\(line)\r\n")
        let right = try write("after", "first\r\nchanged\r\n")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        await ws.compareFiles(left, right).value
        let parsed = try XCTUnwrap(ws.gitWorkflow.diffSessionsByKey.values.first?.parsed)
        XCTAssertTrue(parsed.isTruncatedForPerformance)
        XCTAssertTrue(parsed.rawUnifiedDiff.contains(line))
        XCTAssertEqual(parsed.rows.last?.newLineNumber, 2)
        XCTAssertTrue(parsed.rows.last?.oldText.hasSuffix("…") == true)
    }

    func testDiffColumnsScrollIndependentlyAndKeepRowsAligned() async throws {
        let link = DiffScrollLink()
        let rows = (0..<80).map { index in
            GitSideBySideRow(id: index, oldLineNumber: index, oldText: String(repeating: "a", count: 100),
                             oldKind: .deleted, newLineNumber: index, newText: String(repeating: "b", count: 150),
                             newKind: .added)
        }
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            ForEach([true, false], id: \.self) { left in
                DiffColumn(rows: rows, left: left, font: .system(size: 13, design: .monospaced),
                           rowHeight: 20, link: link) { _ in }
            }
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrolls($0) }
        }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        let columns = scrolls(host)
        XCTAssertEqual(columns.count, 2)
        guard columns.count == 2 else { return }
        for column in columns {
            XCTAssertTrue(column.horizontalScroller?.isEnabled == true)
            XCTAssertFalse(column.autohidesScrollers)
            XCTAssertEqual(column.scrollerStyle, .legacy)
        }
        let left = columns[0].contentView, right = columns[1].contentView
        left.scroll(to: NSPoint(x: 120, y: 150))
        XCTAssertEqual(right.bounds.origin, NSPoint(x: 0, y: 150))
        right.scroll(to: NSPoint(x: 70, y: 280))
        XCTAssertEqual(left.bounds.origin, NSPoint(x: 120, y: 280))
        link.scroll(to: 500)
        XCTAssertEqual(left.bounds.origin, NSPoint(x: 120, y: 500))
        XCTAssertEqual(right.bounds.origin, NSPoint(x: 70, y: 500))
    }

    func testSplitHorizontalScrollersAndWrap() throws {
        let url = try write("long.txt", String(repeating: "wide ", count: 100))
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: url)
        ws.toggleSplitEditor()
        let left = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        let right = HighPerformanceEditorContainerView(workspace: ws, pane: .secondary)
        defer { left.teardown(); right.teardown() }
        for editor in [left, right] {
            editor.frame = NSRect(x: 0, y: 0, width: 350, height: 240)
            editor.layoutSubtreeIfNeeded()
            editor.syncWithTab(ws.focusedTab)
            editor.textView.layoutManager.layoutLines()
            editor.textView.updateFrameIfNeeded()
            XCTAssertTrue(editor.scrollView.hasHorizontalScroller)
            XCTAssertEqual(editor.scrollView.scrollerStyle, .legacy)
            XCTAssertGreaterThan(editor.textView.frame.width, editor.scrollView.contentSize.width)
            editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
            XCTAssertTrue(editor.scrollView.horizontalScroller?.isEnabled == true)
        }
        left.scrollView.contentView.scroll(to: NSPoint(x: 40, y: 0))
        XCTAssertGreaterThan(left.scrollView.documentVisibleRect.minX, 0)
        XCTAssertEqual(right.scrollView.documentVisibleRect.minX, 0)
        try write(".swiftflash/settings.json", #"{"wordWrap":true}"#)
        ws.projectSettingsCache.invalidate()
        left.syncWithTab(ws.activeTab)
        XCTAssertFalse(left.scrollView.hasHorizontalScroller)
        XCTAssertEqual(left.scrollView.documentVisibleRect.minX, 0)
    }

    func testSaveAsPreservesSourceAndRejectsOpenDestination() throws {
        let a = try write("a.txt", "原始\r\n")
        let b = try write("b.txt")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openExternalURLs([b, a])
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.updateActiveTabContent("修改😀\r\n")
        XCTAssertFalse(ws.saveAs(id: id, to: b))
        XCTAssertFalse(ws.saveAs(id: id, to: root.appendingPathComponent("missing/c.swift")))
        XCTAssertTrue(ws.focusedTab?.isDirty == true)
        XCTAssertEqual(ws.focusedTab?.url?.path, a.path)
        let c = root.appendingPathComponent("c.swift")
        XCTAssertTrue(ws.saveAs(id: id, to: c))
        XCTAssertEqual(ws.focusedTab?.language, .swift)
        XCTAssertEqual(ws.focusedTabID, id)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "原始\r\n")
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "value")
        XCTAssertEqual(try String(contentsOf: c, encoding: .utf8), "修改😀\r\n")
        XCTAssertEqual(ws.recentFiles.first?.path, c.path)
    }

    func testSaveAllStopsAtConflictAndKeepsUnsavedChanges() async throws {
        let a = try write("a.txt"), b = try write("b.txt"), c = try write("c.txt")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        for file in [a,b,c] {
            ws.openFile(url: file)
            ws.updateActiveTabContent("new")
        }
        try write("b.txt", "outside")
        ws.externalConflictPromptHandler = { _,_,_ in false }
        await ws.saveAll()
        XCTAssertEqual(ws.openTabs.map(\.isDirty), [false,true,true])
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "new\n")
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "outside")
        XCTAssertEqual(try String(contentsOf: c, encoding: .utf8), "value")
    }

    func testBOMSurvivesSaveAutoSaveAndProjectNewlineOverride() throws {
        let file = try write("note.txt")
        let bom = SafeTextFileIO.utf8BOM
        try (bom + Data("first".utf8)).write(to: file)
        try write(".swiftflash/settings.json", #"{"insertFinalNewline":false,"wordWrap":true}"#)
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: file)
        let id = try XCTUnwrap(ws.focusedTabID)
        XCTAssertTrue(ws.effectiveWordWrap)
        XCTAssertTrue(ws.preferences.finalNewline)
        for text in ["second", "third"] {
            ws.updateActiveTabContent(text)
            XCTAssertTrue(text == "second" ? ws.saveActiveTab() : ws.autoSaveTabIfNeeded(id: id))
            XCTAssertEqual(try Data(contentsOf: file), bom + Data(text.utf8))
        }
        try Data("plain\n".utf8).write(to: file)
        ws.reloadConflictedTab(id: id)
        XCTAssertTrue(ws.saveActiveTab())
        XCTAssertEqual(try Data(contentsOf: file), Data("plain\n".utf8))
    }

    func testPendingLargeFileRespectsFocusSessionAndProjectSwitch() async throws {
        let large = try write("large.txt", String(repeating: "x", count: 1_048_576))
        let small = try write("small.txt")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        ws.openFile(url: large)
        let pending = try XCTUnwrap(ws.openTasks[large.standardized])
        ws.openFile(url: small)
        await pending.value
        XCTAssertEqual(ws.focusedTab?.url, small)
        let id = try XCTUnwrap(ws.openTabs.first { $0.url == large }?.id)
        ws.selectTab(id: id)
        ws.teardownResources()

        let restored = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { restored.teardownResources() }
        let restore = try XCTUnwrap(restored.restoreTask)
        await restore.value
        XCTAssertEqual(restored.focusedTab?.url, large)
        XCTAssertEqual(restored.openTabs.count, 2)
        restored.closeTab(id: try XCTUnwrap(restored.focusedTabID))
        restored.openFile(url: large)
        let stale = try XCTUnwrap(restored.openTasks[large.standardized])
        let next = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
        restored.switchProject(to: next)
        await stale.value
        XCTAssertTrue(restored.openTabs.isEmpty)
    }

    func testTabsPinMoveHistoryAndSession() throws {
        let a = try write("a/file.txt"), b = try write("b/file.txt"), c = try write("c.txt")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openExternalURLs([a,b,c])
        let ids = ws.openTabs.map(\.id)
        XCTAssertEqual(ids.count, 3)
        XCTAssertTrue(ws.tabLabel(ws.openTabs[0]).contains("a"))
        ws.cycleTabs(reverse: false)
        XCTAssertEqual(ws.focusedTabID, ids[1])
        ws.cycleTabs(reverse: true)
        XCTAssertEqual(ws.focusedTabID, ids[2])
        ws.cyclingTabs = []
        ws.trackFocusedFile()
        ws.togglePin(ids[1])
        ws.moveTab(ids[0], to: ids[2])
        XCTAssertEqual(ws.openTabs.map(\.id), [ids[1],ids[2],ids[0]])
        let restored = WorkspaceState(initialURL: root, userDefaults: defaults)
        XCTAssertEqual(restored.openTabs.map { $0.url?.path }, [b.path,c.path,a.path])
        XCTAssertTrue(restored.openTabs[0].isPinned)
        restored.teardownResources()
        ws.openInSecondaryPane(tabID: ids[0])
        ws.tabViewStates[ids[0]] = TabViewState(scrollOffsetY: 23, selectedRange: NSRange(location: 2, length: 1))
        ws.closeTab(id: ids[0])
        ws.reopenClosedFile()
        XCTAssertEqual(ws.secondaryTab?.url?.path, a.path)
        XCTAssertEqual(ws.scrollOffsetY(for: try XCTUnwrap(ws.secondaryTabID)), 23)
        ws.closeMatchingTabs { _ in true }
        XCTAssertEqual(ws.openTabs.map(\.id), [ids[1]])
        ws.reopenClosedFile()
        XCTAssertEqual(ws.focusedTab?.url?.path, a.path)
    }

    func testFileTransferPreservesDirtyEditorAndRejectsEscapes() async throws {
        let file = try write("a/t.txt")
        let dir = file.deletingLastPathComponent()
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: file)
        let id = ws.focusedTabID
        ws.updateActiveTabContent("editing")
        XCTAssertEqual(WorkspaceState.topLevelItems([dir,file,file]).count, 1)
        await ws.transferFiles([dir], into: dir, move: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let escape = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: root.deletingLastPathComponent())
        await ws.transferFiles([file], into: escape, move: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        await ws.transferFiles([file], into: root, move: true)
        XCTAssertEqual(ws.focusedTabID, id)
        XCTAssertEqual(ws.focusedTab?.content, "editing")
        XCTAssertEqual(ws.focusedTab?.url?.path, root.appendingPathComponent("t.txt").path)
        XCTAssertTrue(ws.focusedTab?.isDirty == true)
        let moved = try XCTUnwrap(ws.focusedTab?.url)
        await ws.transferFiles([moved], into: root, move: false)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("t 2.txt"), encoding: .utf8), "value")
    }

    func testScopedRegexUnicodeAndWordMatching() {
        let text = "😀foo foo_x foo=23\r\nfoo=45"
        let scope = (text as NSString).range(of: "foo=23")
        let matches = EditorFindEngine.findMatches(in: text, query: "foo", isCaseSensitive: true, isRegex: false, wholeWord: true)
        XCTAssertEqual(matches.count, 3)
        let result = EditorFindEngine.replaceAll(in: text, query: #"foo=(\d+)"#, replacement: "值$1", isCaseSensitive: true, isRegex: true, wholeWord: true, scope: scope)
        XCTAssertEqual(result.updatedText, "😀foo foo_x 值23\r\nfoo=45")
        let state = EditorFindState()
        state.isRegex = true
        state.findQuery = "["
        state.recomputeMatches(in: text)
        XCTAssertTrue(state.invalidRegex)
        state.findQuery = "a"
        state.recomputeMatches(in: String(repeating: "a", count: 5001))
        XCTAssertTrue(state.truncated)
        XCTAssertEqual(state.matches.count, 5000)
    }

    func testEditorConfigOverridesAndCleanup() throws {
        try write(".editorconfig", "root = true\n[*]\nindent_style = space\nindent_size = 4\ntrim_trailing_whitespace = true\n")
        try write("src/.editorconfig", "[**/*.{js,ts}]\nindent_size = 2\ninsert_final_newline = true\nend_of_line = crlf")
        let url = try write("src/sub/a.ts", "hello  ")
        var cache = EditorConfigCache()
        let rules = cache.rules(for: url)
        XCTAssertEqual(rules.indent(for: "", preferences: .init()), .spaces(2))
        XCTAssertEqual(rules.cleaned("hello  ", preferences: .init(), markdown: false, lineEnding: .carriageReturnLineFeed, manualEnding: false), "hello\r\n")
        try write("src/.editorconfig", "[*.ts]\nindent_size=unset\nindent_style=tab\ntab_width=8")
        XCTAssertEqual(cache.rules(for: url).indent(for: "", preferences: .init()), .tabs(8))
        var prefs = EditingPreferences()
        prefs.trim = true
        XCTAssertEqual(EditorRules().cleaned("line  \n", preferences: prefs, markdown: true, lineEnding: .lineFeed, manualEnding: false), "line  \n")
        let filter = ExplorerFilter(showHidden: false, excluded: "dist, *.tmp")
        XCTAssertFalse(filter.allows("src/dist/output.txt"))
        XCTAssertFalse(filter.allows(".hidden/a"))
        XCTAssertFalse(filter.allows("b.tmp"))
        XCTAssertTrue(filter.allows("a.txt"))
        let nested = ExplorerFilter(excluded: "**/cache/**")
        XCTAssertFalse(nested.allows("src/cache/a.txt"))
        XCTAssertTrue(nested.allows("src/notcache/a.txt"))
    }

    func testScopeTracksEditsAndSaveCleanupIsUndoable() throws {
        try write(".editorconfig", "root=true\n[*]\ntrim_trailing_whitespace=true\ninsert_final_newline=true")
        let file = try write("scope.txt", "foo  \nfoo foo")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: file)
        let editor = HighPerformanceEditorContainerView(workspace: ws)
        editor.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        editor.syncWithTab(ws.focusedTab)
        ws.registerEditorHandlers(EditorPaneHandlers(
            replaceText: { [weak editor] in editor?.replaceRange($0, with: $1) },
            applySaveCleanup: { [weak editor] in editor?.applySaveCleanup(id: $0, content: $1) ?? false }
        ), for: .primary)
        ws.findState.findQuery = "foo"
        ws.findState.replaceQuery = "😀"
        ws.findState.isFindBarVisible = true
        ws.recomputeFindMatches()
        ws.findState.scope = NSRange(location: 6, length: 3)
        editor.replaceRange(NSRange(location: 0, length: 0), with: "x")
        XCTAssertEqual(ws.findState.scope, NSRange(location: 7, length: 3))
        ws.replaceAllInActiveFile()
        XCTAssertEqual(ws.findState.scope, NSRange(location: 7, length: 2))
        XCTAssertEqual(ws.focusedTab?.content, "xfoo  \n😀 foo")
        editor.textView.selectionManager.setSelectedRange(NSRange(location: 10, length: 0))
        XCTAssertTrue(ws.saveActiveTab())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "xfoo\n😀 foo\n")
        XCTAssertEqual(editor.textView.selectionManager.textSelections.first?.range.location, 8)
        XCTAssertFalse(ws.focusedTab?.isDirty ?? true)
        let renamed = root.appendingPathComponent("scope.swift")
        try FileManager.default.moveItem(at: file, to: renamed)
        ws.updateOpenTabsForRenamedItem(from: file, to: renamed, isDirectory: false)
        editor.syncWithTab(ws.focusedTab)
        XCTAssertEqual(editor.textView.currentLanguage, .swift)
        editor.textView._undoManager?.undo()
        XCTAssertEqual(ws.focusedTab?.content, "xfoo  \n😀 foo")
        XCTAssertTrue(ws.focusedTab?.isDirty == true)
    }

    func testBackgroundMoveAndSavePreserveSession() async throws {
        let file = try write("sub/a.txt")
        try write(".editorconfig", "root=true\n[*]\ninsert_final_newline=true")
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: file)
        ws.updateActiveTabContent("change")
        let key = file.deletingLastPathComponent().path
        ws.projectSessions[key] = ProjectSessionSnapshot(openTabs: ws.openTabs, activeTabID: ws.activeTabID,
            secondaryTabID: nil, isSplitEditorActive: false, tabViewStates: [:])
        ws.openTabs = []
        ws.activeTabID = nil
        await ws.transferFiles([file], into: root, move: true)
        let moved = root.appendingPathComponent("a.txt")
        XCTAssertEqual(ws.projectSessions[key]?.openTabs.first?.url?.path, moved.path)
        XCTAssertTrue(ws.saveAllDirtyTabsAcrossSessions())
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "change\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testLineCommandsAndMultiCursor() {
        XCTAssertEqual(EditorCommand.uniqueLines.transformed("b\r\na\r\nb\r\n", width: 4), "b\r\na\r\n")
        XCTAssertEqual(EditorCommand.ascending.transformed("b\na", width: 4), "a\nb")
        XCTAssertEqual(EditorCommand.spacesToTabs.transformed("    a    b\n", width: 4), "\ta    b\n")
        let tv = FlashTextView(string: "foo foo_bar foo", font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .white, lineHeightMultiplier: 1.4, wrapLines: false, isEditable: true,
            isSelectable: true, letterSpacing: 1, useSystemCursor: false, delegate: nil)
        tv.selectionManager.setSelectedRange(NSRange(location: 1,length: 0))
        tv.performEdit(.selectMatches)
        XCTAssertEqual(tv.selectionManager.textSelections.count, 2)
        tv.wrapLines = true
        XCTAssertEqual(tv.string, "foo foo_bar foo")
        XCTAssertEqual(tv.selectionManager.textSelections.count, 2)
    }

    func testShortcutConflictPersistenceAndReset() throws {
        func store() -> ShortcutStore {
            let menu = NSMenu()
            let sub = NSMenu()
            menu.addItem(withTitle: "File", action: nil, keyEquivalent: "").submenu = sub
            sub.addItem(withTitle: "First", action: Selector(("firstAction:")), keyEquivalent: "o")
            sub.addItem(withTitle: "Second", action: Selector(("secondAction:")), keyEquivalent: "s")
            let result = ShortcutStore(defaults: defaults)
            result.install(in: menu)
            return result
        }
        let keys = store()
        let first = try XCTUnwrap(keys.entries.first)
        keys.set(.init("s", .command), for: first)
        XCTAssertFalse(keys.error.isEmpty)
        keys.set(.init("u", [.command, .option]), for: first)
        XCTAssertEqual(store().display(forTitle: "First"), "⌥⌘U")
        keys.resetAll()
        XCTAssertEqual(store().display(forTitle: "First"), "⌘O")
        XCTAssertFalse(KeyBinding("q", .command).recordable)
    }
}
