import XCTest
@testable import SwiftFlash

@MainActor
final class Phase3SearchTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashPhase3Search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.phase3search.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testSearchHistoryIsolationDeduplicationAndLimit() {
        let projA = tempDir.appendingPathComponent("ProjA", isDirectory: true)
        let projB = tempDir.appendingPathComponent("ProjB", isDirectory: true)

        // Empty query is ignored
        let afterEmpty = WorkspaceSearchHistoryStore.record(
            WorkspaceSearchHistoryEntry(query: "   "),
            for: projA,
            userDefaults: defaults
        )
        XCTAssertTrue(afterEmpty.isEmpty)

        // Deduplicate & keep isolated across projects
        let entry1 = WorkspaceSearchHistoryEntry(query: "alpha", replaceQuery: "beta")
        WorkspaceSearchHistoryStore.record(entry1, for: projA, userDefaults: defaults)
        WorkspaceSearchHistoryStore.record(WorkspaceSearchHistoryEntry(query: "secretToken"), for: projB, userDefaults: defaults)
        WorkspaceSearchHistoryStore.record(WorkspaceSearchHistoryEntry(query: "alpha", replaceQuery: "beta"), for: projA, userDefaults: defaults)

        let listA = WorkspaceSearchHistoryStore.load(for: projA, userDefaults: defaults)
        let listB = WorkspaceSearchHistoryStore.load(for: projB, userDefaults: defaults)
        XCTAssertEqual(listA.count, 1)
        XCTAssertEqual(listA.first?.query, "alpha")
        XCTAssertEqual(listB.count, 1)
        XCTAssertEqual(listB.first?.query, "secretToken")

        // Cap at maxEntries
        for i in 0..<(WorkspaceSearchHistoryStore.maxEntries + 10) {
            WorkspaceSearchHistoryStore.record(
                WorkspaceSearchHistoryEntry(query: "term\(i)"),
                for: projA,
                userDefaults: defaults
            )
        }
        XCTAssertEqual(
            WorkspaceSearchHistoryStore.load(for: projA, userDefaults: defaults).count,
            WorkspaceSearchHistoryStore.maxEntries
        )

        WorkspaceSearchHistoryStore.clear(for: projA, userDefaults: defaults)
        XCTAssertTrue(WorkspaceSearchHistoryStore.load(for: projA, userDefaults: defaults).isEmpty)
        XCTAssertEqual(WorkspaceSearchHistoryStore.load(for: projB, userDefaults: defaults).count, 1)
    }

    func testSelectiveReplaceAndDiskChangeDetection() async throws {
        let fileURL = tempDir.appendingPathComponent("sample.txt")
        let initial = "foo one\nfoo two\nfoo three\n"
        try initial.data(using: .utf8)!.write(to: fileURL)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        let matches = [SearchMatch(url: fileURL, relativePath: "sample.txt", lineNumber: 1, linePreview: "foo one")]
        let planResult = await ws.buildReplacePreviewPlan(from: matches, query: "foo", replacement: "bar")
        var plan = try XCTUnwrap(planResult)
        XCTAssertEqual(plan.totalMatchCount, 3)

        // Deselect the second match only
        plan.setMatchSelected(fileID: plan.files[0].id, matchID: plan.files[0].matches[1].id, selected: false)
        XCTAssertEqual(plan.selectedMatchCount, 2)

        let report = await ws.executeReplacePlan(plan)
        XCTAssertEqual(report.filesModified, 1)
        XCTAssertEqual(report.replacementsApplied, 2)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "bar one\nfoo two\nbar three\n")

        // Now modify disk after building a second plan — must skip safely!
        let plan2Result = await ws.buildReplacePreviewPlan(from: matches, query: "bar", replacement: "baz")
        let plan2 = try XCTUnwrap(plan2Result)
        try "changed externally\n".data(using: .utf8)!.write(to: fileURL)
        let report2 = await ws.executeReplacePlan(plan2)
        XCTAssertEqual(report2.filesModified, 0)
        XCTAssertEqual(report2.filesSkipped, 1)
        XCTAssertEqual(report2.outcomes.first?.kind, .skippedModifiedAfterPreview)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "changed externally\n")
    }

    func testUTF8BOMAndPermissionsPreserved() async throws {
        let fileURL = tempDir.appendingPathComponent("script.sh")
        var bytes = SafeTextFileIO.utf8BOM
        bytes.append(Data("echo hello\r\n".utf8))
        try bytes.write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fileURL.path)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        let planResult = await ws.buildReplacePreviewPlan(
            from: [SearchMatch(url: fileURL, relativePath: "script.sh", lineNumber: 1, linePreview: "echo hello")],
            query: "hello",
            replacement: "world"
        )
        let plan = try XCTUnwrap(planResult)
        let report = await ws.executeReplacePlan(plan)
        XCTAssertEqual(report.filesModified, 1)

        let outData = try Data(contentsOf: fileURL)
        XCTAssertTrue(outData.starts(with: SafeTextFileIO.utf8BOM))
        let outText = String(data: outData.dropFirst(3), encoding: .utf8)
        XCTAssertEqual(outText, "echo world\r\n")
        XCTAssertEqual(SafeTextFileIO.readPOSIXPermissions(at: fileURL), 0o755)
    }

    func testTruncatedDirectReplaceAndPreviewOnlyTouchListedMatches() async throws {
        let url = tempDir.appendingPathComponent("input.txt")
        let bom = SafeTextFileIO.utf8BOM
        try (bom + Data("foo\r\nfoo foo\r\nfoo\r\n".utf8)).write(to: url)
        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: url)
        let matches = [SearchMatch(url: url, relativePath: "input.txt", lineNumber: 2, linePreview: "foo foo", matchCount: 2)]
        ws.searchQuery = "foo"
        ws.globalReplaceQuery = "bar"
        ws.searchResults = matches
        ws.searchState.isResultTruncated = true
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path, query: "foo", options: ws.currentSearchOptions,
            isTruncated: true, totalOccurrences: 2, matchingLineCount: 1, matchingFileCount: 1)
        let preview = await ws.buildReplacePreviewPlan(from: matches, query: "foo", replacement: "bar")
        XCTAssertEqual(preview?.totalMatchCount, 2)
        XCTAssertEqual(preview?.files.first?.matches.first?.lineNumber, 2)
        ws.startReplace(.file(url))
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(ws.searchState.lastReplaceReport?.replacementsApplied, 2)
        XCTAssertEqual(try Data(contentsOf: url), bom + Data("foo\r\nbar bar\r\nfoo\r\n".utf8))
    }

    func testCancelledReplaceDoesNotWrite() async throws {
        let file = tempDir.appendingPathComponent("a.txt")
        try Data("foo".utf8).write(to: file)
        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults)
        defer { ws.teardownResources() }
        let matches = [SearchMatch(url: file, relativePath: "a.txt", lineNumber: 1, linePreview: "foo")]
        let preview = await ws.buildReplacePreviewPlan(from: matches, query: "foo", replacement: "bar")
        let plan = try XCTUnwrap(preview)
        let task = Task { await ws.executeReplacePlan(plan) }
        task.cancel()
        let report = await task.value
        XCTAssertTrue(report.wasCancelled)
        XCTAssertEqual(try Data(contentsOf: file), Data("foo".utf8))
    }

    func testCancelBetweenFilesKeepsFirstEditAndSkipsSecond() async throws {
        let files = ["a.txt", "b.txt"].map { tempDir.appendingPathComponent($0) }
        for file in files { try Data("foo".utf8).write(to: file) }
        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.openFile(url: files[0])
        ws.updateActiveTabContent("é foo 👋 foo")
        ws.searchUseRegex = true
        let matches = files.map { SearchMatch(url: $0, relativePath: $0.lastPathComponent, lineNumber: 1, linePreview: "") }
        let preview = await ws.buildReplacePreviewPlan(from: matches, query: "f(oo)", replacement: "$1!")
        let plan = try XCTUnwrap(preview)
        ws.onReplaceAllTextInActiveEditor = { [weak ws] text in
            ws?.updateActiveTabContent(text)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let report = await Task { await ws.executeReplacePlan(plan) }.value
        XCTAssertTrue(report.wasCancelled)
        XCTAssertEqual(report.filesModified, 1)
        XCTAssertEqual(report.filesSkipped, 1)
        XCTAssertEqual(ws.focusedTab?.content, "é oo! 👋 oo!")
        XCTAssertEqual(try Data(contentsOf: files[1]), Data("foo".utf8))
    }

    func testReplaceRejectsSymlinkOutsideWorkspace() throws {
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        try "secret foo".data(using: .utf8)!.write(to: outsideFile)
        let symlinkURL = tempDir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        XCTAssertFalse(SafeTextFileIO.isInsideWorkspace(symlinkURL, rootURL: tempDir))
    }

    func testFallbackSearchTruncationAndOpenMemoryContent() throws {
        let fileURL = tempDir.appendingPathComponent("many.txt")
        let lines = (1...20).map { "needle line \($0)" }.joined(separator: "\n")
        try lines.data(using: .utf8)!.write(to: fileURL)

        let res = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "needle",
            options: WorkspaceSearchOptions(),
            files: [fileURL],
            rootPath: tempDir.standardized.path,
            maxMatches: 5
        )
        XCTAssertEqual(res.matches.count, 5)
        XCTAssertTrue(res.isTruncated)

        let memRes = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "UNSAVED_TOKEN",
            options: WorkspaceSearchOptions(),
            files: [fileURL],
            rootPath: tempDir.standardized.path,
            openBuffers: [fileURL.standardized.path: "first\nUNSAVED_TOKEN here\n"]
        )
        XCTAssertEqual(memRes.matches.count, 1)
        XCTAssertTrue(memRes.matches[0].isMemoryContent)
        XCTAssertEqual(memRes.matches[0].lineNumber, 2)
    }

    func testCancelGlobalSearchMarksCancelledAndProjectSwitchClearsState() throws {
        let projA = tempDir.appendingPathComponent("A", isDirectory: true)
        let projB = tempDir.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)

        let ws = WorkspaceState(initialURL: projA, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.searchQuery = "hello"
        ws.performGlobalSearch(debounceMs: 5000)
        XCTAssertTrue(ws.isSearching)
        ws.cancelGlobalSearch()
        XCTAssertFalse(ws.isSearching)
        XCTAssertEqual(ws.searchState.status, .cancelled)

        ws.searchQuery = "stale"
        ws.searchResults = [SearchMatch(url: projA.appendingPathComponent("a.txt"), relativePath: "a.txt", lineNumber: 1, linePreview: "stale")]
        ws.switchProject(to: projB)
        XCTAssertTrue(ws.searchResults.isEmpty)
        XCTAssertEqual(ws.searchQuery, "")
    }
}
