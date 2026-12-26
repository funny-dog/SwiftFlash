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
        guard isSelectable, isEditable || command == .selectMatches || command == .matchingBracket,
              !hasMarkedText(), let sel = selectionManager.textSelections.first?.range else { return }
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
                isCaseSensitive: true, isRegex: false, limit: 1001, wholeWord: sel.length == 0 || continuingWordSelection)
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

    // A guide belongs to one contiguous scope. Sibling blocks at the same depth stay dim.
    static func activeScope(depths: [Int], at index: Int) -> (level: Int, rows: Range<Int>)? {
        guard depths.indices.contains(index) else { return nil }
        var start = index
        if index + 1 < depths.count, depths[index + 1] > depths[index] {
            start += 1
        }
        let level = depths[start]
        guard level > 0 else { return nil }
        var end = start + 1
        while start > 0 && depths[start - 1] >= level { start -= 1 }
        while end < depths.count && depths[end] >= level { end += 1 }
        return (level, start..<end)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let layout = editor.layoutManager else { return }
        let text = editor.textStorage.string as NSString
        let tabWidth = editor.indentStyle.tabWidth
        let visible = Array(layout.visibleLines()).filter { $0.height > 0 }
        guard let first = visible.first, let last = visible.last else { return }
        let step = editor.spaceAdvance * CGFloat(tabWidth)
        guard step > 0 else { return }

        // Include context beyond the viewport so a blank row doesn't lose its guides on scroll.
        func nearbyDepth(from index: Int, direction: Int) -> Int {
            for distance in 1...32 {
                guard let line = layout.textLineForIndex(index + distance * direction) else { break }
                let indent = Self.leadingIndentColumns(in: text, range: line.range, tabWidth: tabWidth)
                if !indent.isBlank { return indent.columns / tabWidth }
            }
            return 0
        }
        var depths = visible.map { line -> Int in
            let indent = Self.leadingIndentColumns(in: text, range: line.range, tabWidth: tabWidth)
            return indent.isBlank ? -1 : indent.columns / tabWidth
        }
        var previous = depths.first == -1 ? nearbyDepth(from: first.index, direction: -1) : 0
        var i = 0
        while i < depths.count {
            if depths[i] >= 0 {
                previous = depths[i]
                i += 1
                continue
            }
            let start = i
            while i < depths.count && depths[i] < 0 { i += 1 }
            let next = i < depths.count ? depths[i] : nearbyDepth(from: last.index, direction: 1)
            for row in start..<i { depths[row] = min(previous, next) }
        }

        let cursor = editor.selectionManager.textSelections.first?.range.location ?? 0
        let lineIndex = layout.textLineForOffset(cursor)?.index
        let active = visible.firstIndex { $0.index == lineIndex }.flatMap { Self.activeScope(depths: depths, at: $0) }
        let normalColor = ZedTheme.mutedText.withAlphaComponent(0.21)
        let activeColor = ZedTheme.gutterActiveText.withAlphaComponent(0.46)
        let scale = window?.backingScaleFactor ?? 2
        let origin = convert(NSPoint(x: editor.edgeInsets.left, y: 0), from: editor)
        for (row, line) in visible.enumerated() where depths[row] > 0 {
            let y = origin.y + line.yPos
            for level in 1...depths[row] {
                let x = ((origin.x + CGFloat(level - 1) * step) * scale).rounded() / scale
                if x > dirtyRect.maxX { break }
                if x + 1 < dirtyRect.minX { continue }
                let highlighted = active?.level == level && active?.rows.contains(row) == true
                (highlighted ? activeColor : normalColor).setFill()
                NSRect(x: x, y: y, width: 1, height: line.height).fill()
            }
        }
    }
}
