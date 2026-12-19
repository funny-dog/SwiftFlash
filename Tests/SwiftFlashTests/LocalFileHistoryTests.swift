import AppKit
import XCTest
@testable import SwiftFlash

@MainActor
final class LocalFileHistoryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let suite = "SwiftFlash.history.\(UUID().uuidString)"
    private var directory: URL { root.appendingPathComponent("History", isDirectory: true) }
    private var file: URL { root.appendingPathComponent("file.txt") }
    private lazy var store = LocalFileHistory(directory: directory)

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("start\n".utf8).write(to: file)
    }

    override func tearDown() async throws {
        store.flush()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func workspace() -> WorkspaceState {
        let ws = WorkspaceState(initialURL: root, userDefaults: UserDefaults(suiteName: suite)!)
        ws.fileHistory = store
        ws.openFile(url: file)
        return ws
    }

    private func texts(_ url: URL) async throws -> [String] {
        let entries = try await store.versions(for: url)
        return try entries.map { try store.read($0, for: url) }
    }

    func testReadOnlyActivityAndRepeatedAutosaves() async throws {
        let ws = workspace()
        defer { ws.teardownResources() }
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.selectTab(id: id)
        ws.updateActiveTabContent("start\n")
        XCTAssertEqual(ws.closeTab(id: id), .closed)
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        ws.openFile(url: file)
        let reopened = try XCTUnwrap(ws.focusedTabID)
        for n in 1...8 {
            ws.updateActiveTabContent("edit \(n)\n")
            XCTAssertTrue(ws.autoSaveTabIfNeeded(id: reopened))
        }
        let initial = try await texts(file)
        XCTAssertEqual(initial, ["start\n"])
        XCTAssertTrue(ws.saveActiveTab())
        XCTAssertTrue(ws.saveActiveTab())
        ws.updateActiveTabContent("temporary")
        ws.updateActiveTabContent("edit 8\n")
        let manual = try await texts(file)
        XCTAssertEqual(manual, ["edit 8\n", "start\n"])
        ws.updateActiveTabContent("final\n")
        XCTAssertTrue(ws.autoSaveTabIfNeeded(id: reopened))
        XCTAssertEqual(ws.closeTab(id: reopened), .closed)
        let closed = try await texts(file)
        XCTAssertEqual(closed, ["final\n", "edit 8\n", "start\n"])
    }

    func testUnavailableHistoryDoesNotBlockAutoSave() throws {
        let redirected = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: redirected)
        let ws = workspace()
        defer { ws.teardownResources() }
        ws.updateActiveTabContent("safe\n")
        XCTAssertTrue(ws.autoSaveTabIfNeeded(id: try XCTUnwrap(ws.focusedTabID)))
        store.flush()
        XCTAssertEqual(try Data(contentsOf: file), Data("safe\n".utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: redirected.path).isEmpty)
    }

    func testEditInterval() {
        let box = TextBufferBox("original")
        let start = ContinuousClock.now
        XCTAssertTrue(box.beginHistoryInterval(at: start))
        XCTAssertFalse(box.beginHistoryInterval(at: start.advanced(by: .seconds(599))))
        XCTAssertTrue(box.beginHistoryInterval(at: start.advanced(by: .seconds(600))))
    }

    func testRetentionIntegrityAndExclusions() async throws {
        for name in [".env.local", "secret.json", "id_ed25519", ".ssh/config"] {
            store.capture("private", for: root.appendingPathComponent(name))
        }
        store.capture(String(repeating: "a", count: DocumentPolicy.byteLimit + 1), for: file)
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        for n in 1...22 { store.capture("version \(n)", for: file) }
        store.capture("version 22", for: file)
        let versions = try await texts(file)
        XCTAssertEqual(versions, (3...22).reversed().map { "version \($0)" })
        let entries = try await store.versions(for: file)
        let newest = try XCTUnwrap(entries.first)
        let saved = directory.appendingPathComponent(newest.id)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try store.read(newest, for: root.appendingPathComponent("other")))
        try Data("tampered".utf8).write(to: saved)
        XCTAssertThrowsError(try store.read(newest, for: file))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: saved.path)
        let limited = LocalFileHistory(directory: directory, budget: newest.size * 2)
        let kept = try await limited.versions(for: file)
        XCTAssertEqual(kept.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testRestorePreviewsAndUndoesWithoutWritingThrough() async throws {
        let ws = workspace()
        defer { ws.teardownResources() }
        let editor = HighPerformanceEditorContainerView(workspace: ws)
        editor.syncWithTab(ws.focusedTab)
        ws.registerEditorHandlers(EditorPaneHandlers(
            applySaveCleanup: { [weak editor] in editor?.applySaveCleanup(id: $0, content: $1) ?? false }
        ), for: .primary)
        editor.replaceEntireDocument(with: "current\n")
        XCTAssertTrue(ws.saveActiveTab())
        ws.showFileHistory(for: ws.focusedTab)
        let target = try XCTUnwrap(ws.historyTab)
        let entries = try await store.versions(for: file)
        let entry = try XCTUnwrap(entries.last)
        let preview = try await store.preview(entry, for: target)
        XCTAssertTrue(preview.lines.contains("-current"))
        XCTAssertTrue(preview.lines.contains("+start"))
        XCTAssertTrue(ws.restoreHistory(preview.text, to: target))
        XCTAssertEqual(editor.textView.string, "start\n")
        XCTAssertEqual(try Data(contentsOf: file), Data("current\n".utf8))
        editor.textView._undoManager?.undo()
        XCTAssertEqual(ws.focusedTab?.content, "current\n")
        editor.replaceEntireDocument(with: "newer\n")
        XCTAssertFalse(ws.restoreHistory(preview.text, to: target))
        let history = try await texts(file)
        XCTAssertTrue(history.contains("current\n"))
    }

    func testWorkspaceReplaceAndRefactorCapturePreviousContents() async throws {
        let ws = workspace()
        defer { ws.teardownResources() }
        let other = root.appendingPathComponent("other.txt")
        try Data("start\n".utf8).write(to: other)
        let matches = [file, other].map { SearchMatch(url: $0, relativePath: $0.lastPathComponent, lineNumber: 1, linePreview: "start") }
        let built = await ws.buildReplacePreviewPlan(from: matches, query: "start", replacement: "next")
        let plan = try XCTUnwrap(built)
        let result = await ws.executeReplacePlan(plan)
        XCTAssertEqual(result.filesModified, 2)
        let edit = LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 0),
                                               end: LSPPosition(line: 0, character: 4)), newText: "last")
        XCTAssertEqual(ws.applyWorkspaceEdit(LSPWorkspaceEdit(changesByURI: [other.absoluteString: [edit]])), 1)
        let history = try await texts(other)
        XCTAssertEqual(history, ["next\n", "start\n"])
        let openHistory = try await texts(file)
        XCTAssertEqual(openHistory, ["start\n"])
    }
}
