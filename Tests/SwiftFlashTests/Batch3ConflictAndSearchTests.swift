import AppKit
import Foundation
import XCTest
@testable import SwiftFlash

@MainActor
final class Batch3ConflictAndSearchTests: XCTestCase {
    private var baseDir: URL!
    private var rootDir: URL!
    private var tagsDir: URL!
    private var bookmarksDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var workspace: WorkspaceState!

    override func setUp() async throws {
        baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashBatch3-\(UUID().uuidString)", isDirectory: true)
        rootDir = baseDir.appendingPathComponent("Project", isDirectory: true)
        tagsDir = baseDir.appendingPathComponent("TagsStore", isDirectory: true)
        bookmarksDir = baseDir.appendingPathComponent("BookmarksStore", isDirectory: true)
        for dir in [rootDir, tagsDir, bookmarksDir] {
            try FileManager.default.createDirectory(at: dir!, withIntermediateDirectories: true)
        }
        suiteName = "dev.swiftflash.tests.batch3.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        workspace = WorkspaceState(
            initialURL: rootDir,
            userDefaults: defaults,
            restoreLastProjectIfNil: false,
            fileTagsStorageDirectory: tagsDir,
            bookmarksStorageDirectory: bookmarksDir
        )
    }

    override func tearDown() async throws {
        workspace.teardownResources()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: baseDir)
    }

    // MARK: - 1. External Conflict Diff

    func testExternalConflictDiffSeparatesDiskSnapshotAndLocalBufferWithoutClearingConflict() async throws {
        let fileURL = rootDir.appendingPathComponent("notes.txt")
        let initial = "line 1\nline 2\nline 3\n"
        try Data(initial.utf8).write(to: fileURL)

        workspace.openFile(url: fileURL)
        let originalTabID = try XCTUnwrap(workspace.activeTabID)

        // Make unsaved local edit.
        let localText = "line 1\nline 2 LOCAL 未保存 🚀\nline 3\n"
        _ = workspace.openTabs[0].updateBufferContent(localText)
        XCTAssertTrue(workspace.openTabs[0].isDirty)
        workspace.editorStatus.cursorLine = 2
        workspace.editorStatus.cursorColumn = 8

        // External tool modifies file on disk.
        let diskV1 = "line 1\nline 2 DISK 外部修改\nline 3\n"
        try Data(diskV1.utf8).write(to: fileURL)
        workspace.recheckOpenTabsDiskState()

        let origAfterDetect = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == originalTabID }))
        XCTAssertTrue(origAfterDetect.hasExternalConflict)

        // Open conflict comparison.
        await workspace.compareExternalConflict(tabID: originalTabID).value

        let diffKey = WorkspaceState.externalConflictDiffKey(forTabID: originalTabID)
        let session = try XCTUnwrap(workspace.gitWorkflow.diffSessionsByKey[diffKey])
        guard case .externalConflict(let conflict) = session.origin else {
            return XCTFail("Expected externalConflict origin")
        }

        // Left must be disk latest, Right must be unsaved local buffer.
        XCTAssertFalse(session.parsed.rawUnifiedDiff.isEmpty, "Diff must not compare identical buffers")
        XCTAssertTrue(session.parsed.rawUnifiedDiff.contains("-line 2 DISK 外部修改"))
        XCTAssertTrue(session.parsed.rawUnifiedDiff.contains("+line 2 LOCAL 未保存 🚀"))
        XCTAssertEqual(conflict.tabID, originalTabID)
        XCTAssertEqual(conflict.returnLine, 2)
        XCTAssertEqual(conflict.returnColumn, 8)
        XCTAssertNil(conflict.diskIssueMessage)

        // Opening diff does not clear conflict or write to disk.
        let origDuringDiff = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == originalTabID }))
        XCTAssertTrue(origDuringDiff.hasExternalConflict)
        XCTAssertEqual(origDuringDiff.content, localText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), diskV1)

        // Return to original edit location switches back to bound tabID and schedules exact jump.
        XCTAssertTrue(workspace.returnToTabFromExternalConflict(key: diffKey))
        XCTAssertEqual(workspace.activeTabID, originalTabID)
        let returnedTab = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == originalTabID }))
        XCTAssertEqual(returnedTab.pendingJumpLine, 2)
        XCTAssertEqual(returnedTab.pendingJumpColumn, 8)

        // When original tab is already showing in the active pane, jumps immediately via handler.
        var jumped: (Int, Int?)?
        workspace.onJumpToLocationRequested = { line, col in jumped = (line, col) }
        XCTAssertTrue(workspace.returnToTabFromExternalConflict(key: diffKey))
        XCTAssertEqual(jumped?.0, 2)
        XCTAssertEqual(jumped?.1, 8)

        // Closing diff tab must not clear conflict or modify local/disk content.
        let diffTabID = try XCTUnwrap(workspace.openTabs.first(where: { $0.virtualKey == diffKey })?.id)
        _ = workspace.closeTab(id: diffTabID)
        XCTAssertNil(workspace.gitWorkflow.diffSessionsByKey[diffKey])
        let origAfterClose = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == originalTabID }))
        XCTAssertTrue(origAfterClose.hasExternalConflict)
        XCTAssertEqual(origAfterClose.content, localText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), diskV1)
    }

    func testExternalConflictDiffRejectsStaleActionsWhenDiskOrLocalChangesAgain() async throws {
        let fileURL = rootDir.appendingPathComponent("stale.txt")
        try Data("base\n".utf8).write(to: fileURL)

        workspace.openFile(url: fileURL)
        let tabID = try XCTUnwrap(workspace.activeTabID)
        _ = workspace.openTabs[0].updateBufferContent("local-edit\n")

        try Data("disk-v1\n".utf8).write(to: fileURL)
        workspace.recheckOpenTabsDiskState()

        await workspace.compareExternalConflict(tabID: tabID).value
        let diffKey = WorkspaceState.externalConflictDiffKey(forTabID: tabID)

        // External tool modifies file a SECOND time while comparison is open.
        try Data("disk-v2\n".utf8).write(to: fileURL)
        workspace.recheckOpenTabsDiskState()

        // Reload and KeepLocal from the stale diff snapshot must be rejected.
        XCTAssertFalse(workspace.applyExternalConflictReload(fromDiffKey: diffKey))
        XCTAssertFalse(workspace.applyExternalConflictKeepLocal(fromDiffKey: diffKey))
        let origAfterDiskV2 = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == tabID }))
        XCTAssertTrue(origAfterDiskV2.hasExternalConflict)
        XCTAssertEqual(origAfterDiskV2.content, "local-edit\n")
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "disk-v2\n")

        if case .externalConflict(let conflict) = workspace.gitWorkflow.diffSessionsByKey[diffKey]?.origin {
            XCTAssertTrue(conflict.isStale)
        } else {
            XCTFail("Expected externalConflict session")
        }

        // Refresh diff snapshot to disk-v2.
        await workspace.compareExternalConflict(tabID: tabID, reloading: true).value

        // Now modify LOCAL buffer while diff is open -> actions must be rejected again.
        if let origIdx = workspace.openTabs.firstIndex(where: { $0.id == tabID }) {
            _ = workspace.openTabs[origIdx].updateBufferContent("local-edit-2\n")
        }
        XCTAssertFalse(workspace.applyExternalConflictReload(fromDiffKey: diffKey))
        XCTAssertFalse(workspace.applyExternalConflictKeepLocal(fromDiffKey: diffKey))
        XCTAssertEqual(workspace.openTabs.first(where: { $0.id == tabID })?.content, "local-edit-2\n")
        XCTAssertTrue(workspace.openTabs.first(where: { $0.id == tabID })?.hasExternalConflict == true)
    }

    func testConflictResolutionUsesVerifiedDiskVersionAndOnlyResolvesOnce() async throws {
        for reload in [true, false] {
            let file = rootDir.appendingPathComponent(reload ? "reload.txt" : "keep.txt")
            try Data("original".utf8).write(to: file)
            workspace.openFile(url: file)
            let id = try XCTUnwrap(workspace.activeTabID)
            let index = try XCTUnwrap(workspace.openTabs.firstIndex(where: { $0.id == id }))
            _ = workspace.openTabs[index].updateBufferContent("local")
            workspace.openTabs[index].hasExternalConflict = true
            let disk = Data([0xEF, 0xBB, 0xBF]) + Data("disk\r\n".utf8)
            try disk.write(to: file)
            let key = WorkspaceState.externalConflictDiffKey(forTabID: id)
            await workspace.compareExternalConflict(tabID: id).value

            if reload {
                XCTAssertTrue(workspace.applyExternalConflictReload(fromDiffKey: key))
            } else {
                XCTAssertTrue(workspace.applyExternalConflictKeepLocal(fromDiffKey: key))
            }
            let tab = try XCTUnwrap(workspace.openTabs.first(where: { $0.id == id }))
            XCTAssertEqual(workspace.focusedTabID, id)
            XCTAssertFalse(tab.hasExternalConflict)
            XCTAssertEqual(tab.content, reload ? "disk\r\n" : "local")
            XCTAssertEqual(tab.hadUTF8BOM, reload)
            XCTAssertEqual(tab.isDirty, !reload)
            XCTAssertEqual(tab.savedDiskContentHash, WorkspaceState.sha256Digest(of: disk))
            XCTAssertEqual(try Data(contentsOf: file), disk)
            XCTAssertFalse(workspace.applyExternalConflictReload(fromDiffKey: key))
            XCTAssertFalse(workspace.applyExternalConflictKeepLocal(fromDiffKey: key))
        }
    }

    func testExternalConflictDiffHandlesDeletedDiskFileAndPreservesLocal() async throws {
        let fileURL = rootDir.appendingPathComponent("deleted.txt")
        try Data("original\n".utf8).write(to: fileURL)
        workspace.openFile(url: fileURL)
        let tabID = try XCTUnwrap(workspace.activeTabID)
        _ = workspace.openTabs[0].updateBufferContent("unsaved important work\n")

        try FileManager.default.removeItem(at: fileURL)
        workspace.recheckOpenTabsDiskState()
        workspace.openTabs[0].hasExternalConflict = true

        await workspace.compareExternalConflict(tabID: tabID).value
        let diffKey = WorkspaceState.externalConflictDiffKey(forTabID: tabID)
        guard case .externalConflict(let conflict) = workspace.gitWorkflow.diffSessionsByKey[diffKey]?.origin else {
            return XCTFail("Expected externalConflict origin")
        }
        XCTAssertNotNil(conflict.diskIssueMessage)
        XCTAssertFalse(workspace.applyExternalConflictReload(fromDiffKey: diffKey))
        XCTAssertEqual(workspace.openTabs.first(where: { $0.id == tabID })?.content, "unsaved important work\n")
        XCTAssertTrue(workspace.openTabs.first(where: { $0.id == tabID })?.hasExternalConflict == true)

        XCTAssertTrue(workspace.applyExternalConflictKeepLocal(fromDiffKey: diffKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(workspace.focusedTab?.content, "unsaved important work\n")
        XCTAssertEqual(workspace.focusedTab?.hasExternalConflict, false)
    }

    func testExternalConflictDiffDetectsLineEndingAndEncodingDifferences() async throws {
        let fileURL = rootDir.appendingPathComponent("encoding.txt")
        let crlfBOM = Data([0xEF, 0xBB, 0xBF]) + Data("alpha\r\nbeta\r\n".utf8)
        try crlfBOM.write(to: fileURL)

        workspace.openFile(url: fileURL)
        let tabID = try XCTUnwrap(workspace.activeTabID)
        workspace.openTabs[0].hadUTF8BOM = false
        _ = workspace.openTabs[0].updateBufferContent("alpha\nbeta\n")
        workspace.openTabs[0].hasExternalConflict = true

        await workspace.compareExternalConflict(tabID: tabID).value
        let diffKey = WorkspaceState.externalConflictDiffKey(forTabID: tabID)
        guard case .externalConflict(let conflict) = workspace.gitWorkflow.diffSessionsByKey[diffKey]?.origin else {
            return XCTFail("Expected externalConflict origin")
        }
        XCTAssertTrue(conflict.metadataDiffers)
        XCTAssertEqual(conflict.diskHadUTF8BOM, true)
        XCTAssertEqual(conflict.localHadUTF8BOM, false)
        XCTAssertEqual(conflict.diskLineEndingLabel, "CRLF")
        XCTAssertEqual(conflict.localLineEndingLabel, "LF")
        XCTAssertFalse(workspace.gitWorkflow.diffSessionsByKey[diffKey]!.parsed.rawUnifiedDiff.isEmpty)
    }

    // MARK: - 2. Global Search Pinned Results & Copy All Matching Lines

    func testPinTwoConsecutiveSearchesAndCopyDeduplicatedFullLines() throws {
        let fileA = rootDir.appendingPathComponent("a.swift")
        let fileB = rootDir.appendingPathComponent("b.swift")
        let longLine = "    let greeting = \"hello hello 中文 🚀 \" + String(repeating: \"x\", count: 80) // hello"
        let contentA = "\(longLine)\nsecond line\n"
        let contentB = "alpha hello beta\nhello again\n"
        try Data(contentA.utf8).write(to: fileA)
        try Data(contentB.utf8).write(to: fileB)

        let options1 = WorkspaceSearchOptions(caseSensitive: false, wholeWord: false, useRegex: false, scope: .workspace)
        let regex1 = try WorkspaceSearchEngine.buildRegex(query: "hello", options: options1)
        let matches1 = WorkspaceSearchEngine.searchInText(
            content: contentB, url: fileB, relativePath: "b.swift", regex: regex1, query: "hello", options: options1
        ).matches + WorkspaceSearchEngine.searchInText(
            content: contentA, url: fileA, relativePath: "a.swift", regex: regex1, query: "hello", options: options1
        ).matches

        workspace.searchState.searchQuery = "hello"
        workspace.searchState.searchResults = matches1
        workspace.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: rootDir.standardized.path,
            query: "hello",
            options: options1,
            isTruncated: true,
            totalOccurrences: matches1.reduce(0) { $0 + $1.matchCount },
            matchingLineCount: matches1.count,
            matchingFileCount: 2
        )

        let pin1 = try XCTUnwrap(workspace.pinCurrentSearchResults())
        XCTAssertTrue(pin1.isTruncated)
        XCTAssertEqual(pin1.query, "hello")

        // Second search must NOT overwrite the first pinned result tab.
        let options2 = WorkspaceSearchOptions(caseSensitive: true, wholeWord: false, useRegex: false, scope: .openFiles)
        let regex2 = try WorkspaceSearchEngine.buildRegex(query: "alpha", options: options2)
        let matches2 = WorkspaceSearchEngine.searchInText(
            content: contentB, url: fileB, relativePath: "b.swift", regex: regex2, query: "alpha", options: options2
        ).matches
        workspace.searchState.searchQuery = "alpha"
        workspace.searchState.searchResults = matches2
        workspace.searchState.lastCompletedSearch = CompletedGlobalSearchSignature(
            rootPath: rootDir.standardized.path,
            query: "alpha",
            options: options2,
            isTruncated: false,
            totalOccurrences: 1,
            matchingLineCount: 1,
            matchingFileCount: 1
        )
        let pin2 = try XCTUnwrap(workspace.pinCurrentSearchResults())

        XCTAssertNotEqual(pin1.key, pin2.key)
        XCTAssertEqual(workspace.searchState.pinnedSessionsByKey[pin1.key]?.query, "hello")
        XCTAssertEqual(workspace.searchState.pinnedSessionsByKey[pin1.key]?.matches.count, 3)
        XCTAssertEqual(workspace.searchState.pinnedSessionsByKey[pin2.key]?.query, "alpha")
        XCTAssertEqual(workspace.searchState.pinnedSessionsByKey[pin2.key]?.options.scope, .openFiles)

        // Copy all matching lines: ordered by file & line, multiple hits on line 1 of a.swift copied ONCE,
        // and full raw line (including leading spaces & long tail) preserved without UI truncation.
        let duplicatedMatches = [matches1[2], matches1[0], matches1[2], matches1[1]]
        let uniqueLines = WorkspaceSearchCopyHelper.orderedUniqueFullLines(from: duplicatedMatches)
        XCTAssertEqual(uniqueLines, [longLine, "alpha hello beta", "hello again"])

        // Pinned validation: unchanged file is valid.
        let validRes = workspace.openPinnedSearchMatch(pin1.matches.first(where: { $0.relativePath == "a.swift" })!,
                                                       inSessionKey: pin1.key, inSideSplit: false)
        if case .valid = validRes {
            // OK
        } else {
            XCTFail("Expected valid match before modification, got \(validRes)")
        }

        // Modify file on disk -> pinned hit becomes movedOrModified and surfaces warning.
        try Data("changed line without match\nsecond line\n".utf8).write(to: fileA)
        // Update open buffer too if open.
        if let idx = workspace.openTabs.firstIndex(where: { $0.url?.standardized.path == fileA.standardized.path }) {
            _ = workspace.openTabs[idx].updateBufferContent("changed line without match\nsecond line\n")
        }
        let staleRes = workspace.openPinnedSearchMatch(pin1.matches.first(where: { $0.relativePath == "a.swift" })!,
                                                       inSessionKey: pin1.key, inSideSplit: false)
        if case .movedOrModified = staleRes {
            XCTAssertNotNil(workspace.searchState.pinnedSessionsByKey[pin1.key]?.lastValidationWarning)
        } else {
            XCTFail("Expected movedOrModified after source edit, got \(staleRes)")
        }

        // Delete unopened file -> fileMissing.
        if let bIdx = workspace.openTabs.firstIndex(where: { $0.url?.standardized.path == fileB.standardized.path }) {
            _ = workspace.closeTab(id: workspace.openTabs[bIdx].id)
        }
        try FileManager.default.removeItem(at: fileB)
        let missingRes = workspace.openPinnedSearchMatch(pin2.matches[0], inSessionKey: pin2.key, inSideSplit: false)
        if case .fileMissing = missingRes {
            XCTAssertNotNil(workspace.searchState.pinnedSessionsByKey[pin2.key]?.lastValidationWarning)
        } else {
            XCTFail("Expected fileMissing after deletion, got \(missingRes)")
        }
    }

    // MARK: - 3. In-File Find Matching Lines Only

    func testInFileMatchingLinesGroupsUniqueLinesHandlesEmojiAndRestoresCursor() throws {
        let doc = "第一行 没有\n第二行 foo 与 🚀foo👨‍👩‍👧‍👦\n第三行 bar\n第四行 FOO\n"
        let tab = EditorTab(id: UUID(), url: nil, title: "sample.txt", content: doc, savedContent: doc, language: .plainText)
        workspace.openTabs = [tab]
        workspace.activeTabID = tab.id

        let originalCursor = NSRange(location: 4, length: 2)
        var currentSelection = originalCursor
        workspace.onGetSelectedRangeInActiveEditor = { currentSelection }
        workspace.onHighlightRangeRequested = { currentSelection = $0 }

        workspace.findState.findQuery = "foo"
        workspace.findState.isCaseSensitive = false
        workspace.findState.isFindBarVisible = true
        workspace.toggleFindMatchingLinesOnly()

        XCTAssertTrue(workspace.findState.isMatchingLinesOnlyVisible)
        XCTAssertEqual(workspace.findState.matchingLines.map(\.lineNumber), [2, 4])
        XCTAssertEqual(workspace.findState.matchingLines[0].matchCount, 2)
        XCTAssertEqual(workspace.findState.matchingLines[0].rawLineText, "第二行 foo 与 🚀foo👨‍👩‍👧‍👦")
        XCTAssertEqual(workspace.findState.matchingLines[1].matchCount, 1)
        // Source text & version untouched.
        XCTAssertEqual(workspace.openTabs[0].content, doc)
        XCTAssertEqual(workspace.openTabs[0].contentVersion, tab.contentVersion)

        // Click matching line 4 to preview -> cursor moves there.
        workspace.jumpToFindMatchingLine(workspace.findState.matchingLines[1], closePanel: false)
        XCTAssertNotEqual(currentSelection, originalCursor)

        // Exit filter mode -> original cursor restored!
        workspace.closeFindMatchingLinesOnly(restoreCursor: true)
        XCTAssertFalse(workspace.findState.isMatchingLinesOnlyVisible)
        XCTAssertEqual(currentSelection, originalCursor)

        // Selection scope narrows matching lines strictly to line 2.
        let nsDoc = doc as NSString
        let line2Range = nsDoc.lineRange(for: NSRange(location: nsDoc.range(of: "第二行").location, length: 1))
        workspace.findState.scope = line2Range
        workspace.toggleFindMatchingLinesOnly()
        XCTAssertEqual(workspace.findState.matchingLines.map(\.lineNumber), [2])

        // Invalid regex clears lines and marks invalidRegex distinctly.
        workspace.findState.scope = nil
        workspace.findState.isRegex = true
        workspace.findState.findQuery = "[unclosed"
        workspace.recomputeFindMatches()
        XCTAssertTrue(workspace.findState.invalidRegex)
        XCTAssertTrue(workspace.findState.matchingLines.isEmpty)

        // Valid regex with zero matches marks !invalidRegex and empty lines.
        workspace.findState.findQuery = "不存在的词"
        workspace.recomputeFindMatches()
        XCTAssertFalse(workspace.findState.invalidRegex)
        XCTAssertTrue(workspace.findState.matchingLines.isEmpty)
        XCTAssertTrue(workspace.findState.matches.isEmpty)
    }
}
