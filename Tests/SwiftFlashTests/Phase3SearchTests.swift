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
        defer { ws.teardownResources() }
        let matches = try WorkspaceSearchEngine.searchFallback(
            query: "foo",
            options: ws.currentSearchOptions,
            files: [fileURL],
            rootPath: tempDir.standardized.path
        )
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
        let barMatches = try WorkspaceSearchEngine.searchFallback(
            query: "bar",
            options: ws.currentSearchOptions,
            files: [fileURL],
            rootPath: tempDir.standardized.path
        )
        let plan2Result = await ws.buildReplacePreviewPlan(from: barMatches, query: "bar", replacement: "baz")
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
        let matches = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "f(oo)",
            options: ws.currentSearchOptions,
            files: files,
            rootPath: tempDir.standardized.path,
            openBuffers: [files[0].standardized.path: "é foo 👋 foo"]
        ).matches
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

    func testRegexCrossLineNotMatchedBySearchIsNotReplacedInPreviewOrExecution() async throws {
        let fileURL = tempDir.appendingPathComponent("crossline.txt")
        let initial = "alpha\nbeta\nalpha beta\n"
        try Data(initial.utf8).write(to: fileURL)

        let options = WorkspaceSearchOptions(useRegex: true)
        let batch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: #"alpha\s+beta"#,
            options: options,
            files: [fileURL],
            rootPath: tempDir.standardized.path
        )
        XCTAssertFalse(batch.isTruncated)
        XCTAssertEqual(batch.matches.count, 1)
        XCTAssertEqual(batch.matches.first?.lineNumber, 3)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        ws.searchUseRegex = true
        ws.searchQuery = #"alpha\s+beta"#
        ws.globalReplaceQuery = "REPLACED"
        ws.searchResults = batch.matches
        ws.searchState.isResultTruncated = false
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path,
            query: ws.searchQuery,
            options: ws.currentSearchOptions,
            isTruncated: false,
            totalOccurrences: 1,
            matchingLineCount: 1,
            matchingFileCount: 1
        )

        let previewOpt = await ws.buildReplacePreviewPlan(
            from: batch.matches,
            query: ws.searchQuery,
            replacement: ws.globalReplaceQuery,
            preview: true
        )
        let preview = try XCTUnwrap(previewOpt)
        XCTAssertEqual(preview.totalMatchCount, 1, "Preview must only include line 3 match listed by search")
        XCTAssertEqual(preview.files.first?.matches.map(\.lineNumber), [3])

        ws.startReplace(.file(fileURL))
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(ws.searchState.lastReplaceReport?.replacementsApplied, 1)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "alpha\nbeta\nREPLACED\n")
    }

    func testInsertMatchingWordAfterSearchRefusesReplaceInsteadOfModifyingNewMatch() async throws {
        let fileURL = tempDir.appendingPathComponent("diverge.txt")
        try Data("foo one\nbar two\n".utf8).write(to: fileURL)

        let batch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: WorkspaceSearchOptions(),
            files: [fileURL],
            rootPath: tempDir.standardized.path
        )
        XCTAssertEqual(batch.matches.count, 1)
        XCTAssertEqual(batch.matches[0].lineNumber, 1)
        XCTAssertEqual(batch.matches[0].matchCount, 1)

        // Insert a second matching word on the same line AFTER search completed
        try Data("foo one foo\nbar two\n".utf8).write(to: fileURL)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        ws.searchQuery = "foo"
        ws.globalReplaceQuery = "baz"
        ws.searchResults = batch.matches
        ws.searchState.isResultTruncated = false
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path,
            query: "foo",
            options: ws.currentSearchOptions,
            isTruncated: false,
            totalOccurrences: 1,
            matchingLineCount: 1,
            matchingFileCount: 1
        )

        let previewOpt = await ws.buildReplacePreviewPlan(
            from: batch.matches,
            query: "foo",
            replacement: "baz",
            preview: true
        )
        let preview = try XCTUnwrap(previewOpt)
        XCTAssertTrue(preview.files.isEmpty, "Diverged file must be refused rather than silently replacing new matches")
        XCTAssertEqual(preview.issues.count, 1)

        ws.startReplace(.file(fileURL))
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "foo one foo\nbar two\n")
        XCTAssertEqual(ws.searchState.lastReplaceReport?.filesModified, 0)
        XCTAssertEqual(ws.searchState.lastReplaceReport?.filesSkipped, 1)
        XCTAssertEqual(ws.searchState.lastReplaceReport?.outcomes.first?.kind, .skippedModifiedSinceSearch)
        XCTAssertEqual(ws.statusMessage, L10n("search.replace.reason.modifiedSinceSearch"))
    }

    func testDivergenceDetectedOnSameLineShiftUnlistedLineInsertionTruncatedEditAndDirtyBuffer() async throws {
        // 1. Same line, same match count, but match shifted position (line number + count alone cannot detect this!)
        let shiftURL = tempDir.appendingPathComponent("shift.txt")
        try Data("foo bar\n".utf8).write(to: shiftURL)
        let shiftBatch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: WorkspaceSearchOptions(),
            files: [shiftURL],
            rootPath: tempDir.standardized.path
        )
        try Data("bar foo\n".utf8).write(to: shiftURL)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        let shiftPlanOpt = await ws.buildReplacePreviewPlan(from: shiftBatch.matches, query: "foo", replacement: "baz", preview: true, requireExactSearchQueryMatch: true)
        let shiftPlan = try XCTUnwrap(shiftPlanOpt)
        XCTAssertTrue(shiftPlan.files.isEmpty)
        XCTAssertEqual(shiftPlan.issues.first?.kind, .skippedModifiedSinceSearch)

        // 2. Non-truncated search: inserting a new match on an unlisted line must refuse replace
        let extraLineURL = tempDir.appendingPathComponent("extra.txt")
        try Data("foo\nbar\n".utf8).write(to: extraLineURL)
        let extraBatch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: WorkspaceSearchOptions(),
            files: [extraLineURL],
            rootPath: tempDir.standardized.path
        )
        XCTAssertEqual(extraBatch.matches.count, 1)
        try Data("foo\nfoo\n".utf8).write(to: extraLineURL)

        ws.searchQuery = "foo"
        ws.globalReplaceQuery = "baz"
        ws.searchResults = extraBatch.matches
        ws.searchState.isResultTruncated = false
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path,
            query: "foo",
            options: ws.currentSearchOptions,
            isTruncated: false,
            totalOccurrences: 1,
            matchingLineCount: 1,
            matchingFileCount: 1
        )
        // startReplace(.all) must refuse before confirmation when all files diverged
        ws.startReplace(.all)
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(try String(contentsOf: extraLineURL, encoding: .utf8), "foo\nfoo\n")
        XCTAssertEqual(ws.searchState.lastReplaceReport?.outcomes.first?.kind, .skippedModifiedSinceSearch)
        XCTAssertEqual(ws.statusMessage, L10n("search.replace.reason.modifiedSinceSearch"))

        // 3. Truncated search: inserting a new match on a listed line must refuse (not silently cap count)
        let truncURL = tempDir.appendingPathComponent("trunc.txt")
        try Data("foo\nfoo\nfoo\n".utf8).write(to: truncURL)
        let truncBatch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: WorkspaceSearchOptions(),
            files: [truncURL],
            rootPath: tempDir.standardized.path,
            maxMatches: 1
        )
        XCTAssertTrue(truncBatch.isTruncated)
        XCTAssertEqual(truncBatch.matches.map(\.lineNumber), [1])
        try Data("foo foo\nfoo\nfoo\n".utf8).write(to: truncURL)
        ws.searchState.isResultTruncated = true
        let truncPlanOpt = await ws.buildReplacePreviewPlan(from: truncBatch.matches, query: "foo", replacement: "baz", preview: true, requireExactSearchQueryMatch: true)
        let truncPlan = try XCTUnwrap(truncPlanOpt)
        XCTAssertTrue(truncPlan.files.isEmpty)
        XCTAssertEqual(truncPlan.issues.first?.kind, .skippedModifiedSinceSearch)
        ws.searchState.isResultTruncated = false

        // 4. Dirty open buffer edited after search must also refuse
        let dirtyURL = tempDir.appendingPathComponent("dirty.txt")
        try Data("hello\n".utf8).write(to: dirtyURL)
        ws.openFile(url: dirtyURL)
        ws.updateActiveTabContent("alpha beta\n")
        let dirtyBatch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "alpha",
            options: WorkspaceSearchOptions(),
            files: [dirtyURL],
            rootPath: tempDir.standardized.path,
            openBuffers: [dirtyURL.standardized.path: "alpha beta\n"]
        )
        ws.updateActiveTabContent("alpha beta alpha\n")
        let dirtyPlanOpt = await ws.buildReplacePreviewPlan(from: dirtyBatch.matches, query: "alpha", replacement: "omega", preview: true, requireExactSearchQueryMatch: true)
        let dirtyPlan = try XCTUnwrap(dirtyPlanOpt)
        XCTAssertTrue(dirtyPlan.files.isEmpty)
        XCTAssertEqual(dirtyPlan.issues.first?.kind, .skippedModifiedSinceSearch)
    }

    func testCRLFMultipleMatchesPerLineCaptureGroupsWholeWordBOMAndPreviewDiskConsistency() async throws {
        // 1. CRLF + UTF-8 BOM + permissions + regex capture groups + cross-line non-match
        let crlfBOMURL = tempDir.appendingPathComponent("crlf_bom.txt")
        let bom = SafeTextFileIO.utf8BOM
        let rawBody = "alpha\r\nbeta\r\nalpha beta  alpha   beta\r\nalpha\r\n"
        try (bom + Data(rawBody.utf8)).write(to: crlfBOMURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o740)], ofItemAtPath: crlfBOMURL.path)

        let regexOpts = WorkspaceSearchOptions(useRegex: true)
        let batch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: #"(\w+)\s+(beta)"#,
            options: regexOpts,
            files: [crlfBOMURL],
            rootPath: tempDir.standardized.path
        )
        XCTAssertEqual(batch.matches.count, 1)
        XCTAssertEqual(batch.matches[0].lineNumber, 3)
        XCTAssertEqual(batch.matches[0].matchCount, 2)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        ws.searchUseRegex = true
        ws.searchQuery = #"(\w+)\s+(beta)"#
        ws.globalReplaceQuery = "$2-$1"
        ws.searchResults = batch.matches
        ws.searchState.isResultTruncated = false
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path,
            query: ws.searchQuery,
            options: ws.currentSearchOptions,
            isTruncated: false,
            totalOccurrences: 2,
            matchingLineCount: 1,
            matchingFileCount: 1
        )

        // Start preview and check preview vs disk consistency
        ws.startReplace(.preview)
        await ws.searchState.replaceTask?.value
        XCTAssertTrue(ws.searchState.isReplacePreviewVisible)
        let activePlan = try XCTUnwrap(ws.searchState.activeReplacePlan)
        XCTAssertEqual(activePlan.totalMatchCount, 2)
        XCTAssertEqual(activePlan.files[0].matches.map(\.lineNumber), [3, 3])
        XCTAssertEqual(activePlan.files[0].matches.map(\.replacementText), ["beta-alpha", "beta-alpha"])
        let previewText = await activePlan.files[0].buildUpdatedText().text
        let expectedText = "alpha\r\nbeta\r\nbeta-alpha  beta-alpha\r\nalpha\r\n"
        XCTAssertEqual(previewText, expectedText)

        // Execute plan and verify disk bytes match preview + BOM + permissions
        let report = await ws.executeReplacePlan(activePlan)
        XCTAssertEqual(report.filesModified, 1)
        XCTAssertEqual(report.replacementsApplied, 2)
        let diskBytes = try Data(contentsOf: crlfBOMURL)
        XCTAssertEqual(diskBytes, bom + Data(expectedText.utf8))
        XCTAssertEqual(SafeTextFileIO.readPOSIXPermissions(at: crlfBOMURL), 0o740)

        // 2. Whole-word matching + selective single-line checkbox deselection + multi-file replace-all with one diverged file
        let wwURL = tempDir.appendingPathComponent("wholeword.txt")
        let untouchedURL = tempDir.appendingPathComponent("diverged.txt")
        try Data("foo foobar foo _foo foo\n".utf8).write(to: wwURL)
        try Data("foo bar\n".utf8).write(to: untouchedURL)

        let wwOpts = WorkspaceSearchOptions(wholeWord: true)
        let wwBatch = try WorkspaceSearchEngine.searchFallbackBatch(
            query: "foo",
            options: wwOpts,
            files: [wwURL, untouchedURL],
            rootPath: tempDir.standardized.path
        )
        XCTAssertEqual(wwBatch.matches.count, 2)
        XCTAssertEqual(wwBatch.matches.first(where: { $0.url.standardized == wwURL.standardized })?.matchCount, 3)

        // Diverge the second file after search
        try Data("foo bar foo\n".utf8).write(to: untouchedURL)

        ws.searchUseRegex = false
        ws.searchWholeWord = true
        ws.searchQuery = "foo"
        ws.globalReplaceQuery = "BAR"
        ws.searchState.isReplacePreviewVisible = false
        ws.searchState.activeReplacePlan = nil

        let wwPlanOpt = await ws.buildReplacePreviewPlan(
            from: wwBatch.matches,
            query: "foo",
            replacement: "BAR",
            preview: true,
            requireExactSearchQueryMatch: true
        )
        var wwPlan = try XCTUnwrap(wwPlanOpt)
        XCTAssertEqual(wwPlan.files.count, 1)
        XCTAssertEqual(wwPlan.files[0].url.standardized, wwURL.standardized)
        XCTAssertEqual(wwPlan.files[0].matches.count, 3)
        XCTAssertEqual(wwPlan.issues.count, 1)
        XCTAssertEqual(wwPlan.issues[0].kind, .skippedModifiedSinceSearch)

        // Deselect middle whole-word match on the same line
        wwPlan.setMatchSelected(fileID: wwPlan.files[0].id, matchID: wwPlan.files[0].matches[1].id, selected: false)
        let wwReport = await ws.executeReplacePlan(wwPlan)
        XCTAssertEqual(wwReport.filesModified, 1)
        XCTAssertEqual(wwReport.filesSkipped, 1)
        XCTAssertEqual(wwReport.replacementsApplied, 2)
        XCTAssertEqual(try String(contentsOf: wwURL, encoding: .utf8), "BAR foobar foo _foo BAR\n")
        XCTAssertEqual(try String(contentsOf: untouchedURL, encoding: .utf8), "foo bar foo\n")
    }

    func testRipgrepPathUnifiedLineSemanticsVerificationBOMAndDivergence() async throws {
        // Test ripgrep JSON parsing + process pipeline deterministically with a local stub `rg`,
        // AND also run real `rg` if installed on the host.
        let fileURL = tempDir.appendingPathComponent("rg_crossline.txt")
        let bom = SafeTextFileIO.utf8BOM
        let initial = "alpha\r\nbeta\r\né alpha beta 👋 alpha  beta\r\n"
        try (bom + Data(initial.utf8)).write(to: fileURL)

        let stubRG = tempDir.appendingPathComponent("stub-rg")
        let line3 = "é alpha beta 👋 alpha  beta\r\n"
        // UTF-8 byte offsets in line3:
        // "é " = 3 bytes -> "alpha beta" is [3, 13)
        // " 👋 " = 6 bytes (1 + 4 + 1) -> "alpha  beta" is [19, 30)
        let jsonMatchObj: [String: Any] = [
            "type": "match",
            "data": [
                "path": ["text": "./rg_crossline.txt"],
                "lines": ["text": line3],
                "line_number": 3,
                "submatches": [
                    ["match": ["text": "alpha beta"], "start": 3, "end": 13],
                    ["match": ["text": "alpha  beta"], "start": 19, "end": 30]
                ]
            ]
        ]
        let jsonLine = String(data: try JSONSerialization.data(withJSONObject: jsonMatchObj), encoding: .utf8)!
        let script = """
        #!/bin/sh
        for arg in "$@"; do
            if [ "$arg" = "--crlf" ]; then has_crlf=1; fi
        done
        if [ "$has_crlf" != "1" ]; then exit 2; fi
        cat <<'EOF'
        \(jsonLine)
        EOF
        exit 0
        """
        try Data(script.utf8).write(to: stubRG)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: stubRG.path)

        let options = WorkspaceSearchOptions(useRegex: true)
        let rgBatch = try XCTUnwrap(WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
            query: #"alpha\s+beta"#,
            options: options,
            rootURL: tempDir,
            ripgrepExecutablePath: stubRG.path
        ))
        XCTAssertFalse(rgBatch.isTruncated)
        XCTAssertEqual(rgBatch.matches.count, 1)
        XCTAssertEqual(rgBatch.matches[0].lineNumber, 3)
        XCTAssertEqual(rgBatch.matches[0].matchCount, 2)
        XCTAssertEqual(
            rgBatch.matches[0].verification?.lineMatchRanges,
            [NSRange(location: 2, length: 10), NSRange(location: 16, length: 11)]
        )

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        ws.searchUseRegex = true
        ws.searchQuery = #"alpha\s+beta"#
        ws.globalReplaceQuery = "OK"
        ws.searchResults = rgBatch.matches
        ws.searchState.isResultTruncated = false
        ws.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: ws.rootURL.standardized.path,
            query: ws.searchQuery,
            options: ws.currentSearchOptions,
            isTruncated: false,
            totalOccurrences: 2,
            matchingLineCount: 1,
            matchingFileCount: 1
        )

        // Preview + per-file replace via ripgrep matches: must NOT touch lines 1-2, must preserve BOM & CRLF
        let previewOpt = await ws.buildReplacePreviewPlan(
            from: rgBatch.matches,
            query: ws.searchQuery,
            replacement: ws.globalReplaceQuery,
            preview: true,
            requireExactSearchQueryMatch: true
        )
        let preview = try XCTUnwrap(previewOpt)
        XCTAssertEqual(preview.totalMatchCount, 2)
        XCTAssertEqual(preview.files[0].matches.map(\.lineNumber), [3, 3])
        let expectedAfter = "alpha\r\nbeta\r\né OK 👋 OK\r\n"
        let previewOutput = await preview.files[0].buildUpdatedText().text
        XCTAssertEqual(previewOutput, expectedAfter)

        // Divergence test with ripgrep results: insert a new match on line 3 before executing -> refused!
        try (bom + Data("alpha\r\nbeta\r\né alpha beta 👋 alpha  beta alpha beta\r\n".utf8)).write(to: fileURL)
        ws.startReplace(.file(fileURL))
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(ws.searchState.lastReplaceReport?.filesModified, 0)
        XCTAssertEqual(ws.searchState.lastReplaceReport?.outcomes.first?.kind, .skippedModifiedSinceSearch)

        // Restore original content and verify per-file replace succeeds cleanly
        try (bom + Data(initial.utf8)).write(to: fileURL)
        ws.startReplace(.file(fileURL))
        await ws.searchState.replaceTask?.value
        XCTAssertEqual(ws.searchState.lastReplaceReport?.filesModified, 1)
        XCTAssertEqual(ws.searchState.lastReplaceReport?.replacementsApplied, 2)
        XCTAssertEqual(try Data(contentsOf: fileURL), bom + Data(expectedAfter.utf8))

        // Verify BOM prefix stripping on line 1 when ripgrep JSON emits U+FEFF
        let bomLineJSON: [String: Any] = [
            "type": "match",
            "data": [
                "path": ["text": "./bom.txt"],
                "lines": ["text": "\u{FEFF}echo hello\r\n"],
                "line_number": 1,
                "submatches": [
                    ["match": ["text": "hello"], "start": 8, "end": 13]
                ]
            ]
        ]
        let bomJSONStr = String(data: try JSONSerialization.data(withJSONObject: bomLineJSON), encoding: .utf8)!
        let parsedBOM = try XCTUnwrap(WorkspaceSearchEngine.parseRipgrepJSONLine(
            bomJSONStr,
            searchBaseURL: tempDir.standardized,
            rootPrefix: tempDir.standardized.path + "/",
            query: "hello",
            options: WorkspaceSearchOptions()
        ))
        XCTAssertEqual(parsedBOM.verification?.rawLineText, "echo hello")
        XCTAssertEqual(parsedBOM.verification?.lineMatchRanges, [NSRange(location: 5, length: 5)])
        XCTAssertEqual(parsedBOM.column, 6)

        // If real `rg` is available on the machine, also run end-to-end against real `rg`
        if let realRG = LSPManager.findExecutableInCommonPaths("rg") {
            let realFile = tempDir.appendingPathComponent("real_rg.txt")
            try Data("alpha\nbeta\nalpha beta\n".utf8).write(to: realFile)
            let realBatch = try XCTUnwrap(WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
                query: #"alpha\s+beta"#,
                options: WorkspaceSearchOptions(useRegex: true, includeGlob: "real_rg.txt"),
                rootURL: tempDir,
                ripgrepExecutablePath: realRG
            ))
            XCTAssertEqual(realBatch.matches.count, 1)
            XCTAssertEqual(realBatch.matches[0].lineNumber, 3)
            let realPlanOpt = await ws.buildReplacePreviewPlan(
                from: realBatch.matches,
                query: #"alpha\s+beta"#,
                replacement: "REPLACED",
                preview: true,
                requireExactSearchQueryMatch: true
            )
            let realPlan = try XCTUnwrap(realPlanOpt)
            XCTAssertEqual(realPlan.totalMatchCount, 1)
            let realReport = await ws.executeReplacePlan(realPlan)
            XCTAssertEqual(realReport.replacementsApplied, 1)
            XCTAssertEqual(try String(contentsOf: realFile, encoding: .utf8), "alpha\nbeta\nREPLACED\n")
        }
    }

    // MARK: - Batch 4 Item 12: Search Scope, Dirty Buffer Filtering & Result Limit

    func testWorkspaceAndFolderSearchExcludeOutOfProjectDirtyFileWhileOpenFilesIncludesIt() async throws {
        let projectDir = tempDir.appendingPathComponent("Project", isDirectory: true)
        let subDir = projectDir.appendingPathComponent("Sub", isDirectory: true)
        let outsideDir = tempDir.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let rootFile = projectDir.appendingPathComponent("Root.swift")
        let subFile = subDir.appendingPathComponent("Inside.swift")
        let outsideFile = outsideDir.appendingPathComponent("External.swift")
        try Data("let a = \"SCOPE_TOKEN\"\n".utf8).write(to: rootFile)
        try Data("let b = \"SCOPE_TOKEN\"\n".utf8).write(to: subFile)
        try Data("let c = \"placeholder\"\n".utf8).write(to: outsideFile)

        let ws = WorkspaceState(initialURL: projectDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        // Open and dirty the external file so it exists in openTabs + dirtyBuffers
        ws.openFile(url: outsideFile)
        ws.updateActiveTabContent("let c = \"SCOPE_TOKEN\"\n")

        // 1. Workspace scope: must NEVER leak out-of-project dirty file
        ws.searchState.searchScope = .workspace
        ws.searchQuery = "SCOPE_TOKEN"
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value

        let workspacePaths = Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path })
        XCTAssertFalse(
            workspacePaths.contains(outsideFile.resolvingSymlinksInPath().standardized.path),
            "Out-of-project dirty file must not leak into .workspace search"
        )
        XCTAssertEqual(
            workspacePaths,
            Set([rootFile, subFile].map { $0.resolvingSymlinksInPath().standardized.path })
        )
        XCTAssertEqual(ws.searchResults.count, 2)
        XCTAssertFalse(ws.searchState.isResultTruncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 2)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 2)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.totalOccurrences, 2)

        // 2. Folder scope: must include only files inside Sub (neither rootFile nor outsideFile)
        ws.searchState.searchScope = .folder(subDir)
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value

        let folderPaths = Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path })
        XCTAssertEqual(folderPaths, Set([subFile.resolvingSymlinksInPath().standardized.path]))
        XCTAssertEqual(ws.searchResults.count, 1)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 1)

        // 3. Open files scope: explicitly searches open tabs (including external open file)
        ws.openFile(url: subFile)
        ws.searchState.searchScope = .openFiles
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value

        let openPaths = Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path })
        XCTAssertEqual(
            openPaths,
            Set([subFile, outsideFile].map { $0.resolvingSymlinksInPath().standardized.path })
        )
        XCTAssertEqual(ws.searchResults.count, 2)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 2)
    }

    func testDirtyBufferRespectsHiddenExcludedDirsAndIncludeExcludeGlobsAcrossScopes() async throws {
        let projectDir = tempDir.appendingPathComponent("FilterProj", isDirectory: true)
        let subDir = projectDir.appendingPathComponent("Sub", isDirectory: true)
        let hiddenDir = subDir.appendingPathComponent(".hiddenDir", isDirectory: true)
        let nodeModulesDir = subDir.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let gitDir = subDir.appendingPathComponent(".git/hooks", isDirectory: true)
        let generatedDir = subDir.appendingPathComponent("Generated", isDirectory: true)
        for dir in [subDir, hiddenDir, nodeModulesDir, gitDir, generatedDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let keepSwift = subDir.appendingPathComponent("Keep.swift")
        let noteMD = subDir.appendingPathComponent("Note.md")
        let hiddenSwift = subDir.appendingPathComponent(".hidden.swift")
        let hiddenDirSwift = hiddenDir.appendingPathComponent("Secret.swift")
        let nodeModulesSwift = nodeModulesDir.appendingPathComponent("Dep.swift")
        let gitSwift = gitDir.appendingPathComponent("Hook.swift")
        let generatedSwift = generatedDir.appendingPathComponent("Gen.swift")
        let allFiles = [keepSwift, noteMD, hiddenSwift, hiddenDirSwift, nodeModulesSwift, gitSwift, generatedSwift]
        for file in allFiles {
            try Data("// initial\n".utf8).write(to: file)
        }

        let ws = WorkspaceState(initialURL: projectDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        // Open and dirty every file with the same search token
        for file in allFiles {
            ws.openFile(url: file)
            ws.updateActiveTabContent("let token = \"FILTER_DIRTY_TOKEN\"\n")
        }

        ws.searchQuery = "FILTER_DIRTY_TOKEN"
        ws.searchIncludeGlob = "*.swift"
        ws.searchExcludeGlob = "Generated"
        ws.searchState.includeHidden = false
        ws.searchState.includeExcluded = false

        let keepResolved = keepSwift.resolvingSymlinksInPath().standardized.path

        // 1. .workspace scope with *.swift + exclude Generated + hidden/excluded disabled
        ws.searchState.searchScope = .workspace
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(
            Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path }),
            Set([keepResolved]),
            "Workspace dirty merge must filter out non-swift, hidden, node_modules, .git, and custom excluded dirs"
        )

        // 2. .folder(subDir) scope with the same filters
        ws.searchState.searchScope = .folder(subDir)
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(
            Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path }),
            Set([keepResolved]),
            "Folder dirty merge must reuse include/exclude/hidden/excluded filters"
        )

        // 3. .openFiles scope with the same filters
        ws.searchState.searchScope = .openFiles
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(
            Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path }),
            Set([keepResolved]),
            "Open files scope must apply include/exclude/hidden/excluded filters consistently"
        )

        // 4. Enabling includeHidden reveals .hidden.swift and .hiddenDir/Secret.swift, still excluding node_modules/.git/Generated
        ws.searchState.includeHidden = true
        ws.searchState.searchScope = .workspace
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(
            Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path }),
            Set([keepSwift, hiddenSwift, hiddenDirSwift].map { $0.resolvingSymlinksInPath().standardized.path })
        )

        // 5. Enabling includeExcluded + clearing custom exclude reveals node_modules & Generated, but .git stays excluded
        ws.searchState.includeExcluded = true
        ws.searchExcludeGlob = ""
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(
            Set(ws.searchResults.map { $0.url.resolvingSymlinksInPath().standardized.path }),
            Set([keepSwift, hiddenSwift, hiddenDirSwift, nodeModulesSwift, generatedSwift].map {
                $0.resolvingSymlinksInPath().standardized.path
            })
        )
    }

    func testDirtyBufferOverridesStaleDiskContentAndPreservesVerification() async throws {
        let fileURL = tempDir.appendingPathComponent("Override.swift")
        try Data("let stale = \"OLD_DISK_TOKEN\"\n".utf8).write(to: fileURL)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }
        ws.openFile(url: fileURL)
        ws.updateActiveTabContent("let live = \"NEW_MEMORY_TOKEN\"\n")

        // Stale disk content must NOT appear
        ws.searchState.searchScope = .workspace
        ws.searchQuery = "OLD_DISK_TOKEN"
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertTrue(ws.searchResults.isEmpty)
        XCTAssertEqual(ws.searchState.status, .noResults)

        // Live dirty content MUST appear once with isMemoryContent == true and valid SearchLineVerification
        ws.searchQuery = "NEW_MEMORY_TOKEN"
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1)
        let match = try XCTUnwrap(ws.searchResults.first)
        XCTAssertTrue(match.isMemoryContent)
        XCTAssertEqual(match.lineNumber, 1)
        XCTAssertEqual(match.verification?.rawLineText, "let live = \"NEW_MEMORY_TOKEN\"")
        XCTAssertEqual(match.verification?.lineMatchRanges, [NSRange(location: 12, length: 16)])

        // Batch 1 verified replace must succeed on this dirty buffer result
        let planOpt = await ws.buildReplacePreviewPlan(
            from: ws.searchResults,
            query: "NEW_MEMORY_TOKEN",
            replacement: "REPLACED_TOKEN",
            preview: true,
            requireExactSearchQueryMatch: true
        )
        let plan = try XCTUnwrap(planOpt)
        XCTAssertEqual(plan.totalMatchCount, 1)
        let report = await ws.executeReplacePlan(plan)
        XCTAssertEqual(report.filesModified, 1)
        XCTAssertEqual(ws.activeTab?.content, "let live = \"REPLACED_TOKEN\"\n")
    }

    func testSearchResultLimit1500ExactVs1501TruncationWithDirtyMergeAndCounts() async throws {
        let projectDir = tempDir.appendingPathComponent("CapProj", isDirectory: true)
        let subDir = projectDir.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let cleanFile = subDir.appendingPathComponent("Clean.swift")
        let dirtyFile = subDir.appendingPathComponent("Dirty.swift")

        let lines1500 = (1...1500).map { "let item\($0) = \"CAP_TOKEN\"" }.joined(separator: "\n") + "\n"
        try Data(lines1500.utf8).write(to: cleanFile)
        try Data("// no match\n".utf8).write(to: dirtyFile)

        let ws = WorkspaceState(initialURL: projectDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        defer { ws.teardownResources() }

        ws.openFile(url: dirtyFile)
        ws.searchQuery = "CAP_TOKEN"

        // Case 1: Exactly 1,500 matches (1,500 clean + 0 dirty) -> NOT truncated!
        ws.updateActiveTabContent("// still no match\n")
        ws.searchState.searchScope = .workspace
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500)
        XCTAssertFalse(ws.searchState.isResultTruncated, "Exactly 1,500 matches must NOT be marked truncated")
        XCTAssertEqual(ws.searchState.status, .results)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.isTruncated, false)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.totalOccurrences, 1500)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 1)

        // Case 2: 1,500 clean + 5 dirty in .workspace -> capped at 1,500 and truncated == true!
        let dirtyLines5 = (1...5).map { "let dirty\($0) = \"CAP_TOKEN\"" }.joined(separator: "\n") + "\n"
        ws.updateActiveTabContent(dirtyLines5)
        ws.searchState.searchScope = .workspace
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500, "Dirty merge must never push results above 1,500")
        XCTAssertTrue(ws.searchState.isResultTruncated)
        XCTAssertEqual(ws.searchState.status, .truncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.isTruncated, true)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.totalOccurrences, 1500)

        // Case 3: 1,500 clean + 5 dirty in .folder(subDir) -> capped at 1,500 and truncated == true!
        ws.searchState.searchScope = .folder(subDir)
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500, "Folder dirty merge must never push results above 1,500")
        XCTAssertTrue(ws.searchState.isResultTruncated)
        XCTAssertEqual(ws.searchState.status, .truncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.isTruncated, true)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)

        // Case 4: 1,499 clean + 1 dirty -> exactly 1,500 across 2 files, NOT truncated!
        let lines1499 = (1...1499).map { "let item\($0) = \"CAP_TOKEN\"" }.joined(separator: "\n") + "\n"
        try Data(lines1499.utf8).write(to: cleanFile)
        ws.updateActiveTabContent("let singleDirty = \"CAP_TOKEN\"\n")
        ws.searchState.searchScope = .workspace
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500)
        XCTAssertFalse(ws.searchState.isResultTruncated, "1,499 clean + 1 dirty == 1,500 must NOT be truncated")
        XCTAssertEqual(ws.searchState.status, .results)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.isTruncated, false)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 2)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.totalOccurrences, 1500)

        // Case 5: 1,499 clean + 2 dirty -> 1,501st match triggers truncation, count stays 1,500!
        ws.updateActiveTabContent("let d1 = \"CAP_TOKEN\"\nlet d2 = \"CAP_TOKEN\"\n")
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500)
        XCTAssertTrue(ws.searchState.isResultTruncated, "1,499 clean + 2 dirty == 1,501 must mark truncated")
        XCTAssertEqual(ws.searchState.status, .truncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.isTruncated, true)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)

        // Case 6: .openFiles scope at exact 1,500 vs 1,501 boundary
        ws.openFile(url: cleanFile)
        ws.openFile(url: dirtyFile)
        ws.updateActiveTabContent("let singleDirty = \"CAP_TOKEN\"\n")
        ws.searchState.searchScope = .openFiles
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500)
        XCTAssertFalse(ws.searchState.isResultTruncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingFileCount, 2)

        ws.updateActiveTabContent("let d1 = \"CAP_TOKEN\"\nlet d2 = \"CAP_TOKEN\"\n")
        ws.performGlobalSearch(debounceMs: 0)
        await ws.searchTask?.value
        XCTAssertEqual(ws.searchResults.count, 1500)
        XCTAssertTrue(ws.searchState.isResultTruncated)
        XCTAssertEqual(ws.searchState.lastCompletedSearch?.matchingLineCount, 1500)
    }

    func testRipgrepDirtyMergeExcludedPathsSymlinkEscapeAndCap() async throws {
        let projectDir = tempDir.appendingPathComponent("RGMergeProj", isDirectory: true)
        let subDir = projectDir.appendingPathComponent("Sub", isDirectory: true)
        let outsideDir = tempDir.appendingPathComponent("RGOutside", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let cleanFile = subDir.appendingPathComponent("Clean.swift")
        let dirtyFile = subDir.appendingPathComponent("Dirty.swift")
        let outsideFile = outsideDir.appendingPathComponent("Escape.swift")
        let escapeSymlink = subDir.appendingPathComponent("LinkEscape.swift")
        try Data("let clean = \"RG_TOKEN\"\n".utf8).write(to: cleanFile)
        try Data("let stale = \"RG_TOKEN\"\n".utf8).write(to: dirtyFile)
        try Data("let ext = \"RG_TOKEN\"\n".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideFile)

        // 1. Stub ripgrep emits stale matches for Dirty.swift first, then Clean.swift.
        // Passing Dirty.swift in excludedPaths must skip stale matches without consuming maxMatches.
        let stubRG = tempDir.appendingPathComponent("stub-rg-merge")
        let dirtyJSON1: [String: Any] = [
            "type": "match",
            "data": [
                "path": ["text": "./Sub/Dirty.swift"],
                "lines": ["text": "let stale1 = \"RG_TOKEN\"\n"],
                "line_number": 1,
                "submatches": [["match": ["text": "RG_TOKEN"], "start": 14, "end": 22]]
            ]
        ]
        let dirtyJSON2: [String: Any] = [
            "type": "match",
            "data": [
                "path": ["text": "./Sub/Dirty.swift"],
                "lines": ["text": "let stale2 = \"RG_TOKEN\"\n"],
                "line_number": 2,
                "submatches": [["match": ["text": "RG_TOKEN"], "start": 14, "end": 22]]
            ]
        ]
        let cleanJSON: [String: Any] = [
            "type": "match",
            "data": [
                "path": ["text": "./Sub/Clean.swift"],
                "lines": ["text": "let clean = \"RG_TOKEN\"\n"],
                "line_number": 1,
                "submatches": [["match": ["text": "RG_TOKEN"], "start": 13, "end": 21]]
            ]
        ]
        let jsonLines = try [dirtyJSON1, dirtyJSON2, cleanJSON].map {
            String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)!
        }.joined(separator: "\n")
        let script = """
        #!/bin/sh
        cat <<'EOF'
        \(jsonLines)
        EOF
        exit 0
        """
        try Data(script.utf8).write(to: stubRG)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: stubRG.path)

        let options = WorkspaceSearchOptions(includeGlob: "*.swift", scope: .workspace)
        let excluded = Set([dirtyFile.standardized.path, WorkspaceSearchEngine.canonicalPath(for: dirtyFile)])
        let rgBatch = try XCTUnwrap(WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
            query: "RG_TOKEN",
            options: options,
            rootURL: projectDir,
            maxMatches: 1,
            ripgrepExecutablePath: stubRG.path,
            excludedPaths: excluded
        ))
        XCTAssertEqual(rgBatch.matches.count, 1)
        XCTAssertFalse(rgBatch.isTruncated)
        XCTAssertEqual(
            rgBatch.matches[0].url.resolvingSymlinksInPath().standardized.path,
            cleanFile.resolvingSymlinksInPath().standardized.path
        )

        // 2. Direct mergeDirtyBufferMatches: rejects outside file & escaping symlink, enforces exact cap
        let regex = try WorkspaceSearchEngine.buildRegex(query: "RG_TOKEN", options: options)
        let syntheticDisk1500 = (1...1500).map { lineNum in
            SearchMatch(
                url: cleanFile,
                relativePath: "Sub/Clean.swift",
                lineNumber: lineNum,
                linePreview: "let clean = \"RG_TOKEN\""
            )
        }
        let diskBatch1500 = WorkspaceSearchResultBatch(matches: syntheticDisk1500, isTruncated: false)

        // External & symlink-escaping dirty buffers must NOT cause truncation or appear in results
        let mergedWithOnlyExternal = WorkspaceSearchEngine.mergeDirtyBufferMatches(
            into: diskBatch1500,
            dirtyBuffers: [
                outsideFile.standardized.path: "let ext = \"RG_TOKEN\"\n",
                escapeSymlink.standardized.path: "let link = \"RG_TOKEN\"\n"
            ],
            query: "RG_TOKEN",
            regex: regex,
            options: options,
            rootURL: projectDir,
            maxMatches: 1500
        )
        XCTAssertEqual(mergedWithOnlyExternal.matches.count, 1500)
        XCTAssertFalse(mergedWithOnlyExternal.isTruncated)

        // In-project dirty buffer with a match when disk already has 1,500 -> stays at 1,500 & marks truncated
        let mergedOverCap = WorkspaceSearchEngine.mergeDirtyBufferMatches(
            into: diskBatch1500,
            dirtyBuffers: [
                dirtyFile.standardized.path: "let live = \"RG_TOKEN\"\n"
            ],
            query: "RG_TOKEN",
            regex: regex,
            options: options,
            rootURL: projectDir,
            maxMatches: 1500
        )
        XCTAssertEqual(mergedOverCap.matches.count, 1500)
        XCTAssertTrue(mergedOverCap.isTruncated)

        // Disk has 1,499 + 1 dirty match -> exactly 1,500 & NOT truncated
        let diskBatch1499 = WorkspaceSearchResultBatch(matches: Array(syntheticDisk1500.prefix(1499)), isTruncated: false)
        let mergedExact1500 = WorkspaceSearchEngine.mergeDirtyBufferMatches(
            into: diskBatch1499,
            dirtyBuffers: [dirtyFile.standardized.path: "let live = \"RG_TOKEN\"\n"],
            query: "RG_TOKEN",
            regex: regex,
            options: options,
            rootURL: projectDir,
            maxMatches: 1500
        )
        XCTAssertEqual(mergedExact1500.matches.count, 1500)
        XCTAssertFalse(mergedExact1500.isTruncated)

        // Disk has stale match for Dirty.swift using canonical path; dirty buffer removes it -> stale match disappears!
        let staleCanonicalBatch = WorkspaceSearchResultBatch(
            matches: [
                SearchMatch(
                    url: dirtyFile.resolvingSymlinksInPath().standardized,
                    relativePath: "Sub/Dirty.swift",
                    lineNumber: 1,
                    linePreview: "let stale = \"RG_TOKEN\""
                )
            ],
            isTruncated: false
        )
        let mergedRemoved = WorkspaceSearchEngine.mergeDirtyBufferMatches(
            into: staleCanonicalBatch,
            dirtyBuffers: [dirtyFile.standardized.path: "let clean = \"NO_MATCH\"\n"],
            query: "RG_TOKEN",
            regex: regex,
            options: options,
            rootURL: projectDir,
            maxMatches: 1500
        )
        XCTAssertTrue(mergedRemoved.matches.isEmpty)
        XCTAssertFalse(mergedRemoved.isTruncated)
    }
}
