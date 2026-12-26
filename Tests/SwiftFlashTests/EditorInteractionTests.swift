import AppKit
@preconcurrency import CodeEditTextView
import XCTest
@testable import SwiftFlash

@MainActor
final class EditorInteractionTests: XCTestCase {
    private func editor(_ text: String) -> FlashTextView {
        let view = FlashTextView(string: text, font: .monospacedSystemFont(ofSize: 14, weight: .regular),
                                 textColor: .labelColor, lineHeightMultiplier: 1.618, wrapLines: false,
                                 isEditable: true, isSelectable: true, letterSpacing: 1, useSystemCursor: false, delegate: nil)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        view.configureTabStops(updateStorage: true)
        view.layoutManager.layoutLines(in: view.bounds)
        return view
    }

    func testOccurrenceWrapsAndPreservesWordIntent() {
        let view = editor("id idIndex id id id")
        view.selectionManager.setSelectedRange(NSRange(location: 15, length: 0))
        view.selectNextOccurrence()
        XCTAssertEqual(view.visibleSelectionMatches().map(\.location), [0, 11, 17])
        for _ in 0..<4 { view.selectNextOccurrence() }
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [0, 11, 14, 17])
        XCTAssertTrue(view.reduceToSingleSelection())
        XCTAssertEqual(view.selectionManager.textSelections.first?.range.location, 11)
        view.selectionManager.setSelectedRange(NSRange(location: 0, length: 2))
        view.selectNextOccurrence()
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [0, 3])
    }

    func testChineseIdentifierAndReplacingAllMatches() {
        let view = editor("数量 + 数量 + 数量")
        view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
        view.selectNextOccurrence()
        view.performEdit(.selectMatches)
        let ranges = view.selectionManager.textSelections.map(\.range)
        XCTAssertEqual(ranges.map(\.location), [0, 5, 10])
        view.insertText("x")
        XCTAssertEqual(view.string, "x + x + x")
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [1, 5, 9])
        view._undoManager?.undo()
        XCTAssertEqual(view.string, "数量 + 数量 + 数量")
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range), ranges)
        view._undoManager?.redo()
        XCTAssertEqual(view.string, "x + x + x")
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [1, 5, 9])
    }

    func testAdjacentCaretsRememberColumnAcrossShortLinesAndGraphemes() {
        let view = editor("ab😃c\r\nx\r\n1234")
        view.selectionManager.setSelectedRange(NSRange(location: 4, length: 0))
        view.addAdjacentSelection(up: false)
        view.addAdjacentSelection(up: false)
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [4, 8, 13])
        XCTAssertTrue(view.reduceToSingleSelection())
        XCTAssertEqual(view.selectionManager.textSelections.first?.range.location, 13)
        view.addAdjacentSelection(up: true)
        view.addAdjacentSelection(up: true)
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [4, 8, 13])
    }

    func testTabStopsAndIndependentCursorOffsets() throws {
        let view = editor("a\nabc")
        view.selectionManager.setSelectedRanges([NSRange(location: 1, length: 0), NSRange(location: 5, length: 0)])
        view.handleSmartTab()
        XCTAssertEqual(view.string, "a   \nabc ")
        XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), [4, 9])
        view.indentStyle = .tabs(2)
        view.configureTabStops(updateStorage: true)
        let style = try XCTUnwrap(view.typingAttributes[.paragraphStyle] as? NSParagraphStyle)
        XCTAssertEqual(style.defaultTabInterval, 2 * view.spaceAdvance, accuracy: 0.01)
        view.setText("\tx\n  x")
        view.layoutManager.layoutLines(in: view.bounds)
        let tab = try XCTUnwrap(view.layoutManager.rectForOffset(1))
        let spaces = try XCTUnwrap(view.layoutManager.rectForOffset(5))
        XCTAssertEqual(tab.minX, spaces.minX, accuracy: 0.5)
    }

    func testGutterSelectsWholeLogicalLinesInEitherDirection() {
        let view = editor("a\r\n中文\r\n😃")
        let gutter = EditorGutterView()
        gutter.textView = view
        gutter.selectLines(from: 1, through: 0)
        XCTAssertEqual(view.selectionManager.textSelections.first?.range, NSRange(location: 0, length: 7))
        gutter.selectLines(from: 1, through: 2)
        XCTAssertEqual(view.selectionManager.textSelections.first?.range, NSRange(location: 3, length: 6))
        gutter.selectLines(from: 2, through: 2)
        XCTAssertEqual(view.selectionManager.textSelections.first?.range, NSRange(location: 7, length: 2))
    }

    func testOptionClickAndGutterMouseSelection() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let ws = WorkspaceState(initialURL: nil, userDefaults: defaults, restoreLastProjectIfNil: false)
        let container = HighPerformanceEditorContainerView(workspace: ws)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = container
        defer {
            container.teardown()
            window.contentView = nil
            ws.teardownResources()
            defaults.removePersistentDomain(forName: suite)
        }
        let view = container.textView
        let gutter = container.gutterView
        container.layoutSubtreeIfNeeded()
        view.setText("abc\ndef\nghi\n")
        view.updateFrameIfNeeded()
        view.layoutManager.layoutLines(in: view.bounds)
        view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
        func mouse(_ type: NSEvent.EventType, at offset: Int, gutterX: CGFloat? = nil,
                   flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let rect = try XCTUnwrap(view.layoutManager.rectForOffset(offset))
            var pt = view.convert(NSPoint(x: rect.minX + 0.1, y: rect.midY), to: nil)
            if let gutterX { pt.x = gutter.convert(NSPoint(x: gutterX, y: 0), to: nil).x }
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: pt, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        for expected in [[1, 5], [1]] {
            view.mouseDown(with: try mouse(.leftMouseDown, at: 5, flags: .option))
            view.mouseUp(with: try mouse(.leftMouseUp, at: 5, flags: .option))
            XCTAssertEqual(view.selectionManager.textSelections.map(\.range.location), expected)
        }
        gutter.mouseDown(with: try mouse(.leftMouseDown, at: 4, gutterX: 24))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 4, length: 4))
        gutter.mouseDragged(with: try mouse(.leftMouseDragged, at: 8, gutterX: 24))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 4, length: 8))
        gutter.mouseUp(with: try mouse(.leftMouseUp, at: 8, gutterX: 24))
        gutter.mouseDown(with: try mouse(.leftMouseDown, at: 0, gutterX: 24, flags: .shift))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 8))
        var folded: Int?
        gutter.foldableLineStarts = [2]
        gutter.onToggleFoldLine = { folded = $0 }
        gutter.mouseDown(with: try mouse(.leftMouseDown, at: 8, gutterX: gutter.bounds.width - 12))
        XCTAssertEqual(folded, 2)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 8))
    }

    func testTabSwitchRestoresSelectionAndScrollPosition() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let ws = WorkspaceState(initialURL: nil, userDefaults: defaults, restoreLastProjectIfNil: false)
        let container = HighPerformanceEditorContainerView(workspace: ws)
        defer {
            container.teardown()
            ws.teardownResources()
            defaults.removePersistentDomain(forName: suite)
        }
        container.frame = NSRect(x: 0, y: 0, width: 350, height: 240)
        container.layoutSubtreeIfNeeded()
        let content = String(repeating: "abc def\n", count: 100)
        let a = EditorTab(id: UUID(), url: nil, title: "a", content: content, savedContent: content, language: .swift)
        let b = EditorTab(id: UUID(), url: nil, title: "b", content: content, savedContent: content, language: .swift, indentStyle: .tabs(2))
        container.syncWithTab(a)
        let selected = NSRange(location: 84, length: 3)
        container.textView.selectionManager.setSelectedRange(selected)
        container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        container.syncWithTab(b)
        let style = container.textView.textStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.defaultTabInterval ?? 0, container.textView.spaceAdvance * 2, accuracy: 0.01)
        XCTAssertEqual(container.textView.selectedRange(), NSRange(location: 0, length: 0))
        container.syncWithTab(a)
        XCTAssertEqual(container.textView.selectedRange(), selected)
        XCTAssertEqual(container.scrollView.contentView.bounds.minY, 120, accuracy: 1)
    }

    func testBackspaceUsesIndentStopsOnlyInLeadingWhitespace() {
        let view = editor("      code  ")
        view.selectionManager.setSelectedRange(NSRange(location: 12, length: 0))
        view.deleteBackward(nil)
        XCTAssertEqual(view.string, "      code ")
        view.selectionManager.setSelectedRange(NSRange(location: 6, length: 0))
        view.deleteBackward(nil)
        XCTAssertEqual(view.string, ThemeManager.shared.editing.smartIndent ? "    code " : "     code ")
    }

    func testGuideHighlightStopsAtSiblingScopes() {
        let depths = [0, 1, 2, 2, 1, 2, 2, 0]
        XCTAssertEqual(IndentGuideView.activeScope(depths: depths, at: 1)?.rows, 2..<4)
        XCTAssertEqual(IndentGuideView.activeScope(depths: depths, at: 6)?.rows, 5..<7)
        XCTAssertEqual(IndentGuideView.activeScope(depths: depths, at: 0)?.rows, 1..<7)
        XCTAssertNil(IndentGuideView.activeScope(depths: depths, at: 7))
    }
}
