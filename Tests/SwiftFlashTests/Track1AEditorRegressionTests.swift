import AppKit
@preconcurrency import CodeEditTextView
import XCTest
@testable import SwiftFlash

final class Track1AEditorRegressionTests: XCTestCase {

    @MainActor
    private func makeTextView(_ text: String, language: CodeLanguage = .swift) -> FlashTextView {
        let tv = FlashTextView(
            string: text,
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .white,
            lineHeightMultiplier: 1.4,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tv.currentLanguage = language
        tv.layoutManager.layoutLines()
        return tv
    }

    // MARK: - V-P0-08: CRLF Line Operations

    @MainActor
    func testCRLFLineMoveDuplicateDeleteInsertNoCorruption() {
        let tv = makeTextView("line1\r\nline2\r\nline3")

        // Move line2 down past final line without trailing CRLF
        tv.selectionManager.setSelectedRange(NSRange(location: 7, length: 0))
        tv.moveSelectedLines(up: false)
        XCTAssertEqual(tv.string, "line1\r\nline3\r\nline2")

        // Move final line back up
        tv.moveSelectedLines(up: true)
        XCTAssertEqual(tv.string, "line1\r\nline2\r\nline3")

        // Duplicate final line (no trailing CRLF) down & up
        let line3Offset = ("line1\r\nline2\r\n" as NSString).length
        tv.selectionManager.setSelectedRange(NSRange(location: line3Offset, length: 0))
        tv.duplicateSelectedLines(up: false)
        XCTAssertEqual(tv.string, "line1\r\nline2\r\nline3\r\nline3")

        // Delete final duplicated line eats full \r\n (no orphan \r)
        tv.deleteSelectedLines()
        XCTAssertEqual(tv.string, "line1\r\nline2\r\nline3")
        XCTAssertFalse(tv.string.hasSuffix("\r"))

        // Duplicate final line up preserves CRLF
        let finalOffset = ("line1\r\nline2\r\n" as NSString).length
        tv.selectionManager.setSelectedRange(NSRange(location: finalOffset, length: 0))
        tv.duplicateSelectedLines(up: true)
        XCTAssertEqual(tv.string, "line1\r\nline2\r\nline3\r\nline3")

        // Insert line below CRLF line preserves \r\n without orphan \r
        tv.setText("    let a = 1\r\n    let b = 2")
        tv.layoutManager.layoutLines()
        tv.selectionManager.setSelectedRange(NSRange(location: 6, length: 0))
        tv.insertLine(above: false)
        XCTAssertEqual(tv.string, "    let a = 1\r\n    \r\n    let b = 2")
    }

    // MARK: - V-P1-11: HTML Block Comments, Line-Start Uncomment, Multi-Cursor Smart Newline

    @MainActor
    func testHTMLBlockCommentAndURLUncommentSafety() {
        let htmlTV = makeTextView("  <div>hello</div>\n", language: .html)
        htmlTV.selectionManager.setSelectedRange(NSRange(location: 2, length: 0))
        htmlTV.toggleComment()
        XCTAssertEqual(htmlTV.string, "  <!-- <div>hello</div> -->\n")
        htmlTV.toggleComment()
        XCTAssertEqual(htmlTV.string, "  <div>hello</div>\n")

        // Uncommenting must only remove leading comment prefix, never `//` inside URLs
        let swiftTV = makeTextView("    // let url = \"https://example.com\"\n", language: .swift)
        swiftTV.selectionManager.setSelectedRange(NSRange(location: 4, length: 0))
        swiftTV.toggleComment()
        XCTAssertEqual(swiftTV.string, "    let url = \"https://example.com\"\n")

        // Multi-cursor handleSmartNewline returns false so TextView handles all cursors
        let multiTV = makeTextView("aaa\nbbb", language: .swift)
        multiTV.selectionManager.setSelectedRanges([
            NSRange(location: 1, length: 0),
            NSRange(location: 5, length: 0)
        ])
        XCTAssertFalse(multiTV.handleSmartNewline())
    }

    // MARK: - V-P1-11: EditorFindEngine Multiline Anchors, Lookbehind & First Enter Index

    @MainActor
    func testEditorFindMultilineAnchorsTransparentBoundsAndFirstEnter() {
        let text = "foo = 1\nbar = 2\nfoo = 3"
        let anchorMatches = EditorFindEngine.findMatches(
            in: text,
            query: "^foo",
            isCaseSensitive: true,
            isRegex: true
        )
        XCTAssertEqual(anchorMatches.count, 2)

        // Lookbehind assertion with .withTransparentBounds
        let lookbehindText = "prefix_target other_target"
        let lbMatches = EditorFindEngine.findMatches(
            in: lookbehindText,
            query: "(?<=prefix_)target",
            isCaseSensitive: true,
            isRegex: true
        )
        XCTAssertEqual(lbMatches.count, 1)
        let replaced = EditorFindEngine.replacementString(
            in: lookbehindText,
            matchRange: lbMatches[0],
            query: "(?<=prefix_)target",
            replacement: "REPLACED",
            isCaseSensitive: true,
            isRegex: true
        )
        XCTAssertEqual(replaced, "REPLACED")

        // First Enter lands on match 0 instead of skipping to match 1
        let state = EditorFindState()
        state.findQuery = "foo"
        state.recomputeMatches(in: text, cursorLocation: 0)
        XCTAssertEqual(state.currentMatchIndex, 0)
        let firstStep = state.stepMatch(forward: true, cursorLocation: 0)
        XCTAssertEqual(firstStep, anchorMatches[0])
        XCTAssertEqual(state.currentMatchIndex, 0)
        let secondStep = state.stepMatch(forward: true, cursorLocation: anchorMatches[0].max)
        XCTAssertEqual(secondStep, anchorMatches[1])
        XCTAssertEqual(state.currentMatchIndex, 1)
    }

    // MARK: - V-P0-01: Out-of-Bounds Emphasis & Rects Clamping Safety

    @MainActor
    func testOutOfBoundsRectsAndEmphasisDoNotCrash() {
        let tv = makeTextView("let value = 12345")
        let oobRange = NSRange(location: 12, length: 20)
        let rects = tv.layoutManager.rectsFor(range: oobRange)
        XCTAssertFalse(rects.isEmpty)

        let completelyOob = NSRange(location: 999, length: 10)
        XCTAssertTrue(tv.layoutManager.rectsFor(range: completelyOob).isEmpty)

        // roundedPathForRange must clamp and not throw NSRangeException
        _ = tv.layoutManager.roundedPathForRange(oobRange)
        _ = tv.layoutManager.roundedPathForRange(completelyOob)

        // Adding an emphasis at EOF then deleting trailing characters safely clamps without crash
        tv.emphasisManager?.replaceEmphases(
            [Emphasis(range: NSRange(location: 12, length: 5), style: .underline(color: .systemRed))],
            for: "lsp-diagnostics"
        )
        tv.replaceCharacters(in: NSRange(location: 14, length: 3), with: "")
        tv.layoutManager.layoutLines()
        tv.emphasisManager?.updateLayerBackgrounds()
    }

    // MARK: - V-P1-04 & V-P1-05: Cursor Restoration & Per-Tab Undo Preservation

    @MainActor
    func testRemoveCursorsNilsViewAndSetTextCanPreserveUndo() {
        let tv = makeTextView("hello")
        _ = tv.becomeFirstResponder()
        tv.selectionManager.setSelectedRange(NSRange(location: 2, length: 0))
        let isCursorView: (NSView) -> Bool = { String(describing: type(of: $0)).contains("CursorView") }
        let cursorCountBeforeResign = tv.subviews.filter(isCursorView).count
        XCTAssertGreaterThanOrEqual(cursorCountBeforeResign, 1)
        _ = tv.resignFirstResponder()
        XCTAssertEqual(tv.subviews.filter(isCursorView).count, 0)
        _ = tv.becomeFirstResponder()
        XCTAssertGreaterThanOrEqual(tv.subviews.filter(isCursorView).count, 1)

        // Verify setText(..., clearUndoStack: false) preserves CEUndoManager stack
        tv.replaceCharacters(in: NSRange(location: 5, length: 0), with: " world")
        XCTAssertEqual(tv.string, "hello world")
        XCTAssertTrue(tv._undoManager?.canUndo ?? false)

        let savedUndo = tv._undoManager!
        tv.setText("other file", clearUndoStack: false)
        let otherUndo = CEUndoManager()
        tv.setUndoManager(otherUndo)
        XCTAssertFalse(tv._undoManager?.canUndo ?? true)

        // Switch back and undo
        tv.setText("hello world", clearUndoStack: false)
        tv.setUndoManager(savedUndo)
        XCTAssertTrue(tv._undoManager?.canUndo ?? false)
        tv._undoManager?.undo()
        XCTAssertEqual(tv.string, "hello")
    }

    // MARK: - Batch 1 Item 03: Split-Pane Unicode & Surrogate-Safe External Buffer Sync

    @MainActor
    private func makeSplitSyncHarness(initialText: String, fileName: String = "unicode-sync.txt") throws -> (
        tempDir: URL,
        fileURL: URL,
        suiteName: String,
        workspace: WorkspaceState,
        tabID: UUID,
        primary: HighPerformanceEditorContainerView,
        secondary: HighPerformanceEditorContainerView
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-split-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(fileName)
        try Data(initialText.utf8).write(to: fileURL)

        let suite = "dev.swiftflash.tests.splitsync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults)
        ws.openFile(url: fileURL)
        let tab = try XCTUnwrap(ws.activeTab)
        ws.activeTabID = tab.id
        ws.secondaryTabID = tab.id
        ws.isSplitEditorActive = true
        ws.focusedEditorPane = .primary

        let primary = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        let secondary = HighPerformanceEditorContainerView(workspace: ws, pane: .secondary)
        ws.registerEditorHandlers(
            EditorPaneHandlers(
                syncBufferExternally: { [weak primary] id, text in
                    primary?.syncExternalBufferChange(tabID: id, newContent: text)
                },
                applySaveCleanup: { [weak primary] id, text in
                    primary?.applySaveCleanup(id: id, content: text) ?? false
                }
            ),
            for: .primary
        )
        ws.registerEditorHandlers(
            EditorPaneHandlers(
                syncBufferExternally: { [weak secondary] id, text in
                    secondary?.syncExternalBufferChange(tabID: id, newContent: text)
                },
                applySaveCleanup: { [weak secondary] id, text in
                    secondary?.applySaveCleanup(id: id, content: text) ?? false
                }
            ),
            for: .secondary
        )
        primary.syncWithTab(tab)
        secondary.syncWithTab(tab)
        return (dir, fileURL, suite, ws, tab.id, primary, secondary)
    }

    @MainActor
    func testSplitPaneSyncDoesNotCorruptSurrogatePairsOrSkipCanonicalUnicodeEdits() throws {
        let initial = "😀 é\n"
        let harness = try makeSplitSyncHarness(initialText: initial)
        defer {
            harness.primary.teardown()
            harness.secondary.teardown()
            harness.workspace.teardownResources()
            try? FileManager.default.removeItem(at: harness.tempDir)
            UserDefaults(suiteName: harness.suiteName)?.removePersistentDomain(forName: harness.suiteName)
        }

        let primaryStorageRef = harness.primary.textView.textStorage
        let secondaryStorageRef = harness.secondary.textView.textStorage

        // 1. Primary replaces 😀 (U+1F600) with 😁 (U+1F601) — shares high surrogate 0xD83D!
        let emojiRange = NSRange(location: 0, length: ("😀" as NSString).length)
        harness.primary.textView.replaceCharacters(in: emojiRange, with: "😁")

        let afterEmoji = "😁 é\n"
        XCTAssertTrue(
            DocumentPolicy.identical(harness.primary.textView.string, afterEmoji),
            "Primary expected \(Array(afterEmoji.utf8)), got \(Array(harness.primary.textView.string.utf8))"
        )
        XCTAssertTrue(
            DocumentPolicy.identical(harness.secondary.textView.string, afterEmoji),
            "Secondary corrupted surrogate pair! Expected \(Array(afterEmoji.utf8)), got \(Array(harness.secondary.textView.string.utf8)) (\(harness.secondary.textView.string.debugDescription))"
        )
        XCTAssertFalse(harness.secondary.textView.string.contains("\u{FFFD}"))
        XCTAssertTrue(DocumentPolicy.identical(harness.workspace.activeTab?.content ?? "", afterEmoji))

        // 2. Secondary replaces precomposed é (U+00E9) with decomposed e + U+0301 (canonical-equivalent in Swift!)
        let eOffset = ("😁 " as NSString).length
        let composedERange = NSRange(location: eOffset, length: ("é" as NSString).length)
        harness.secondary.textView.replaceCharacters(in: composedERange, with: "e\u{0301}")

        let afterDecomposed = "😁 e\u{0301}\n"
        XCTAssertTrue(
            DocumentPolicy.identical(harness.secondary.textView.string, afterDecomposed),
            "Secondary expected decomposed bytes \(Array(afterDecomposed.utf8)), got \(Array(harness.secondary.textView.string.utf8))"
        )
        XCTAssertTrue(
            DocumentPolicy.identical(harness.workspace.activeTab?.content ?? "", afterDecomposed),
            "Workspace buffer skipped canonical-equivalent edit!"
        )
        XCTAssertTrue(
            DocumentPolicy.identical(harness.primary.textView.string, afterDecomposed),
            "Primary skipped canonical-equivalent Unicode edit! Expected \(Array(afterDecomposed.utf8)), got \(Array(harness.primary.textView.string.utf8))"
        )

        // Editor textStorage must NOT be re-initialized on sync.
        XCTAssertTrue(harness.primary.textView.textStorage === primaryStorageRef)
        XCTAssertTrue(harness.secondary.textView.textStorage === secondaryStorageRef)
    }

    @MainActor
    func testSplitPaneBidirectionalUnicodeZWJCRLFSyncEditUndoAndSaveBytes() throws {
        let initial = "😀 é 👨‍👩‍👧‍👦\r\nline2\r\n"
        let harness = try makeSplitSyncHarness(initialText: initial)
        defer {
            harness.primary.teardown()
            harness.secondary.teardown()
            harness.workspace.teardownResources()
            try? FileManager.default.removeItem(at: harness.tempDir)
            UserDefaults(suiteName: harness.suiteName)?.removePersistentDomain(forName: harness.suiteName)
        }

        let ws = harness.workspace
        let primary = harness.primary
        let secondary = harness.secondary

        func assertAllEqual(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
            let expectedBytes = Array(expected.utf8)
            XCTAssertEqual(Array(primary.textView.string.utf8), expectedBytes, "Primary mismatch", file: file, line: line)
            XCTAssertEqual(Array(secondary.textView.string.utf8), expectedBytes, "Secondary mismatch", file: file, line: line)
            XCTAssertEqual(Array((ws.activeTab?.content ?? "").utf8), expectedBytes, "Workspace mismatch", file: file, line: line)
            XCTAssertFalse(primary.textView.string.contains("\u{FFFD}"), file: file, line: line)
            XCTAssertFalse(secondary.textView.string.contains("\u{FFFD}"), file: file, line: line)
        }

        assertAllEqual(initial)

        // Place secondary cursor inside initial text before primary edits
        secondary.textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))

        // 1. Primary: 😀 -> 😁
        primary.textView.replaceCharacters(in: NSRange(location: 0, length: 2), with: "😁")
        let step1 = "😁 é 👨‍👩‍👧‍👦\r\nline2\r\n"
        assertAllEqual(step1)

        // 2. Secondary: 😁 -> 😀 (reverse emoji)
        secondary.textView.replaceCharacters(in: NSRange(location: 0, length: 2), with: "😀")
        assertAllEqual(initial)

        // 3. Primary: é -> e\u{0301}
        let eLoc = ("😀 " as NSString).length
        primary.textView.replaceCharacters(in: NSRange(location: eLoc, length: 1), with: "e\u{0301}")
        let step3 = "😀 e\u{0301} 👨‍👩‍👧‍👦\r\nline2\r\n"
        assertAllEqual(step3)

        // 4. Secondary: e\u{0301} -> é (reverse canonical equivalent)
        secondary.textView.replaceCharacters(in: NSRange(location: eLoc, length: 2), with: "é")
        assertAllEqual(initial)

        // 5. Primary: ZWJ sequence 👨‍👩‍👧‍👦 -> 👨‍👩‍👦‍👦
        let zwjLoc = ("😀 é " as NSString).length
        let zwjLen = ("👨‍👩‍👧‍👦" as NSString).length
        primary.textView.replaceCharacters(in: NSRange(location: zwjLoc, length: zwjLen), with: "👨‍👩‍👦‍👦")
        let step5 = "😀 é 👨‍👩‍👦‍👦\r\nline2\r\n"
        assertAllEqual(step5)

        // 6. Secondary: ZWJ sequence 👨‍👩‍👦‍👦 -> 👩‍💻
        let zwj2Len = ("👨‍👩‍👦‍👦" as NSString).length
        secondary.textView.replaceCharacters(in: NSRange(location: zwjLoc, length: zwj2Len), with: "👩‍💻")
        let step6 = "😀 é 👩‍💻\r\nline2\r\n"
        assertAllEqual(step6)

        // 7. Primary: CRLF -> LF on first line, then secondary restores CRLF + edits
        let crlfLoc = ("😀 é 👩‍💻" as NSString).length
        primary.textView.replaceCharacters(in: NSRange(location: crlfLoc, length: 2), with: "\n")
        let step7 = "😀 é 👩‍💻\nline2\r\n"
        assertAllEqual(step7)

        secondary.textView.replaceCharacters(in: NSRange(location: crlfLoc, length: 1), with: "\r\n")
        assertAllEqual(step6)

        // 8. Edit on secondary (add decomposed combining mark + emoji), then undo on secondary, then re-edit and save
        let endLoc = (step6 as NSString).length
        secondary.textView.replaceCharacters(in: NSRange(location: endLoc, length: 0), with: "e\u{0301}😁\r\n")
        let step8 = step6 + "e\u{0301}😁\r\n"
        assertAllEqual(step8)

        // Undo on secondary reverts step8 back to step6 across both panes & workspace
        XCTAssertTrue(secondary.textView._undoManager?.canUndo ?? false)
        secondary.textView._undoManager?.undo()
        assertAllEqual(step6)

        // Apply final edit on secondary (combining + emoji + CRLF), then save and check exact bytes on disk
        secondary.textView.replaceCharacters(in: NSRange(location: endLoc, length: 0), with: "cafe\u{0301} 😁\r\n")
        let finalExpected = step6 + "cafe\u{0301} 😁\r\n"
        assertAllEqual(finalExpected)

        XCTAssertTrue(ws.saveTab(id: harness.tabID))
        let diskBytes = try Data(contentsOf: harness.fileURL)
        XCTAssertEqual(diskBytes, Data(finalExpected.utf8))
        assertAllEqual(finalExpected)
    }

    func testExternalBufferSyncDiffNeverSplitsSurrogatesClustersZWJOrCRLF() {
        func apply(_ patch: ExternalBufferSyncDiff.Patch, to old: String) -> String {
            let mutable = NSMutableString(string: old)
            mutable.replaceCharacters(in: patch.replaceRange, with: patch.replacement)
            return mutable as String
        }

        // Identical text returns nil
        XCTAssertNil(ExternalBufferSyncDiff.compute(from: "😀 é\r\n", to: "😀 é\r\n"))

        // High-surrogate-sharing emoji: 😀 (D83D DE00) -> 😁 (D83D DE01)
        let emojiPatch = ExternalBufferSyncDiff.compute(from: "😀", to: "😁")
        XCTAssertEqual(emojiPatch?.replaceRange, NSRange(location: 0, length: 2))
        XCTAssertEqual(emojiPatch?.replacement, "😁")
        XCTAssertEqual(Array((emojiPatch?.replacement ?? "").utf8), Array("😁".utf8))
        XCTAssertFalse((emojiPatch?.replacement ?? "").contains("\u{FFFD}"))

        // Incremental high-surrogate-sharing emoji inside surrounding text
        let midEmoji = ExternalBufferSyncDiff.compute(from: "prefix 😀 suffix", to: "prefix 😁 suffix")
        XCTAssertEqual(midEmoji?.replaceRange, NSRange(location: 7, length: 2))
        XCTAssertEqual(midEmoji?.replacement, "😁")
        XCTAssertEqual(midEmoji?.isFullDocumentFallback, false)
        XCTAssertTrue(DocumentPolicy.identical(apply(midEmoji!, to: "prefix 😀 suffix"), "prefix 😁 suffix"))

        // Low-surrogate-sharing emoji: U+1F600 (D83D DE00) -> U+1F200 (D83C DE00)
        let lowSurrogatePatch = ExternalBufferSyncDiff.compute(from: "a\u{1F600}b", to: "a\u{1F200}b")
        XCTAssertEqual(lowSurrogatePatch?.replaceRange, NSRange(location: 1, length: 2))
        XCTAssertEqual(lowSurrogatePatch?.replacement, "\u{1F200}")
        XCTAssertEqual(lowSurrogatePatch?.isFullDocumentFallback, false)
        XCTAssertTrue(DocumentPolicy.identical(apply(lowSurrogatePatch!, to: "a\u{1F600}b"), "a\u{1F200}b"))

        // Canonical-equivalent Unicode: é (U+00E9) <-> e + U+0301
        let composeToDecomp = ExternalBufferSyncDiff.compute(from: "a é b", to: "a e\u{0301} b")
        XCTAssertEqual(composeToDecomp?.replaceRange, NSRange(location: 2, length: 1))
        XCTAssertEqual(Array((composeToDecomp?.replacement ?? "").utf8), Array("e\u{0301}".utf8))
        XCTAssertEqual(composeToDecomp?.isFullDocumentFallback, false)
        XCTAssertTrue(DocumentPolicy.identical(apply(composeToDecomp!, to: "a é b"), "a e\u{0301} b"))

        let decompToCompose = ExternalBufferSyncDiff.compute(from: "a e\u{0301} b", to: "a é b")
        XCTAssertEqual(decompToCompose?.replaceRange, NSRange(location: 2, length: 2))
        XCTAssertEqual(Array((decompToCompose?.replacement ?? "").utf8), Array("é".utf8))
        XCTAssertEqual(decompToCompose?.isFullDocumentFallback, false)
        XCTAssertTrue(DocumentPolicy.identical(apply(decompToCompose!, to: "a e\u{0301} b"), "a é b"))

        // Combining cluster replacement never slices between base and combining mark
        let combiningPatch = ExternalBufferSyncDiff.compute(from: "a e\u{0301} b", to: "a e\u{0302} b")
        XCTAssertEqual(combiningPatch?.replaceRange, NSRange(location: 2, length: 2))
        XCTAssertEqual(Array((combiningPatch?.replacement ?? "").utf8), Array("e\u{0302}".utf8))

        let appendCombiningPatch = ExternalBufferSyncDiff.compute(from: "a e b", to: "a e\u{0301} b")
        XCTAssertEqual(appendCombiningPatch?.replaceRange, NSRange(location: 2, length: 1))
        XCTAssertEqual(Array((appendCombiningPatch?.replacement ?? "").utf8), Array("e\u{0301}".utf8))

        // ZWJ sequence replaced atomically inside surrounding text
        let zwjOld = "x 👨‍👩‍👧‍👦 y"
        let zwjNew = "x 👨‍👩‍👦‍👦 y"
        let zwjPatch = ExternalBufferSyncDiff.compute(from: zwjOld, to: zwjNew)
        XCTAssertEqual(zwjPatch?.replaceRange, NSRange(location: 2, length: ("👨‍👩‍👧‍👦" as NSString).length))
        XCTAssertEqual(zwjPatch?.replacement, "👨‍👩‍👦‍👦")
        XCTAssertEqual(zwjPatch?.isFullDocumentFallback, false)
        XCTAssertTrue(DocumentPolicy.identical(apply(zwjPatch!, to: zwjOld), zwjNew))

        // Regional indicator flags
        let flagPatch = ExternalBufferSyncDiff.compute(from: "🇺🇸🇬🇧", to: "🇺🇸🇯🇵")
        XCTAssertEqual(flagPatch?.replaceRange, NSRange(location: 4, length: 4))
        XCTAssertEqual(flagPatch?.replacement, "🇯🇵")
        XCTAssertEqual(flagPatch?.isFullDocumentFallback, false)

        // CRLF pairs are never split
        let crlfToLF = ExternalBufferSyncDiff.compute(from: "a\r\nb", to: "a\nb")
        XCTAssertEqual(crlfToLF?.replaceRange, NSRange(location: 1, length: 2))
        XCTAssertEqual(crlfToLF?.replacement, "\n")
        XCTAssertTrue(DocumentPolicy.identical(apply(crlfToLF!, to: "a\r\nb"), "a\nb"))

        let lfToCRLF = ExternalBufferSyncDiff.compute(from: "a\nb", to: "a\r\nb")
        XCTAssertEqual(lfToCRLF?.replaceRange, NSRange(location: 1, length: 1))
        XCTAssertEqual(lfToCRLF?.replacement, "\r\n")
        XCTAssertTrue(DocumentPolicy.identical(apply(lfToCRLF!, to: "a\nb"), "a\r\nb"))

        // Safe selection snapping keeps cursor out of surrogates, combining clusters, ZWJ, and CRLF
        XCTAssertEqual(ExternalBufferSyncDiff.safeSelectionRange(NSRange(location: 1, length: 0), in: "😀"), NSRange(location: 0, length: 0))
        XCTAssertEqual(ExternalBufferSyncDiff.safeSelectionRange(NSRange(location: 1, length: 0), in: "e\u{0301}"), NSRange(location: 0, length: 0))
        XCTAssertEqual(ExternalBufferSyncDiff.safeSelectionRange(NSRange(location: 5, length: 0), in: "👨‍👩‍👧‍👦"), NSRange(location: 0, length: 0))
        XCTAssertEqual(ExternalBufferSyncDiff.safeSelectionRange(NSRange(location: 2, length: 0), in: "a\r\nb"), NSRange(location: 1, length: 0))
        XCTAssertEqual(ExternalBufferSyncDiff.safeSelectionRange(NSRange(location: 1, length: 2), in: "😀😁"), NSRange(location: 0, length: 4))
    }

    @MainActor
    func testSplitPaneSelectionSnapsAndMultiStepUndoStaysConsistent() throws {
        let initial = "ab\n"
        let harness = try makeSplitSyncHarness(initialText: initial)
        defer {
            harness.primary.teardown()
            harness.secondary.teardown()
            harness.workspace.teardownResources()
            try? FileManager.default.removeItem(at: harness.tempDir)
            UserDefaults(suiteName: harness.suiteName)?.removePersistentDomain(forName: harness.suiteName)
        }

        let primaryStorageRef = harness.primary.textView.textStorage
        let secondaryStorageRef = harness.secondary.textView.textStorage

        // Place secondary caret at UTF-16 offset 1 (between 'a' and 'b').
        harness.secondary.textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))

        // Primary replaces "ab" with "😀" (UTF-16 length 2). Secondary's offset 1 would split the surrogate!
        harness.primary.textView.replaceCharacters(in: NSRange(location: 0, length: 2), with: "😀")
        let snappedSel = harness.secondary.textView.selectionManager.textSelections.first?.range
        XCTAssertEqual(snappedSel, NSRange(location: 0, length: 0))

        // Typing at secondary's snapped caret must NOT split 😀.
        harness.secondary.textView.replaceCharacters(in: snappedSel!, with: "X")
        XCTAssertTrue(DocumentPolicy.identical(harness.primary.textView.string, "X😀\n"))
        XCTAssertTrue(DocumentPolicy.identical(harness.secondary.textView.string, "X😀\n"))
        XCTAssertTrue(DocumentPolicy.identical(harness.workspace.activeTab?.content ?? "", "X😀\n"))

        // Undo step 1 on secondary reverts only "X" (separate undo group from primary's synced edit).
        harness.secondary.textView._undoManager?.undo()
        XCTAssertTrue(DocumentPolicy.identical(harness.primary.textView.string, "😀\n"))
        XCTAssertTrue(DocumentPolicy.identical(harness.secondary.textView.string, "😀\n"))
        XCTAssertTrue(DocumentPolicy.identical(harness.workspace.activeTab?.content ?? "", "😀\n"))

        // Undo step 2 on secondary reverts primary's synced "😀" back to "ab".
        harness.secondary.textView._undoManager?.undo()
        XCTAssertTrue(DocumentPolicy.identical(harness.primary.textView.string, initial))
        XCTAssertTrue(DocumentPolicy.identical(harness.secondary.textView.string, initial))
        XCTAssertTrue(DocumentPolicy.identical(harness.workspace.activeTab?.content ?? "", initial))

        // Editor storage must never have been re-initialized.
        XCTAssertTrue(harness.primary.textView.textStorage === primaryStorageRef)
        XCTAssertTrue(harness.secondary.textView.textStorage === secondaryStorageRef)
    }
}
