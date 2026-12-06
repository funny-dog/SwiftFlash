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
}
