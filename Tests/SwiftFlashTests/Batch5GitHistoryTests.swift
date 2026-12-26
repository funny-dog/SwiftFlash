import SwiftUI
import XCTest
@testable import SwiftFlash

@MainActor
final class Batch5GitHistoryTests: XCTestCase {
    private var repo: URL!
    private let path = "目录 [a]/测试 文件.swift"
    private var service: GitHistoryService { GitHistoryService(repo: repo) }

    @discardableResult
    private func git(_ args: String...) throws -> String {
        let result = GitService.runGit(["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args, in: repo)
        guard result.exitCode == 0 else {
            XCTFail(result.stderr)
            throw HistoryFailure.failed
        }
        return result.stdout.trimmingCharacters(in: .newlines)
    }

    override func setUp() async throws {
        repo = FileManager.default.temporaryDirectory.appendingPathComponent("FlashHistory-\(UUID())")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("目录 [a]"), withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Flash Tester")
        try git("config", "user.email", "test@example.invalid")
        try git("config", "core.autocrlf", "false")
    }

    override func tearDown() async throws {
        if let repo { try FileManager.default.removeItem(at: repo) }
    }

    private func commit(_ content: String, _ message: String, file: String? = nil) throws -> String {
        try Data(content.utf8).write(to: repo.appendingPathComponent(file ?? path))
        try git("add", "-A")
        try git("commit", "-qm", message)
        return try git("rev-parse", "HEAD")
    }

    func testMergeGraphPaginationFiltersAndFirstParentDiff() async throws {
        let root = try commit("one\n", "初始")
        try git("switch", "-qc", "feature")
        let feature = try commit("one\ntwo\n", "literal [feat]")
        try git("switch", "-q", "main")
        let main = try commit("side\n", "independent", file: "other")
        try git("merge", "--no-ff", "feature", "-m", "merge")
        let first = try await service.page(scope: .repository, limit: 2)
        let second = try await service.page(scope: .repository, skip: 2, limit: 2, expectedHead: first.head)
        XCTAssertTrue(first.hasMore)
        XCTAssertFalse(second.hasMore)
        let commits = first.commits + second.commits
        XCTAssertEqual(commits.count, 4)
        XCTAssertEqual(commits.first?.parents, [main, feature])
        XCTAssertTrue(commits.first?.refs.contains("HEAD") == true)
        XCTAssertEqual(commits.last?.id, root)
        let lanes = HistoryLane.build(commits, filtered: false)
        XCTAssertEqual(lanes.first?.outgoing.map(\.to), [0, 1])
        XCTAssertEqual(lanes.last?.incoming, 1)
        XCTAssertTrue(HistoryLane.build(commits, filtered: true).allSatisfy { $0.outgoing.isEmpty })
        let files = try await service.files(first.head)
        XCTAssertEqual(files, [path])
        let diff = try await service.diff(first.head, path: path)
        XCTAssertTrue(diff.rawUnifiedDiff.contains("+two"))
        XCTAssertTrue(diff.rawUnifiedDiff.contains(path))
        XCTAssertFalse(diff.rows.isEmpty)
        let author = try await service.page(scope: .repository, filter: .author, query: "Tester")
        XCTAssertEqual(author.commits.count, 4)
        let matching = try await service.page(scope: .repository, query: "[feat]")
        XCTAssertEqual(matching.commits.map(\.id), [feature])
        let byPath = try await service.page(scope: .repository, filter: .path, query: path)
        XCTAssertTrue(byPath.commits.contains { $0.id == feature })
        XCTAssertFalse(byPath.commits.contains { $0.id == main })
        let byHash = try await service.page(scope: .repository, filter: .hash, query: String(main.prefix(8)))
        XCTAssertEqual(byHash.commits.map(\.id), [main])
        try git("switch", "-q", "feature")
        do {
            _ = try await service.page(scope: .repository, skip: 2, expectedHead: first.head)
            XCTFail("A page from the previous branch was accepted")
        } catch HistoryFailure.stale {}
    }

    func testBlameAndLineLogUseUnsavedCRLFBufferAndLiteralPath() async throws {
        let root = try commit("😀\r\nold\r\nthird\r\n", "first")
        let disk = "😀\r\n新行\r\nthird\r\n"
        let changed = try commit(disk, "edited")
        let text = "unsaved\r\n" + disk
        let range = (text as NSString).range(of: "新行\r\n")
        XCTAssertEqual(try GitHistoryService.selectedLines(in: text, range: range), 3...3)
        XCTAssertEqual(try GitHistoryService.mappedRange(in: text, head: Data(disk.utf8), selection: range), 2...2)
        let line = try await service.blame(path: path, text: text, line: 3)
        XCTAssertEqual(line?.id, changed)
        XCTAssertEqual(line?.author, "Flash Tester")
        let unsaved = try await service.blame(path: path, text: text, line: 1)
        XCTAssertNil(unsaved)
        let scope = GitHistoryScope.selection(path: path, source: UUID(), version: 0, range: range)
        let history = try await service.page(scope: scope, text: text)
        XCTAssertEqual(history.selection, 2...2)
        XCTAssertEqual(history.commits.map(\.id), [changed, root])
        XCTAssertEqual(try Data(contentsOf: repo.appendingPathComponent(path)), Data(disk.utf8))
        let newRange = (text as NSString).range(of: "unsaved")
        XCTAssertThrowsError(try GitHistoryService.mappedRange(in: text, head: Data(disk.utf8), selection: newRange))
        XCTAssertThrowsError(try GitHistoryService.mappedRange(in: "x\nx\n", head: Data("x\n".utf8),
                                                             selection: NSRange(location: 0, length: 1)))
    }

    func testUnavailableFilesAndInvalidFilters() async throws {
        do {
            _ = try await service.page(scope: .repository)
            XCTFail("Expected empty repo")
        } catch HistoryFailure.empty {}
        _ = try commit("x\u{0}y", "binary")
        do {
            _ = try await service.blame(path: path, text: "x", line: 1)
            XCTFail("Expected binary")
        } catch HistoryFailure.binary {}
        do {
            _ = try await service.blame(path: "missing", text: "x", line: 1)
            XCTFail("Expected untracked")
        } catch HistoryFailure.untracked {}
        do {
            _ = try await service.page(scope: .repository, filter: .hash, query: "--all")
            XCTFail("Expected invalid hash")
        } catch HistoryFailure.invalidHash {}
    }

    func testOpeningHistoryDoesNotSaveOrReplaceEditedTab() async throws {
        _ = try commit("old\n", "initial")
        let suite = "SwiftFlash.history.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ws = WorkspaceState(initialURL: repo, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer {
            ws.teardownResources()
            defaults.removePersistentDomain(forName: suite)
        }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repo
        ws.gitRepoTopLevelOwnerRootPath = ws.rootURL.standardized.path
        let url = repo.appendingPathComponent(path)
        ws.openFile(url: url, asPreview: true)
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.updateActiveTabContent("changed\n")
        XCTAssertFalse(ws.showsLineBlame)
        ws.openSelectionHistory(range: NSRange(location: 0, length: 2))
        let scope = try XCTUnwrap(ws.focusedTab?.gitHistoryScope)
        XCTAssertNotNil(ws.focusedTab?.virtualKey)
        XCTAssertTrue(ws.openTabs.first(where: { $0.id == id })?.isDirty == true)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old\n")
        let count = ws.openTabs.count
        ws.openGitHistory(scope)
        XCTAssertEqual(ws.openTabs.count, count)
        ws.openGitHistory()
        XCTAssertEqual(ws.focusedTab?.gitHistoryScope, .repository)
        XCTAssertEqual(ws.openTabs.count, count + 1)
    }

    func testHistoryLayoutAndBlameOverlay() async throws {
        let code = "let value = 42\n"
        _ = try commit("let value = 0\n", "Initial value")
        let revision = try commit(code, "Update value")
        let suite = "SwiftFlash.history.ui.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ws = WorkspaceState(initialURL: repo, userDefaults: defaults, restoreLastProjectIfNil: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer {
            window.contentView = nil
            ws.teardownResources()
            defaults.removePersistentDomain(forName: suite)
        }
        ws.isGitRepository = true
        ws.gitRepoTopLevel = repo
        ws.gitRepoTopLevelOwnerRootPath = ws.rootURL.standardized.path
        ws.openFile(url: repo.appendingPathComponent(path))
        let view = HighPerformanceEditorContainerView(workspace: ws)
        window.contentView = view
        defer { view.teardown() }
        ws.showsLineBlame = true
        view.layoutSubtreeIfNeeded()
        view.syncWithTab(ws.focusedTab)
        view.layoutSubtreeIfNeeded()
        view.textView.updateFrameIfNeeded()
        view.textView.layoutManager.layoutLines(in: view.textView.bounds)
        view.textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
        let endRect = try XCTUnwrap(view.textView.layoutManager.rectForOffset(14))
        XCTAssertTrue(view.scrollView.documentVisibleRect.contains(NSPoint(x: endRect.midX, y: endRect.midY)))
        let overlay = { view.textView.subviews.compactMap { $0 as? GitLineBlameButton }.first }
        for _ in 0..<60 where overlay()?.commitID == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(overlay()?.commitID, revision)
        XCTAssertFalse(try XCTUnwrap(overlay()).isHidden)
        XCTAssertGreaterThan(try XCTUnwrap(overlay()).frame.minX, endRect.maxX)
        XCTAssertEqual(view.textView.string, code)
        XCTAssertFalse(try XCTUnwrap(ws.focusedTab).isDirty)
        ws.showsLineBlame = false
        view.syncWithTab(ws.focusedTab)
        XCTAssertTrue(overlay()?.isHidden == true)

        ws.openGitHistory()
        let host = NSHostingView(rootView: GitHistoryView(workspace: ws, scope: .repository))
        host.sizingOptions = []
        window.contentView = host
        func scrolls(_ view: NSView) -> Int {
            (view is NSScrollView ? 1 : 0) + view.subviews.reduce(0) { $0 + scrolls($1) }
        }
        for width in [920, 410] {
            window.setContentSize(NSSize(width: width, height: 460))
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if scrolls(host) >= 3 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertGreaterThanOrEqual(scrolls(host), 3)
            XCTAssertEqual(host.bounds.width, CGFloat(width), accuracy: 1)
            if let dir = ProcessInfo.processInfo.environment["SWIFTFLASH_SNAPSHOT_DIR"] {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try image.write(to: URL(fileURLWithPath: dir).appendingPathComponent("history-\(width).png"))
            }
        }
    }
}
