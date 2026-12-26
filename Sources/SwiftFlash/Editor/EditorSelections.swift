import AppKit
@preconcurrency import CodeEditTextView

/// The text system sorts selections. Remember the last gesture until another gesture
/// replaces its selections or an edit changes their ranges.
struct EditorSelectionSequence {
    weak var first: TextSelectionManager.TextSelection?
    let ranges: [NSRange]
    let head: NSRange
    let wholeWord: Bool
    let columns: Range<Int>?
}

extension FlashTextView {
    private var currentSequence: EditorSelectionSequence? {
        guard let sequence = selectionSequence,
              sequence.first === selectionManager.textSelections.first,
              sequence.ranges == selectionManager.textSelections.map(\.range) else { return nil }
        return sequence
    }

    var spaceAdvance: CGFloat {
        (" " as NSString).size(withAttributes: [.font: font]).width
    }

    /// Keep CoreText tab positions and the indent overlay on the same grid.
    func configureTabStops(updateStorage: Bool) {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = spaceAdvance * CGFloat(indentStyle.tabWidth)
        typingAttributes[.paragraphStyle] = style
        if updateStorage, textStorage.length > 0 {
            textStorage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: textStorage.length))
            layoutManager.setNeedsLayout()
            needsDisplay = true
        }
    }

    // Work in graphemes and tab stops. NSRange offsets remain UTF-16 for AppKit.
    func logicalColumn(at offset: Int, in text: NSString) -> Int {
        let start = text.lineRange(for: NSRange(location: offset, length: 0)).location
        return text.substring(with: NSRange(location: start, length: offset - start)).reduce(0) { column, ch in
            column + (ch == "\t" ? indentStyle.tabWidth - column % indentStyle.tabWidth : 1)
        }
    }

    private func offset(for column: Int, in line: NSRange, text: NSString) -> Int {
        var current = 0
        var position = line.location
        for ch in text.substring(with: line) {
            if ch.isNewline || current >= column { break }
            let next = current + (ch == "\t" ? indentStyle.tabWidth - current % indentStyle.tabWidth : 1)
            if next > column { break }
            current = next
            position += ch.utf16.count
        }
        return position
    }

    func addAdjacentSelection(up: Bool) {
        guard isSelectable, !hasMarkedText() else { return }
        let ranges = selectionManager.textSelections.map(\.range)
        guard let edge = up ? ranges.first : ranges.last, ranges.count < 1000,
              let source = layoutManager.textLineForOffset(edge.location),
              let target = layoutManager.textLineForIndex(source.index + (up ? -1 : 1)),
              target.index != source.index else { return }
        let text = textStorage.string as NSString
        let columns: Range<Int>
        if let previous = currentSequence?.columns {
            columns = previous
        } else {
            guard layoutManager.textLineForOffset(NSMaxRange(edge))?.index == source.index else { return }
            let start = logicalColumn(at: edge.location, in: text)
            let end = edge.length == 0 ? start : logicalColumn(at: NSMaxRange(edge), in: text)
            columns = start..<max(start, end)
        }
        let start = offset(for: columns.lowerBound, in: target.range, text: text)
        let end = columns.isEmpty ? start : offset(for: columns.upperBound, in: target.range, text: text)
        let next = NSRange(location: start, length: max(0, end - start))
        guard up ? NSMaxRange(next) <= edge.location : next.location >= NSMaxRange(edge),
              !ranges.contains(next) else { return }
        extendSelections(ranges + [next], head: next, columns: columns)
    }

    func reduceToSingleSelection() -> Bool {
        let selections = selectionManager.textSelections
        guard selections.count > 1, let first = selections.first else { return false }
        let target = currentSequence?.head ?? first.range
        selectionManager.setSelectedRange(target)
        revealSelection(target)
        return true
    }

    private func revealSelection(_ range: NSRange) {
        guard let rect = layoutManager.rectForOffset(range.location), let clip = enclosingScrollView?.contentView else { return }
        let margin = min(rect.height * 2, clip.bounds.height / 5)
        var target = rect
        if range.length > 0, let end = layoutManager.rectForOffset(NSMaxRange(range)), end.minY == rect.minY {
            target = target.union(end)
        }
        target = target.insetBy(dx: -10, dy: -margin)
        if target.width > clip.bounds.width { target.size.width = clip.bounds.width }
        scrollToVisible(target)
    }

    func wordRangeAt(offset: Int, in text: NSString) -> NSRange {
        let position = min(max(offset, 0), text.length)
        func isWord(_ index: Int) -> Bool {
            guard index >= 0, index < text.length else { return false }
            let unit = text.character(at: index)
            if unit < 128 { return LocalCompletionProvider.isIdentifierChar(unit) }
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
        }
        var start = position
        while isWord(start - 1) { start -= 1 }
        var end = position
        while isWord(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    var continuingWordSelection: Bool { currentSequence?.wholeWord == true }

    private func extendSelections(_ ranges: [NSRange], head: NSRange, wholeWord: Bool = false, columns: Range<Int>? = nil) {
        selectionManager.setSelectedRanges(ranges)
        let selections = selectionManager.textSelections
        selectionSequence = EditorSelectionSequence(first: selections.first, ranges: selections.map(\.range),
                                                    head: head, wholeWord: wholeWord, columns: columns)
        revealSelection(head)
    }

    func visibleSelectionMatches() -> [NSRange] {
        let selections = selectionManager.textSelections.map(\.range)
        let text = textStorage.string as NSString
        guard let range = selections.first, (1...128).contains(range.length),
              NSMaxRange(range) <= text.length, let scope = visibleTextRange,
              scope.length <= 64_000, NSMaxRange(scope) <= text.length else { return [] }
        let query = text.substring(with: range)
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.rangeOfCharacter(from: .newlines) == nil,
              selections.allSatisfy({ $0.length == range.length && NSMaxRange($0) <= text.length &&
                  text.substring(with: $0) == query }) else { return [] }
        let selected = Set(selections)
        return EditorFindEngine.findMatches(in: textStorage.string, query: query, isCaseSensitive: true,
            isRegex: false, limit: 100 + selected.count, wholeWord: continuingWordSelection,
            scope: scope).filter { !selected.contains($0) }.prefix(100).map { $0 }
    }

    func selectNextOccurrence() {
        guard isSelectable, !hasMarkedText() else { return }
        let text = textStorage.string as NSString
        let selections = selectionManager.textSelections
        let ranges = selections.map(\.range)
        guard let first = ranges.first, ranges.count < 1000 else { return }
        if ranges.count == 1, first.length == 0 {
            let word = wordRangeAt(offset: first.location, in: text)
            if word.length > 0 { extendSelections([word], head: word, wholeWord: true) }
            return
        }
        guard first.length > 0, NSMaxRange(first) <= text.length else { return }
        let query = text.substring(with: first)
        let sequence = currentSequence
        let wholeWord = sequence?.wholeWord == true
        let head = sequence?.head ?? ranges.last ?? first
        // Search only the unselected gaps, starting after the most recently added match.
        // SelectionManager sorts ranges, so its last range isn't necessarily the newest one.
        guard let regex = try? WorkspaceSearchEngine.buildRegex(query: query, options: .init(
            caseSensitive: true, wholeWord: wholeWord, useRegex: false)) else { return }
        var gaps: [NSRange] = []
        var start = 0
        for range in ranges {
            if range.location > start { gaps.append(NSRange(location: start, length: range.location - start)) }
            start = max(start, NSMaxRange(range))
        }
        if start < text.length { gaps.append(NSRange(location: start, length: text.length - start)) }
        let split = gaps.firstIndex { $0.location >= NSMaxRange(head) } ?? gaps.count
        for gap in gaps[split...] + gaps[..<split] where gap.length >= first.length {
            if let match = regex.firstMatch(in: textStorage.string, options: [.withTransparentBounds], range: gap) {
                extendSelections(ranges + [match.range], head: match.range, wholeWord: wholeWord)
                return
            }
        }
    }
}
