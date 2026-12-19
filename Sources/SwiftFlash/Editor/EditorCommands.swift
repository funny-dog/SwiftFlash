import AppKit
@preconcurrency import CodeEditTextView

enum EditorCommand: String, CaseIterable {
    case selectMatches, matchingBracket, uppercase, lowercase, ascending, descending
    case uniqueLines, trimLines, removeBlank, spacesToTabs, tabsToSpaces

    var key: String { "edit." + rawValue }

    func transformed(_ text: String, width: Int) -> String {
        if self == .uppercase { return text.uppercased() }
        if self == .lowercase { return text.lowercased() }
        let sep = LineEnding.detect(in: text).rawValue
        let ends = text.hasSuffix(sep)
        var lines = text.components(separatedBy: sep)
        if ends { lines.removeLast() }
        switch self {
        case .ascending: lines.sort()
        case .descending: lines.sort(by: >)
        case .uniqueLines:
            var seen = Set<String>()
            lines = lines.filter { seen.insert($0).inserted }
        case .removeBlank: lines.removeAll { $0.allSatisfy(\.isWhitespace) }
        case .trimLines:
            lines = lines.map { $0.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression) }
        case .spacesToTabs, .tabsToSpaces:
            lines = lines.map { line in
                let prefix = line.prefix { $0 == " " || $0 == "\t" }
                let n = prefix.reduce(0) { $1 == "\t" ? $0 + width - $0 % width : $0 + 1 }
                let indent = self == .tabsToSpaces ? String(repeating: " ", count: n)
                    : String(repeating: "\t", count: n / width) + String(repeating: " ", count: n % width)
                return indent + line.dropFirst(prefix.count)
            }
        default: return text
        }
        return lines.joined(separator: sep) + (ends && !lines.isEmpty ? sep : "")
    }
}

extension FlashTextView {
    func performEdit(_ command: EditorCommand) {
        guard isEditable, !hasMarkedText(), let sel = selectionManager.textSelections.first?.range else { return }
        let ns = textStorage.string as NSString
        if command == .matchingBracket {
            guard let (a,b) = BracketMatcher.matchingPair(in: ns, cursorOffset: sel.location) else { return }
            let target = NSLocationInRange(max(0, sel.location - 1), a) || a.location == sel.location ? b : a
            selectionManager.setSelectedRange(NSRange(location: target.location + 1, length: 0))
            scrollSelectionToVisible()
            return
        }
        let word = command == .selectMatches || command == .uppercase || command == .lowercase
        let range = word ? (sel.length > 0 ? sel : wordRangeAt(offset: sel.location, in: ns))
            : (sel.length > 0 ? ns.lineRange(for: sel) : NSRange(location: 0, length: ns.length))
        guard range.length > 0, NSMaxRange(range) <= ns.length else { return }
        let source = ns.substring(with: range)
        if command == .selectMatches {
            let matches = EditorFindEngine.findMatches(in: textStorage.string, query: source,
                isCaseSensitive: true, isRegex: false, limit: 1001, wholeWord: sel.length == 0)
            guard !matches.isEmpty, matches.count <= 1000 else { NSSound.beep(); return }
            selectionManager.setSelectedRanges(matches)
            return
        }
        let output = command.transformed(source, width: indentStyle.tabWidth)
        guard output != source else { return }
        _undoManager?.beginUndoGrouping()
        replaceCharacters(in: range, with: output)
        _undoManager?.endUndoGrouping()
        let next = sel.length == 0 && !word
            ? NSRange(location: min(sel.location, textStorage.length), length: 0)
            : NSRange(location: range.location, length: output.utf16.count)
        selectionManager.setSelectedRange(next)
    }
}

final class IndentGuideView: NSView {
    weak var editor: FlashTextView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func leadingIndentColumns(in text: NSString, range: NSRange, tabWidth: Int) -> (columns: Int, isBlank: Bool) {
        let end = min(NSMaxRange(range), range.location + 256, text.length)
        var col = 0
        for i in range.location..<end {
            let ch = text.character(at: i)
            if ch == 32 {
                col += 1
            } else if ch == 9 {
                col += tabWidth - (col % tabWidth)
            } else if ch == 10 || ch == 13 {
                return (0, true)
            } else {
                return (col, false)
            }
        }
        return (0, true)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let layout = editor.layoutManager else { return }
        let text = editor.textStorage.string as NSString
        let tabWidth = max(1, editor.indentStyle.tabWidth)
        let visible = Array(layout.visibleLines()).filter { $0.height > 0 }
        guard !visible.isEmpty else { return }

        // Measure single space advance using the active editor font so blank-line guides align cleanly.
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: editor.font]).width
        guard spaceWidth > 0 else { return }

        var indents = visible.map { Self.leadingIndentColumns(in: text, range: $0.range, tabWidth: tabWidth) }
        // Fill blank-line indent levels from the nearest surrounding non-blank visible lines.
        var prevCols = 0
        var nextCols = Array(repeating: 0, count: indents.count)
        var runningNext = 0
        for idx in indents.indices.reversed() {
            if indents[idx].isBlank {
                nextCols[idx] = runningNext
            } else {
                runningNext = indents[idx].columns
                nextCols[idx] = runningNext
            }
        }
        for idx in indents.indices {
            if indents[idx].isBlank {
                indents[idx].columns = min(prevCols, nextCols[idx])
            } else {
                prevCols = indents[idx].columns
            }
        }

        // Compute origin X aligned with `edgeInsets.left` in this view's coordinates.
        let originX = convert(NSPoint(x: editor.edgeInsets.left, y: 0), from: editor).x
        let cursorOffset = editor.selectionManager.textSelections.first?.range.location ?? -1
        let activeLineID = cursorOffset >= 0 ? layout.textLineForOffset(cursorOffset)?.data.id : nil
        var activeGuideColumn: Int?
        if let activeLineID, let activeIdx = visible.firstIndex(where: { $0.data.id == activeLineID }) {
            let cols = indents[activeIdx].columns
            if cols >= tabWidth {
                activeGuideColumn = ((cols - 1) / tabWidth) * tabWidth
            }
        }

        let normalColor = ZedTheme.mutedText.withAlphaComponent(0.22)
        let activeColor = ZedTheme.mutedText.withAlphaComponent(0.50)

        for (idx, line) in visible.enumerated() {
            let cols = indents[idx].columns
            guard cols >= tabWidth else { continue }
            let y = convert(NSPoint(x: 0, y: line.yPos), from: editor).y
            let h = line.height
            var levelCol = tabWidth
            while levelCol <= cols {
                let x = (originX + CGFloat(levelCol - tabWidth) * spaceWidth).rounded(.toNearestOrAwayFromZero)
                if activeGuideColumn == levelCol - tabWidth {
                    activeColor.setFill()
                } else {
                    normalColor.setFill()
                }
                NSRect(x: x, y: y, width: 1, height: h).fill()
                levelCol += tabWidth
            }
        }
    }
}
