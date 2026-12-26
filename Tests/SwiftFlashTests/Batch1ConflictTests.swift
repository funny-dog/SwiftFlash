import AppKit
import XCTest
@testable import SwiftFlash

final class Batch1ConflictTests: XCTestCase {

    // MARK: - 1. Stale Block Protection (Pure Parser)

    func testStaleBlockRefusedWhenCurrentSideEditedToDifferentOrSameLength() {
        let original = """
        top
        <<<<<<< HEAD
        ours
        =======
        theirs
        >>>>>>> feature
        bottom
        """ + "\n"

        let parsed = GitMergeConflictParser.parse(in: original)
        XCTAssertFalse(parsed.hasMalformedMarkers)
        XCTAssertEqual(parsed.blocks.count, 1)
        let staleBlock = parsed.blocks[0]

        // Edit `ours` -> `edited` (same line numbers, different length)
        let editedDifferentLength = original.replacingOccurrences(of: "\nours\n", with: "\nedited\n")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: editedDifferentLength),
            "Stale block must be refused instead of overwriting `edited` with stale `ours`"
        )
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepIncoming, in: editedDifferentLength)
        )
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepBoth, in: editedDifferentLength)
        )

        // Edit `ours` -> `mine` (exact same line numbers AND exact same byte length)
        let editedSameLength = original.replacingOccurrences(of: "\nours\n", with: "\nmine\n")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: editedSameLength),
            "Same-length in-block edit must still be detected as stale and refused"
        )

        // Edit incoming side `theirs` -> `remote` (same length)
        let editedIncoming = original.replacingOccurrences(of: "\ntheirs\n", with: "\nremote\n")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: editedIncoming)
        )
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepIncoming, in: editedIncoming)
        )

        // Edit marker label `HEAD` -> `MAIN` (same length)
        let editedMarker = original.replacingOccurrences(of: "<<<<<<< HEAD", with: "<<<<<<< MAIN")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: editedMarker)
        )
    }

    func testStaleBlockRefusedOnDiff3BaseEditAndUnicodeScalarEdit() {
        let diff3 = """
        top
        <<<<<<< HEAD
        caf\u{00E9}
        ||||||| base
        orig
        =======
        theirs
        >>>>>>> feature
        bottom
        """
        let parsed = GitMergeConflictParser.parse(in: diff3)
        XCTAssertEqual(parsed.blocks.count, 1)
        let staleBlock = parsed.blocks[0]

        // Same-length edit inside diff3 base section
        let baseEdited = diff3.replacingOccurrences(of: "\norig\n", with: "\nbase\n")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: baseEdited)
        )

        // Canonical-equivalent NFC -> NFD scalar change inside current section
        let nfdEdited = diff3.replacingOccurrences(of: "caf\u{00E9}", with: "cafe\u{0301}")
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: staleBlock, strategy: .keepCurrent, in: nfdEdited),
            "Canonical-equivalent Unicode scalar edit inside conflict block must be rejected"
        )
    }

    // MARK: - 2. CRLF Parsing & Resolution (Standard, Diff3, Multiple, No Trailing Newline)

    func testCRLFStandardConflictParsesAndPreservesCRLF() {
        let crlf = "top\r\n<<<<<<< HEAD\r\nours\r\n=======\r\ntheirs\r\n>>>>>>> feature\r\nbottom\r\n"

        let parsed = GitMergeConflictParser.parse(in: crlf)
        XCTAssertFalse(parsed.hasMalformedMarkers, "Valid CRLF conflict must not be marked malformed")
        XCTAssertEqual(parsed.blocks.count, 1, "Valid CRLF conflict must parse as 1 block")

        guard let block = parsed.blocks.first else { return }
        XCTAssertEqual(block.startLine, 1)
        XCTAssertNil(block.baseLine)
        XCTAssertEqual(block.separatorLine, 3)
        XCTAssertEqual(block.endLine, 5)
        XCTAssertEqual(block.currentLabel, "HEAD")
        XCTAssertEqual(block.incomingLabel, "feature")
        XCTAssertEqual(block.currentLines, ["ours"])
        XCTAssertEqual(block.incomingLines, ["theirs"])

        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepCurrent, in: crlf),
            "top\r\nours\r\nbottom\r\n"
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepIncoming, in: crlf),
            "top\r\ntheirs\r\nbottom\r\n"
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepBoth, in: crlf),
            "top\r\nours\r\ntheirs\r\nbottom\r\n"
        )
    }

    func testCRLFDiff3ConflictParsesAndResolvesPreservingCRLF() {
        let crlfDiff3 = "header\r\n<<<<<<< HEAD\r\nours1\r\nours2\r\n||||||| base\r\norig\r\n=======\r\ntheirs1\r\n>>>>>>> topic\r\nfooter\r\n"

        let parsed = GitMergeConflictParser.parse(in: crlfDiff3)
        XCTAssertFalse(parsed.hasMalformedMarkers)
        XCTAssertEqual(parsed.blocks.count, 1)
        guard let block = parsed.blocks.first else { return }

        XCTAssertEqual(block.baseLine, 4)
        XCTAssertEqual(block.currentLines, ["ours1", "ours2"])
        XCTAssertEqual(block.baseLines, ["orig"])
        XCTAssertEqual(block.incomingLines, ["theirs1"])
        XCTAssertEqual(block.currentLabel, "HEAD")
        XCTAssertEqual(block.incomingLabel, "topic")

        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepCurrent, in: crlfDiff3),
            "header\r\nours1\r\nours2\r\nfooter\r\n"
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepIncoming, in: crlfDiff3),
            "header\r\ntheirs1\r\nfooter\r\n"
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolve(block: block, strategy: .keepBoth, in: crlfDiff3),
            "header\r\nours1\r\nours2\r\ntheirs1\r\nfooter\r\n"
        )
    }

    func testTwoConflictsInOneFileLFAndCRLF() {
        let crlfTwo = [
            "intro",
            "<<<<<<< HEAD",
            "a1",
            "=======",
            "b1",
            ">>>>>>> feat",
            "middle",
            "<<<<<<< HEAD",
            "a2",
            "=======",
            "b2",
            ">>>>>>> feat",
            "outro"
        ].joined(separator: "\r\n") + "\r\n"

        let firstParse = GitMergeConflictParser.parse(in: crlfTwo)
        XCTAssertFalse(firstParse.hasMalformedMarkers)
        XCTAssertEqual(firstParse.blocks.count, 2)
        guard firstParse.blocks.count == 2 else { return }

        let oldSecondBlock = firstParse.blocks[1]

        // Resolve first conflict -> keepCurrent
        let afterFirst = GitMergeConflictParser.resolve(
            block: firstParse.blocks[0],
            strategy: .keepCurrent,
            in: crlfTwo
        )
        let expectedAfterFirst = [
            "intro",
            "a1",
            "middle",
            "<<<<<<< HEAD",
            "a2",
            "=======",
            "b2",
            ">>>>>>> feat",
            "outro"
        ].joined(separator: "\r\n") + "\r\n"
        XCTAssertEqual(afterFirst, expectedAfterFirst)

        guard let afterFirst else { return }

        // Using the old second block (stale line indices) must be refused
        XCTAssertNil(
            GitMergeConflictParser.resolve(block: oldSecondBlock, strategy: .keepIncoming, in: afterFirst)
        )

        // Re-parse and resolve second conflict -> keepIncoming
        let secondParse = GitMergeConflictParser.parse(in: afterFirst)
        XCTAssertFalse(secondParse.hasMalformedMarkers)
        XCTAssertEqual(secondParse.blocks.count, 1)
        guard let freshSecondBlock = secondParse.blocks.first else { return }

        let afterSecond = GitMergeConflictParser.resolve(
            block: freshSecondBlock,
            strategy: .keepIncoming,
            in: afterFirst
        )
        XCTAssertEqual(afterSecond, "intro\r\na1\r\nmiddle\r\nb2\r\noutro\r\n")
        XCTAssertFalse(GitMergeConflictParser.hasUnresolvedConflicts(in: afterSecond ?? ""))
    }

    func testNoTrailingNewlineAtEOFForLFAndCRLF() {
        // 1. Trailing line without newline (CRLF)
        let crlfNoEOF = "top\r\n<<<<<<< HEAD\r\nours\r\n=======\r\ntheirs\r\n>>>>>>> feat\r\nbottom"
        let p1 = GitMergeConflictParser.parse(in: crlfNoEOF)
        XCTAssertEqual(p1.blocks.count, 1)
        if let b1 = p1.blocks.first {
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b1, strategy: .keepCurrent, in: crlfNoEOF),
                "top\r\nours\r\nbottom"
            )
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b1, strategy: .keepBoth, in: crlfNoEOF),
                "top\r\nours\r\ntheirs\r\nbottom"
            )
        }

        // 2. Conflict block itself ends at EOF with NO trailing newline (CRLF)
        let crlfBlockAtEOF = "top\r\n<<<<<<< HEAD\r\nours\r\n=======\r\ntheirs\r\n>>>>>>> feat"
        let p2 = GitMergeConflictParser.parse(in: crlfBlockAtEOF)
        XCTAssertFalse(p2.hasMalformedMarkers)
        XCTAssertEqual(p2.blocks.count, 1)
        if let b2 = p2.blocks.first {
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b2, strategy: .keepCurrent, in: crlfBlockAtEOF),
                "top\r\nours"
            )
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b2, strategy: .keepIncoming, in: crlfBlockAtEOF),
                "top\r\ntheirs"
            )
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b2, strategy: .keepBoth, in: crlfBlockAtEOF),
                "top\r\nours\r\ntheirs"
            )
        }

        // 3. Conflict block at EOF with NO trailing newline and empty current side (LF & CRLF)
        let lfEmptyAtEOF = "top\n<<<<<<< HEAD\n=======\ntheirs\n>>>>>>> feat"
        let p3 = GitMergeConflictParser.parse(in: lfEmptyAtEOF)
        XCTAssertEqual(p3.blocks.count, 1)
        if let b3 = p3.blocks.first {
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b3, strategy: .keepCurrent, in: lfEmptyAtEOF),
                "top"
            )
        }

        let crlfEmptyAtEOF = "top\r\n<<<<<<< HEAD\r\n=======\r\ntheirs\r\n>>>>>>> feat"
        let p4 = GitMergeConflictParser.parse(in: crlfEmptyAtEOF)
        XCTAssertEqual(p4.blocks.count, 1)
        if let b4 = p4.blocks.first {
            XCTAssertEqual(
                GitMergeConflictParser.resolve(block: b4, strategy: .keepCurrent, in: crlfEmptyAtEOF),
                "top"
            )
        }
    }

    // MARK: - 3. Workspace + Editor Single-Undo & Stale Rejection

    @MainActor
    func testWorkspaceResolveSingleUndoAndStaleRefusalPreservesEdits() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashBatch1Conflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let initial = "top\r\n<<<<<<< HEAD\r\nours\r\n=======\r\ntheirs\r\n>>>>>>> feature\r\nbottom\r\n"
        let fileURL = dir.appendingPathComponent("conflict.txt")
        try initial.data(using: .utf8)!.write(to: fileURL)

        let suiteName = "SwiftFlashBatch1Conflict-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.openFile(url: fileURL)
        let tab = try XCTUnwrap(ws.activeTab)

        let editor = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        editor.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        editor.syncWithTab(tab)
        ws.registerEditorHandlers(
            EditorPaneHandlers(
                replaceAllText: { [weak editor] newText in
                    editor?.replaceEntireDocument(with: newText)
                }
            ),
            for: .primary
        )

        // Parse initial CRLF block
        let initialParse = GitMergeConflictParser.parse(in: tab.content)
        XCTAssertFalse(initialParse.hasMalformedMarkers)
        XCTAssertEqual(initialParse.blocks.count, 1)
        let staleBlock = try XCTUnwrap(initialParse.blocks.first)

        // User edits `ours` -> `mine` (same line count & same length) directly in the editor
        let oursRange = (editor.textView.string as NSString).range(of: "ours")
        editor.textView.replaceCharacters(in: oursRange, with: "mine")
        let expectedEdited = "top\r\n<<<<<<< HEAD\r\nmine\r\n=======\r\ntheirs\r\n>>>>>>> feature\r\nbottom\r\n"
        XCTAssertEqual(editor.textView.string, expectedEdited)
        XCTAssertEqual(ws.activeTab?.content, expectedEdited)

        // Attempting to resolve with the stale render-time block MUST refuse & keep `mine` intact
        let revBeforeStale = ws.gitWorkflow.mergeConflictRefreshRevision
        let acceptedStale = ws.resolveMergeConflict(
            inTabID: tab.id,
            block: staleBlock,
            strategy: .keepCurrent,
            pane: .primary
        )
        XCTAssertFalse(acceptedStale)
        XCTAssertEqual(ws.gitWorkflow.mergeConflictRefreshRevision, revBeforeStale + 1, "Stale refusal must bump refresh revision")
        XCTAssertEqual(ws.statusMessage, L10n("git.conflict.staleRefreshed"))
        XCTAssertEqual(editor.textView.string, expectedEdited, "Stale block must not overwrite user edits")
        XCTAssertEqual(ws.activeTab?.content, expectedEdited)

        // Also test revision mismatch check when expectedContentVersion is stale (e.g. edit outside conflict block)
        let freshParse = GitMergeConflictParser.parse(in: tab.content)
        XCTAssertEqual(freshParse.blocks.count, 1)
        let freshBlock = try XCTUnwrap(freshParse.blocks.first)
        let versionBeforeOutsideEdit = tab.contentVersion

        // Edit `top` -> `TOP` outside the conflict block
        let topRange = (editor.textView.string as NSString).range(of: "top")
        editor.textView.replaceCharacters(in: topRange, with: "TOP")
        let expectedOutsideEdited = "TOP\r\n<<<<<<< HEAD\r\nmine\r\n=======\r\ntheirs\r\n>>>>>>> feature\r\nbottom\r\n"
        XCTAssertEqual(editor.textView.string, expectedOutsideEdited)
        XCTAssertNotEqual(tab.contentVersion, versionBeforeOutsideEdit)

        let revBeforeVersionMismatch = ws.gitWorkflow.mergeConflictRefreshRevision
        let acceptedWrongVersion = ws.resolveMergeConflict(
            inTabID: tab.id,
            block: freshBlock,
            strategy: .keepCurrent,
            pane: .primary,
            expectedContentVersion: versionBeforeOutsideEdit
        )
        XCTAssertFalse(acceptedWrongVersion, "Stale expectedContentVersion must be refused and trigger refresh")
        XCTAssertEqual(ws.gitWorkflow.mergeConflictRefreshRevision, revBeforeVersionMismatch + 1)
        XCTAssertEqual(ws.statusMessage, L10n("git.conflict.staleRefreshed"))
        XCTAssertEqual(editor.textView.string, expectedOutsideEdited)

        // Now resolve with matching live block & live contentVersion -> keeps `mine`, preserves `TOP` & CRLF
        let latestParse = GitMergeConflictParser.parse(in: tab.content)
        XCTAssertEqual(latestParse.blocks.count, 1)
        let latestBlock = try XCTUnwrap(latestParse.blocks.first)
        let latestVersion = tab.contentVersion

        let revBeforeResolve = ws.gitWorkflow.mergeConflictRefreshRevision
        let acceptedLatest = ws.resolveMergeConflict(
            inTabID: tab.id,
            block: latestBlock,
            strategy: .keepCurrent,
            pane: .primary,
            expectedContentVersion: latestVersion
        )
        XCTAssertTrue(acceptedLatest)
        XCTAssertEqual(ws.gitWorkflow.mergeConflictRefreshRevision, revBeforeResolve + 1)
        let expectedResolved = "TOP\r\nmine\r\nbottom\r\n"
        XCTAssertEqual(editor.textView.string, expectedResolved)
        XCTAssertEqual(ws.activeTab?.content, expectedResolved)

        // Single undo restores the pre-resolution edited conflict text atomically
        XCTAssertTrue(editor.textView._undoManager?.canUndo ?? false)
        editor.textView._undoManager?.undo()
        XCTAssertEqual(editor.textView.string, expectedOutsideEdited)
        XCTAssertEqual(ws.activeTab?.content, expectedOutsideEdited)
    }

    @MainActor
    func testStandardLFConflictResolveDetailedAndL10nKeys() {
        let lf = "before\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> feat\nafter\n"
        let parsed = GitMergeConflictParser.parse(in: lf)
        XCTAssertFalse(parsed.hasMalformedMarkers)
        XCTAssertEqual(parsed.blocks.count, 1)
        guard let block = parsed.blocks.first else { return }

        XCTAssertEqual(
            GitMergeConflictParser.resolveDetailed(block: block, strategy: .keepCurrent, in: lf),
            .resolved("before\nours\nafter\n")
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolveDetailed(block: block, strategy: .keepIncoming, in: lf),
            .resolved("before\ntheirs\nafter\n")
        )
        XCTAssertEqual(
            GitMergeConflictParser.resolveDetailed(block: block, strategy: .keepBoth, in: lf),
            .resolved("before\nours\ntheirs\nafter\n")
        )

        let edited = lf.replacingOccurrences(of: "\nours\n", with: "\nmine\n")
        XCTAssertEqual(
            GitMergeConflictParser.resolveDetailed(block: block, strategy: .keepCurrent, in: edited),
            .stale
        )

        // Verify EN + ZH fallbacks exist for new L10n key
        let en = LocalizationManager.defaultEnglishStrings["git.conflict.staleRefreshed"]
        let zh = LocalizationManager.fallbackSimplifiedChineseStrings["git.conflict.staleRefreshed"]
        XCTAssertNotNil(en)
        XCTAssertNotNil(zh)
    }
}
