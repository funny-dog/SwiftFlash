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

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let layout = editor.layoutManager else { return }
        let text = editor.textStorage.string as NSString
        let width = editor.indentStyle.tabWidth
        ZedTheme.mutedText.withAlphaComponent(0.23).setFill()
        for line in layout.visibleLines() where line.height > 0 {
            var column = 0
            let start = line.range.location
            for i in start..<min(NSMaxRange(line.range), start + 256, text.length) {
                let ch = text.character(at: i)
                guard ch == 9 || ch == 32 else { break }
                if column % width == 0, let rect = layout.rectForOffset(i) {
                    let local = convert(rect, from: editor)
                    NSRect(x: local.minX, y: local.minY, width: 0.75, height: local.height).fill()
                }
                column += ch == 9 ? width - column % width : 1
            }
        }
    }
}
