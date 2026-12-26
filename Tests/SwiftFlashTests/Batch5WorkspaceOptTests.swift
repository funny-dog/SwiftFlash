import AppKit
import Combine
import Foundation
import XCTest
@testable import SwiftFlash

final class Batch5WorkspaceOptTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "swiftflash-b5") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @MainActor
    private func makeWorkspace(at dir: URL) -> (WorkspaceState, String, UserDefaults) {
        let suiteName = "swiftflash.test.b5.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false)
        return (ws, suiteName, defaults)
    }

    // MARK: - 1. WorkspaceState Disk Recheck Coalescing & Same-Size/Same-Mtime Safety

    @MainActor
    func testRecheckOpenTabsSkipsRedundantWritesAndCoalescesChanges() throws {
        let dir = try makeTempDir("recheck-coalesce")
        let (ws, suiteName, defaults) = makeWorkspace(at: dir)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var urls: [URL] = []
        for i in 0..<20 {
            let u = dir.appendingPathComponent("file_\(i).swift")
            try "let value\(i) = \(i)\n// line 2\n".write(to: u, atomically: true, encoding: .utf8)
            urls.append(u)
            ws.openFile(url: u, recordHistory: false)
        }
        XCTAssertEqual(ws.openTabs.count, 20)

        // Unchanged clean tabs: 0 openTabs / objectWillChange mutations (baseline was 40).
        var changes = 0
        let cancellable = ws.objectWillChange.sink { _ in changes += 1 }
        defer { cancellable.cancel() }

        ws.recheckOpenTabsDiskState(onlyPaths: nil)
        XCTAssertEqual(changes, 0, "Unchanged clean tabs must not trigger redundant openTabs mutations")

        // Unchanged-disk dirty tab: 0 mutations when disk still matches baseline.
        _ = ws.openTabs[0].updateBufferContent("let value0 = 999 // unsaved\n")
        changes = 0
        ws.recheckOpenTabsDiskState(onlyPaths: nil)
        XCTAssertEqual(changes, 0, "Dirty tab with unchanged disk baseline must not mutate openTabs")

        // Modify 5 clean tabs on disk -> coalesced into a single openTabs assignment (not 5 * 5 = 25).
        for i in 1...5 {
            try "let value\(i) = \(i + 100)\n// updated\n".write(to: urls[i], atomically: true, encoding: .utf8)
        }
        changes = 0
        ws.recheckOpenTabsDiskState(onlyPaths: nil)
        XCTAssertEqual(changes, 1, "Multiple reloaded clean tabs should coalesce into 1 openTabs mutation")
        for i in 1...5 {
            XCTAssertEqual(ws.openTabs[i].content, "let value\(i) = \(i + 100)\n// updated\n")
        }
    }

    @MainActor
    func testRecheckPreservesSameSizeSameMtimeExternalModificationDetection() throws {
        let dir = try makeTempDir("recheck-same-meta")
        let (ws, suiteName, defaults) = makeWorkspace(at: dir)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cleanURL = dir.appendingPathComponent("clean.txt")
        let dirtyURL = dir.appendingPathComponent("dirty.txt")
        try "aaaa\n".write(to: cleanURL, atomically: true, encoding: .utf8)
        try "1111\n".write(to: dirtyURL, atomically: true, encoding: .utf8)

        let cleanAttrs = try FileManager.default.attributesOfItem(atPath: cleanURL.path)
        let dirtyAttrs = try FileManager.default.attributesOfItem(atPath: dirtyURL.path)
        let cleanMtime = try XCTUnwrap(cleanAttrs[.modificationDate] as? Date)
        let dirtyMtime = try XCTUnwrap(dirtyAttrs[.modificationDate] as? Date)

        ws.openFile(url: cleanURL, recordHistory: false)
        ws.openFile(url: dirtyURL, recordHistory: false)
        let dirtyIdx = try XCTUnwrap(ws.openTabs.firstIndex(where: { $0.url?.standardized == dirtyURL.standardized }))
        _ = ws.openTabs[dirtyIdx].updateBufferContent("local edit\n")

        // Overwrite with identical byte length and restore exact modification date.
        try "bbbb\n".write(to: cleanURL, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: cleanMtime], ofItemAtPath: cleanURL.path)
        try "2222\n".write(to: dirtyURL, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: dirtyMtime], ofItemAtPath: dirtyURL.path)

        ws.recheckOpenTabsDiskState(onlyPaths: nil)

        let cleanTab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.standardized == cleanURL.standardized }))
        let dirtyTab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.standardized == dirtyURL.standardized }))
        XCTAssertEqual(cleanTab.content, "bbbb\n", "Same-size/same-mtime external edit must still reload clean tab")
        XCTAssertTrue(dirtyTab.hasExternalConflict, "Same-size/same-mtime external edit must still flag conflict on dirty tab")
    }

    // MARK: - 2. GlobalSearch Perf & Cached Grouping

    func testSearchInTextMatchesLineSemanticsUTF16ColumnsContextAndVerification() throws {
        let url = URL(fileURLWithPath: "/tmp/sample.swift")
        // Mix LF, CRLF, Unicode line separator, emoji/CJK UTF-16 columns, cross-line trap, anchors.
        let content = "alpha\nbeta\r\n  😀 alpha beta alpha beta\r\nlast line\u{2028}after sep\n"

        // Cross-line regex must NEVER match line 1 -> line 2, only line 3.
        let crossOptions = WorkspaceSearchOptions(useRegex: true)
        let crossRegex = try WorkspaceSearchEngine.buildRegex(query: #"alpha\s+beta"#, options: crossOptions)
        let crossRes = WorkspaceSearchEngine.searchInText(
            content: content,
            url: url,
            relativePath: "sample.swift",
            regex: crossRegex,
            query: #"alpha\s+beta"#,
            options: crossOptions,
            maxMatches: 100
        )
        XCTAssertFalse(crossRes.isTruncated)
        XCTAssertEqual(crossRes.matches.count, 1)
        let hit = try XCTUnwrap(crossRes.matches.first)
        XCTAssertEqual(hit.lineNumber, 3)
        XCTAssertEqual(hit.matchCount, 2)
        // "  " (2) + "😀" (2 UTF-16) + " " (1) = 5 -> 1-based column 6
        XCTAssertEqual(hit.column, 6)
        XCTAssertEqual(hit.contextBefore, ["beta"])
        XCTAssertEqual(hit.contextAfter, ["last line"])
        XCTAssertEqual(hit.verification?.rawLineText, "  😀 alpha beta alpha beta")
        XCTAssertEqual(hit.verification?.lineMatchRanges, [
            NSRange(location: 5, length: 10),
            NSRange(location: 16, length: 10)
        ])
        XCTAssertEqual(hit.verification?.documentLineStart, 12) // "alpha\n" (6) + "beta\r\n" (6)

        // Anchors + lookbehind fallback path (`(?<=...)` uses line-by-line enumerateLineRangesUTF16).
        let lbOptions = WorkspaceSearchOptions(useRegex: true)
        let lbRegex = try WorkspaceSearchEngine.buildRegex(query: #"(?<=after )sep$"#, options: lbOptions)
        let lbRes = WorkspaceSearchEngine.searchInText(
            content: content,
            url: url,
            relativePath: "sample.swift",
            regex: lbRegex,
            query: #"(?<=after )sep$"#,
            options: lbOptions,
            maxMatches: 100
        )
        XCTAssertEqual(lbRes.matches.count, 1)
        XCTAssertEqual(lbRes.matches[0].lineNumber, 5)
        XCTAssertEqual(lbRes.matches[0].column, 7)
        XCTAssertEqual(lbRes.matches[0].contextBefore, ["last line"])
        XCTAssertEqual(lbRes.matches[0].contextAfter, [])

        // Whole-word option wraps with `\b(?:...)\b` — must stay eligible for jump scan and match accurately.
        let wwOptions = WorkspaceSearchOptions(wholeWord: true)
        let wwRegex = try WorkspaceSearchEngine.buildRegex(query: "beta", options: wwOptions)
        let wwRes = WorkspaceSearchEngine.searchInText(
            content: content,
            url: url,
            relativePath: "sample.swift",
            regex: wwRegex,
            query: "beta",
            options: wwOptions,
            maxMatches: 100
        )
        XCTAssertEqual(wwRes.matches.map(\.lineNumber), [2, 3])
        XCTAssertEqual(wwRes.matches[1].matchCount, 2)
    }

    @MainActor
    func testGlobalSearchStateCachesGroupedResultsAcrossReadsAndAppends() {
        let state = GlobalSearchState()
        let urlA = URL(fileURLWithPath: "/tmp/proj/A.swift")
        let urlB = URL(fileURLWithPath: "/tmp/proj/B.swift")
        let batch: [SearchMatch] = [
            SearchMatch(url: urlA, relativePath: "A.swift", lineNumber: 1, linePreview: "foo 1", matchCount: 2),
            SearchMatch(url: urlB, relativePath: "B.swift", lineNumber: 4, linePreview: "foo 2", matchCount: 1),
            SearchMatch(url: urlA, relativePath: "A.swift", lineNumber: 9, linePreview: "foo 3", matchCount: 3)
        ]

        state.searchResults = batch
        let buildsAfterAssign = state.groupBuildCount
        XCTAssertEqual(buildsAfterAssign, 1)
        XCTAssertEqual(state.groupedResults.map(\.relativePath), ["A.swift", "B.swift"])
        XCTAssertEqual(state.groupedResults[0].matches.map(\.lineNumber), [1, 9])
        XCTAssertEqual(state.groupedResults[1].matches.map(\.lineNumber), [4])
        XCTAssertEqual(state.totalOccurrenceCount, 6)

        // Repeated SwiftUI body reads must never rebuild groups.
        for _ in 0..<100 {
            XCTAssertEqual(state.groupedResults.count, 2)
            XCTAssertEqual(state.totalOccurrenceCount, 6)
        }
        XCTAssertEqual(state.groupBuildCount, buildsAfterAssign)

        // Incremental streaming append updates existing and new groups without scanning old matches.
        let urlC = URL(fileURLWithPath: "/tmp/proj/C.swift")
        state.appendSearchResults([
            SearchMatch(url: urlB, relativePath: "B.swift", lineNumber: 12, linePreview: "foo 4", matchCount: 2),
            SearchMatch(url: urlC, relativePath: "C.swift", lineNumber: 2, linePreview: "foo 5", matchCount: 1)
        ])
        XCTAssertEqual(state.searchResults.count, 5)
        XCTAssertEqual(state.groupedResults.map(\.relativePath), ["A.swift", "B.swift", "C.swift"])
        XCTAssertEqual(state.groupedResults[1].matches.map(\.lineNumber), [4, 12])
        XCTAssertEqual(state.totalOccurrenceCount, 9)
    }

    // MARK: - 3. QuickOpen Precomputed Index & Exact Stable Top-40 Equivalence

    func testQuickOpenMatcherMatchesReferenceScoresTieBreakingAndRecentPriority() {
        let rootPath = "/tmp/quickopen-proj"
        var urls: [URL] = [
            URL(fileURLWithPath: "\(rootPath)/İstanbul/App.swift"),
            URL(fileURLWithPath: "\(rootPath)/İstanbul/Straße.swift"),
            URL(fileURLWithPath: "\(rootPath)/中文目录/编辑视图.swift"),
            URL(fileURLWithPath: "\(rootPath)/Sources/WorkspaceState.swift"),
            URL(fileURLWithPath: "\(rootPath)/Sources/WorkspaceSearchService.swift")
        ]
        // Add many identically-named files in numbered dirs to force dense score ties across > 40 matches.
        for i in 0..<120 {
            urls.append(URL(fileURLWithPath: "\(rootPath)/pkg\(String(format: "%03d", i))/Item.swift"))
        }

        let indexed = QuickOpenMatcher.buildIndex(urls: urls, rootPath: rootPath)

        // Reference implementation matching pre-Batch-5 algorithm verbatim.
        func referenceFilter(query: String) -> [QuickOpenMatchEntry] {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let mapped: [QuickOpenMatchEntry] = urls.compactMap { url in
                let rel = url.path.hasPrefix(rootPath + "/")
                    ? String(url.path.dropFirst(rootPath.count + 1))
                    : url.lastPathComponent
                guard let score = referenceFuzzyScore(query: trimmed, candidate: rel) else { return nil }
                return QuickOpenMatchEntry(url: url, relativePath: rel, score: score)
            }
            return Array(mapped.sorted { $0.score > $1.score }.prefix(40))
        }

        for query in ["item", "Item.swift", "ws", "wss", "app", "İst", "编辑", "pkg05", "zzz"] {
            let actual = QuickOpenMatcher.filter(
                indexedWorkspaceFiles: indexed,
                recentFiles: [],
                hasWorkspaceOpen: true,
                query: query,
                rootPath: rootPath,
                limit: 40
            )
            let expected = referenceFilter(query: query)
            XCTAssertEqual(actual, expected, "Mismatch for QuickOpen query '\(query)'")
        }

        // Empty query preserves recent-file priority and ignores recent files outside indexed workspace.
        let outside = URL(fileURLWithPath: "/tmp/other-proj/External.swift")
        let recent = [outside, urls[4], urls[1]]
        let emptyRes = QuickOpenMatcher.filter(
            indexedWorkspaceFiles: indexed,
            recentFiles: recent,
            hasWorkspaceOpen: true,
            query: "",
            rootPath: rootPath,
            limit: 40
        )
        XCTAssertEqual(emptyRes.count, 40)
        XCTAssertEqual(emptyRes[0].url, urls[4])
        XCTAssertEqual(emptyRes[1].url, urls[1])
        XCTAssertFalse(emptyRes.contains(where: { $0.url == outside }))
    }

    private func referenceFuzzyScore(query: String, candidate: String) -> Int? {
        let qLower = query.lowercased()
        let qChars = Array(qLower)
        guard !qChars.isEmpty else { return 1 }
        let origChars = Array(candidate)
        let fileName = (candidate as NSString).lastPathComponent.lowercased()
        var qi = 0
        var score = 0
        var consecutive = 0
        for ci in 0..<origChars.count {
            let origChar = origChars[ci]
            let loweredSegment = origChar.lowercased()
            var matched = false
            if qi < qChars.count {
                let segChars = Array(loweredSegment)
                if segChars.count == 1 {
                    if segChars[0] == qChars[qi] {
                        matched = true
                        qi += 1
                    }
                } else if qi + segChars.count <= qChars.count
                            && Array(qChars[qi..<(qi + segChars.count)]) == segChars {
                    matched = true
                    qi += segChars.count
                }
            }
            if matched {
                consecutive += 1
                score += 10 + consecutive * 6
                let isBoundary = ci == 0
                    || origChars[ci - 1] == "/"
                    || origChars[ci - 1] == "_"
                    || origChars[ci - 1] == "-"
                    || origChar.isUppercase
                if isBoundary { score += 15 }
            } else {
                consecutive = 0
            }
        }
        guard qi == qChars.count else { return nil }
        if fileName.contains(qLower) { score += 40 }
        score -= candidate.count / 6
        return score
    }

    // MARK: - 4. EditorFindModel Sequential O(n) Replace-All & Single Undo

    @MainActor
    func testEditorFindReplaceAllPreservesBoundariesScopeCaptureGroupsZeroLengthAndSingleUndo() throws {
        // Transparent boundary + scope: wholeWord "foo" in "afoo foo bar fooz" scoped to " foo bar "
        let text = "afoo foo bar fooz"
        let scope = NSRange(location: 4, length: 9) // " foo bar "
        let scopedRes = EditorFindEngine.replaceAll(
            in: text,
            query: "foo",
            replacement: "baz",
            isCaseSensitive: true,
            isRegex: false,
            wholeWord: true,
            scope: scope
        )
        XCTAssertEqual(scopedRes.count, 1)
        XCTAssertEqual(scopedRes.updatedText, "afoo baz bar fooz")

        // Transparent boundary must prevent matching "foo" inside "afoo" when scope starts at "foo"
        let midWordScope = NSRange(location: 1, length: 3) // "foo" inside "afoo"
        let boundaryRes = EditorFindEngine.replaceAll(
            in: text,
            query: "foo",
            replacement: "baz",
            isCaseSensitive: true,
            isRegex: false,
            wholeWord: true,
            scope: midWordScope
        )
        XCTAssertEqual(boundaryRes.count, 0)
        XCTAssertEqual(boundaryRes.updatedText, text)

        // Capture groups + zero-length match policy (`a*` only replaces non-empty runs of 'a').
        let captureRes = EditorFindEngine.replaceAll(
            in: "x=10, y=20, z=30",
            query: #"([a-z])=(\d+)"#,
            replacement: "$1:[$2]",
            isCaseSensitive: true,
            isRegex: true
        )
        XCTAssertEqual(captureRes.count, 3)
        XCTAssertEqual(captureRes.updatedText, "x:[10], y:[20], z:[30]")

        let zeroLenRes = EditorFindEngine.replaceAll(
            in: "baab",
            query: "a*",
            replacement: "X",
            isCaseSensitive: true,
            isRegex: true
        )
        XCTAssertEqual(zeroLenRes.count, 1)
        XCTAssertEqual(zeroLenRes.updatedText, "bXb")

        // Single-undo verification via FlashTextView + WorkspaceState.replaceAllInActiveFile.
        let dir = try makeTempDir("find-replace-undo")
        let file = dir.appendingPathComponent("notes.txt")
        let initial = "alpha 1\nalpha 2\nalpha 3\n"
        try initial.write(to: file, atomically: true, encoding: .utf8)
        let (ws, suiteName, defaults) = makeWorkspace(at: dir)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ws.openFile(url: file, recordHistory: false)

        let tv = FlashTextView(string: initial)
        tv.isEditable = true
        ws.registerEditorHandlers(
            EditorPaneHandlers(
                replaceAllText: { [weak tv, weak ws] updated in
                    guard let tv else { return }
                    tv.replaceCharacters(in: NSRange(location: 0, length: tv.textStorage.length), with: updated)
                    if let id = ws?.focusedTabID {
                        ws?.updateTabContent(tabID: id, newContent: tv.textStorage.string, sourcePane: .primary)
                    }
                }
            ),
            for: .primary
        )
        ws.findState.findQuery = "alpha"
        ws.findState.replaceQuery = "beta"
        ws.replaceAllInActiveFile()
        XCTAssertEqual(tv.textStorage.string, "beta 1\nbeta 2\nbeta 3\n")
        XCTAssertTrue(tv._undoManager?.canUndo == true)
        tv._undoManager?.undo()
        XCTAssertEqual(tv.textStorage.string, initial, "Replace-all must revert in a single undo step")
    }

    // MARK: - 5. Dedup: Unified Decode Modes & Foreground/Background Save

    @MainActor
    func testUnifiedDecodeModesAndForegroundBackgroundSaveDedup() throws {
        // Decode modes: UTF-8 BOM, UTF-16 LE/BE, binary rejection, and Latin-1 fallback vs strict mode.
        let bomUTF8 = SafeTextFileIO.utf8BOM + Data("hello 世界".utf8)
        let decBOMStrict = try XCTUnwrap(SafeTextFileIO.decode(bomUTF8, mode: .strict))
        XCTAssertEqual(decBOMStrict.text, "hello 世界")
        XCTAssertEqual(decBOMStrict.encoding, .utf8)
        XCTAssertTrue(decBOMStrict.hadUTF8BOM)

        let latin1Bytes = Data([0x63, 0x61, 0x66, 0xE9]) // "café" in ISO-8859-1 (invalid UTF-8)
        XCTAssertNil(SafeTextFileIO.decode(latin1Bytes, mode: .strict))
        XCTAssertNil(SafeTextFileIO.decodeStrictPreservingBOM(latin1Bytes))
        let decManual = try XCTUnwrap(SafeTextFileIO.decode(latin1Bytes, mode: .allowLatin1Fallback))
        XCTAssertEqual(decManual.text, "café")
        XCTAssertEqual(decManual.encoding, .isoLatin1)
        XCTAssertFalse(decManual.hadUTF8BOM)

        let binaryBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02])
        XCTAssertTrue(SafeTextFileIO.isLikelyBinaryData(binaryBytes))
        XCTAssertNil(SafeTextFileIO.decode(binaryBytes, mode: .allowLatin1Fallback))
        XCTAssertNil(SafeTextFileIO.decode(binaryBytes, mode: .strict))

        // Foreground + background session save share conflict checking, encoding, and disk write.
        let projA = try makeTempDir("save-projA")
        let projB = try makeTempDir("save-projB")
        let fileA1 = projA.appendingPathComponent("a1.txt")
        let fileA2 = projA.appendingPathComponent("a2.txt")
        let fileB1 = projB.appendingPathComponent("b1.txt")
        try "orig A1\n".write(to: fileA1, atomically: true, encoding: .utf8)
        try "orig A2\n".write(to: fileA2, atomically: true, encoding: .utf8)
        try "orig B1\n".write(to: fileB1, atomically: true, encoding: .utf8)

        let (ws, suiteName, defaults) = makeWorkspace(at: projA)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        ws.openFile(url: fileA1, recordHistory: false)
        ws.openFile(url: fileA2, recordHistory: false)
        _ = ws.openTabs[0].updateBufferContent("edited A1\n")
        _ = ws.openTabs[1].updateBufferContent("edited A2\n")

        // Switch to projB so projA becomes a cached background project session.
        ws.switchProject(to: projB)
        ws.openFile(url: fileB1, recordHistory: false)
        _ = ws.openTabs[0].updateBufferContent("edited B1\n")

        // Externally modify fileA2 in background session to trigger conflict prompt.
        try "external A2\n".write(to: fileA2, atomically: true, encoding: .utf8)

        var promptedConflicts: [(String, Bool)] = []
        ws.externalConflictPromptHandler = { title, _, isDeleted in
            promptedConflicts.append((title, isDeleted))
            return false // Refuse overwrite on fileA2
        }

        let allSavedFirstTry = ws.saveAllDirtyTabsAcrossSessions()
        XCTAssertFalse(allSavedFirstTry, "Declining conflict on background fileA2 must stop saveAll")
        XCTAssertEqual(promptedConflicts.count, 1)
        XCTAssertEqual(promptedConflicts[0].1, false)
        // Foreground fileB1 and earlier background fileA1 were committed; fileA2 remains untouched on disk.
        XCTAssertEqual(try String(contentsOf: fileB1, encoding: .utf8), "edited B1\n")
        XCTAssertEqual(try String(contentsOf: fileA1, encoding: .utf8), "edited A1\n")
        XCTAssertEqual(try String(contentsOf: fileA2, encoding: .utf8), "external A2\n")
        let bgSession = try XCTUnwrap(ws.projectSessions[projA.standardized.path])
        XCTAssertFalse(bgSession.openTabs[0].isDirty, "Per-item background commit must persist saved A1 state")
        XCTAssertTrue(bgSession.openTabs[1].hasExternalConflict)

        // Now allow overwrite and verify background fileA2 saves cleanly.
        ws.externalConflictPromptHandler = { _, _, _ in true }
        XCTAssertTrue(ws.saveAllDirtyTabsAcrossSessions())
        XCTAssertEqual(try String(contentsOf: fileA2, encoding: .utf8), "edited A2\n")
        XCTAssertEqual(ws.dirtyTabCountAcrossAllSessions(), 0)
    }

    // MARK: - 6. Dedup: Single & Multi-Selection Indent Transform

    @MainActor
    func testFlashTextViewSharedIndentTransformMixedCRLFNoTrailingNewlineAndMultiCursor() {
        // Pure helper regression: mixed indentation, CRLF, no trailing newline.
        let mixedCRLF = "    four\r\n\ttab\r\n  two\r\nzero"
        let outdented = FlashTextView.transformBlockIndentation(
            mixedCRLF,
            indentStyle: .spaces(4),
            unindent: true,
            fallbackLineEnding: "\r\n"
        )
        XCTAssertEqual(outdented.replacement, "four\r\ntab\r\ntwo\r\nzero")
        XCTAssertEqual(outdented.firstLineDelta, -4)
        XCTAssertEqual(outdented.totalDelta, -7) // -4 -1 -2 -0

        let indentedNoTrailing = FlashTextView.transformBlockIndentation(
            "line1\nline2",
            indentStyle: .spaces(2),
            unindent: false,
            fallbackLineEnding: "\n"
        )
        XCTAssertEqual(indentedNoTrailing.replacement, "  line1\n  line2")
        XCTAssertEqual(indentedNoTrailing.firstLineDelta, 2)
        XCTAssertEqual(indentedNoTrailing.totalDelta, 4)

        // Live FlashTextView single-selection + multi-selection indent/outdent + single undo.
        let initial = "alpha\r\nbeta\r\ngamma"
        let tv = FlashTextView(string: initial)
        tv.isEditable = true
        tv.indentStyle = .spaces(4)

        // Multi-cursor on line 1 (offset 2) and line 3 (offset 15, inside "gamma").
        let r1 = NSRange(location: 2, length: 0)
        let r3 = NSRange(location: 15, length: 0)
        tv.selectionManager.setSelectedRanges([r1, r3])
        tv.indentSelectedLines(unindent: false)
        XCTAssertEqual(tv.textStorage.string, "    alpha\r\nbeta\r\n    gamma")
        let afterIndentRanges = tv.selectionManager.textSelections.map(\.range).sorted { $0.location < $1.location }
        XCTAssertEqual(afterIndentRanges, [NSRange(location: 6, length: 0), NSRange(location: 23, length: 0)])

        // Single undo reverts BOTH multi-cursor indents together.
        tv._undoManager?.undo()
        XCTAssertEqual(tv.textStorage.string, initial)

        // Single-selection outdent with trailing newline preservation.
        let singleInitial = "\tfirst\n  second\n"
        tv.replaceCharacters(in: NSRange(location: 0, length: tv.textStorage.length), with: singleInitial)
        tv.selectionManager.setSelectedRange(NSRange(location: 0, length: singleInitial.utf16.count))
        tv.indentSelectedLines(unindent: true)
        XCTAssertEqual(tv.textStorage.string, "first\nsecond\n")
    }

    // MARK: - 7. Small-Sample Measured Timing Summary

    @MainActor
    func testBatch5MeasuredPerformanceSummary() throws {
        let dir = try makeTempDir("b5-perf")

        // [2a/2b] GlobalSearch searchInText sparse & truncated
        var sparseLines: [String] = []
        sparseLines.reserveCapacity(10_000)
        for i in 0..<10_000 {
            if i % 2000 == 500 {
                sparseLines.append("    let targetNeedle = \(i) // match")
            } else {
                sparseLines.append("    let normalVariableName_\(i) = \"some regular source line content \(i)\"")
            }
        }
        let sparseContent = sparseLines.joined(separator: "\n")
        let sparseURL = dir.appendingPathComponent("Sparse.swift")
        let regex = try WorkspaceSearchEngine.buildRegex(query: "targetNeedle", options: WorkspaceSearchOptions())

        let searchStart = ContinuousClock.now
        var totalFound = 0
        for _ in 0..<20 {
            let res = WorkspaceSearchEngine.searchInText(
                content: sparseContent,
                url: sparseURL,
                relativePath: "Sparse.swift",
                regex: regex,
                query: "targetNeedle",
                options: WorkspaceSearchOptions(),
                maxMatches: 1500
            )
            totalFound += res.matches.count
        }
        let searchElapsed = searchStart.duration(to: .now)
        XCTAssertEqual(totalFound, 100)

        let denseContent = (0..<10_000).map { "let needle_\($0) = \($0)" }.joined(separator: "\n")
        let denseRegex = try WorkspaceSearchEngine.buildRegex(query: "needle_", options: WorkspaceSearchOptions())
        let truncStart = ContinuousClock.now
        var truncFound = 0
        for _ in 0..<20 {
            let res = WorkspaceSearchEngine.searchInText(
                content: denseContent,
                url: sparseURL,
                relativePath: "Dense.swift",
                regex: denseRegex,
                query: "needle_",
                options: WorkspaceSearchOptions(),
                maxMatches: 10
            )
            truncFound += res.matches.count
            XCTAssertTrue(res.isTruncated)
        }
        let truncElapsed = truncStart.duration(to: .now)
        XCTAssertEqual(truncFound, 200)

        // [3] QuickOpen indexed filter on 5,000 files x 8 queries
        let rootPath = "/tmp/fake-workspace"
        let fakeURLs: [URL] = (0..<5_000).map { i in
            URL(fileURLWithPath: "\(rootPath)/Sources/Module\(i % 25)/Sub\(i % 10)/FileServiceItem\(i).swift")
        }
        let preIndexed = QuickOpenMatcher.buildIndex(urls: fakeURLs, rootPath: rootPath)
        let queries = ["f", "fs", "fsi", "fsi4", "mod", "serv", "item9", "sub3"]
        let qoStart = ContinuousClock.now
        var qoCount = 0
        for q in queries {
            let top40 = QuickOpenMatcher.filter(
                indexedWorkspaceFiles: preIndexed,
                recentFiles: [],
                hasWorkspaceOpen: true,
                query: q,
                rootPath: rootPath,
                limit: 40
            )
            qoCount += top40.count
        }
        let qoElapsed = qoStart.duration(to: .now)
        XCTAssertEqual(qoCount, 320)

        // [4] EditorFindEngine.replaceAll on 2,000 regex matches
        let replaceContent = (0..<2_000).map { i in
            "func sampleIdentifier_\(i)(arg: Int) -> Int { return sampleToken + \(i) } // padding padding padding \(i)"
        }.joined(separator: "\n")
        let repStart = ContinuousClock.now
        let repRes = EditorFindEngine.replaceAll(
            in: replaceContent,
            query: #"sample(Token)"#,
            replacement: "replaced_$1_value",
            isCaseSensitive: true,
            isRegex: true
        )
        let repElapsed = repStart.duration(to: .now)
        XCTAssertEqual(repRes.count, 2000)

        print("""
        === BATCH 5 POST-OPT MEASUREMENTS ===
        [2a] searchInText sparse (10k lines, 5 matches, x20): \(searchElapsed)
        [2b] searchInText truncated (10k lines, cap=10, x20): \(truncElapsed)
        [3] QuickOpen indexed+top40 (5k files, 8 queries): \(qoElapsed)
        [4] EditorFindEngine.replaceAll O(n) (2k regex matches): \(repElapsed)
        =====================================
        """)
    }
}
