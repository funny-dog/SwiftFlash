import AppKit
@preconcurrency import CodeEditTextView

// MARK: - FlashTextView (Enhanced CodeEditTextView)

@MainActor
final class FlashTextView: TextView {
    var currentLanguage: CodeLanguage = .swift
    var customLineCommentPrefix: String?
    var indentStyle: IndentStyle = .spaces(4)
    var shouldSuppressCursorRects: (() -> Bool)?

    /// Extra context-menu entries (AI actions) supplied by the host editor view.
    struct ContextMenuEntry {
        let title: String
        let action: () -> Void
    }
    var extraContextMenuEntries: (() -> [ContextMenuEntry])?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        let entries = extraContextMenuEntries?() ?? []
        if !entries.isEmpty {
            menu.addItem(.separator())
            for entry in entries {
                let item = NSMenuItem(title: entry.title, action: #selector(runContextMenuEntry(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.action
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func runContextMenuEntry(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    override func resetCursorRects() {
        if shouldSuppressCursorRects?() == true {
            discardCursorRects()
            return
        }
        super.resetCursorRects()
    }

    private let autoPairs: [Character: Character] = [
        "(": ")",
        "[": "]",
        "{": "}",
        "\"": "\"",
        "'": "'"
    ]
    private let closingPairs: Set<Character> = [")", "]", "}", "\"", "'"]

    func handleSmartTab() {
        guard isEditable else { return }
        let selections = selectionManager.textSelections.map(\.range)
        if selections.contains(where: { $0.length > 0 }) {
            indentSelectedLines(unindent: false)
        } else {
            replaceCharacters(in: selections, with: indentStyle.indentUnit)
        }
    }

    /// Returns the UTF-16 length of a trailing line break (`\r\n` = 2, `\n` or `\r` = 1, none = 0).
    /// Avoids Swift's `Character`-based `hasSuffix("\n")` trap where `"\r\n"` is a single grapheme cluster.
    static func trailingNewlineUTF16Length(of text: String) -> Int {
        let ns = text as NSString
        let len = ns.length
        guard len > 0 else { return 0 }
        let last = ns.character(at: len - 1)
        if last == 0x000A {
            if len >= 2 && ns.character(at: len - 2) == 0x000D {
                return 2
            }
            return 1
        }
        if last == 0x000D {
            return 1
        }
        return 0
    }

    private func preferredLineEnding() -> String {
        let detected = layoutManager?.detectedLineEnding.rawValue ?? "\n"
        return detected.isEmpty ? "\n" : detected
    }

    func handleSmartBacktab() {
        guard isEditable else { return }
        let selections = selectionManager.textSelections.map(\.range)
        guard !selections.isEmpty else { return }
        if selections.count == 1, let range = selections.first {
            indentLines(in: range, unindent: true)
            return
        }
        indentSelectedLines(unindent: true)
    }

    func handleSmartNewline() -> Bool {
        guard isEditable,
              selectionManager.textSelections.count == 1,
              let sel = selectionManager.textSelections.first?.range else {
            return false
        }

        if !ThemeManager.shared.editing.smartIndent {
            replaceCharacters(in: sel, with: preferredLineEnding())
            return true
        }
        let nsString = textStorage.string as NSString
        let lineRange = nsString.lineRange(for: NSRange(location: sel.location, length: 0))
        let linePrefixRange = NSRange(location: lineRange.location, length: max(0, sel.location - lineRange.location))
        let lineBeforeCursor = nsString.substring(with: linePrefixRange)
        let sep = preferredLineEnding()
        let sepLen = (sep as NSString).length

        var indent = ""
        for ch in lineBeforeCursor {
            if ch == " " || ch == "\t" {
                indent.append(ch)
            } else {
                break
            }
        }

        let trimmedBefore = lineBeforeCursor.trimmingCharacters(in: .whitespaces)
        let shouldIncreaseIndent = trimmedBefore.hasSuffix("{")
            || trimmedBefore.hasSuffix("(")
            || trimmedBefore.hasSuffix("[")
            || (trimmedBefore.hasSuffix(":") && currentLanguage == .python)

        let selEnd = sel.location + sel.length
        let nextChar: String? = selEnd < nsString.length
            ? nsString.substring(with: NSRange(location: selEnd, length: 1))
            : nil
        let prevChar: String? = sel.location > 0
            ? nsString.substring(with: NSRange(location: sel.location - 1, length: 1))
            : nil

        let isBetweenBrackets = sel.length == 0 && (
            (prevChar == "{" && nextChar == "}")
            || (prevChar == "[" && nextChar == "]")
            || (prevChar == "(" && nextChar == ")")
        )

        if isBetweenBrackets {
            let innerIndent = indent + indentStyle.indentUnit
            let insertion = "\(sep)\(innerIndent)\(sep)\(indent)"
            replaceCharacters(in: sel, with: insertion, skipUpdateSelection: true)
            let newCursor = sel.location + sepLen + (innerIndent as NSString).length
            selectionManager.setSelectedRange(NSRange(location: newCursor, length: 0))
            scrollSelectionToVisible()
            return true
        }

        let newIndent = shouldIncreaseIndent ? (indent + indentStyle.indentUnit) : indent
        replaceCharacters(in: sel, with: sep + newIndent)
        return true
    }

    func handleAutoPairEvent(_ event: NSEvent) -> Bool {
        guard isEditable,
              !hasMarkedText(),
              !event.modifierFlags.contains(.command),
              !event.modifierFlags.contains(.control),
              let chars = event.characters,
              chars.count == 1,
              let ch = chars.first else {
            return false
        }
        return handleAutoPairCharacter(ch)
    }

    /// Multi-cursor-aware auto-pair handler (exposed for direct unit testing).
    func handleAutoPairCharacter(_ ch: Character) -> Bool {
        guard isEditable else { return false }
        let rawSelections = selectionManager.textSelections.map(\.range)
        guard !rawSelections.isEmpty else { return false }
        let nsString = textStorage.string as NSString

        // 1. Overtype existing closing bracket/quote if ALL cursors sit right before `ch`
        if closingPairs.contains(ch),
           rawSelections.allSatisfy({ sel in
               sel.length == 0
                   && sel.location < nsString.length
                   && nsString.substring(with: NSRange(location: sel.location, length: 1)) == String(ch)
           }) {
            let advanced = rawSelections.map { NSRange(location: $0.location + 1, length: 0) }
            selectionManager.setSelectedRanges(advanced)
            return true
        }

        // 2. Auto-close brackets and quotes in reverse selection order so earlier offsets stay valid
        guard let closing = autoPairs[ch] else { return false }

        if ch == "\"" || ch == "'" {
            let canCloseAll = rawSelections.allSatisfy { sel in
                if sel.length > 0 { return true }
                if sel.location > 0 && sel.location <= nsString.length {
                    let prev = nsString.substring(with: NSRange(location: sel.location - 1, length: 1))
                    return prev.rangeOfCharacter(from: .alphanumerics) == nil
                }
                return true
            }
            guard canCloseAll else { return false }
        }

        var updated = rawSelections
        let sortedIndices = rawSelections.indices.sorted { rawSelections[$0].location > rawSelections[$1].location }
        _undoManager?.beginUndoGrouping()
        for idx in sortedIndices {
            let sel = updated[idx]
            let currentNS = textStorage.string as NSString
            guard sel.location >= 0, sel.location + sel.length <= currentNS.length else { continue }
            if sel.length > 0 {
                let selectedText = currentNS.substring(with: sel)
                let wrapped = "\(ch)\(selectedText)\(closing)"
                replaceCharacters(in: sel, with: wrapped, skipUpdateSelection: true)
                let delta = 2
                updated[idx] = NSRange(location: sel.location + 1, length: sel.length)
                for otherIdx in updated.indices where otherIdx != idx && updated[otherIdx].location > sel.location {
                    updated[otherIdx] = NSRange(location: updated[otherIdx].location + delta, length: updated[otherIdx].length)
                }
            } else {
                replaceCharacters(in: sel, with: "\(ch)\(closing)", skipUpdateSelection: true)
                let delta = 2
                updated[idx] = NSRange(location: sel.location + 1, length: 0)
                for otherIdx in updated.indices where otherIdx != idx && updated[otherIdx].location > sel.location {
                    updated[otherIdx] = NSRange(location: updated[otherIdx].location + delta, length: updated[otherIdx].length)
                }
            }
        }
        _undoManager?.endUndoGrouping()
        selectionManager.setSelectedRanges(updated)
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        if isEditable,
           !hasMarkedText(),
           selectionManager.textSelections.count == 1,
           let sel = selectionManager.textSelections.first?.range,
           sel.length == 0,
           sel.location > 0,
           sel.location < textStorage.length {
            let nsString = textStorage.string as NSString
            let prev = nsString.substring(with: NSRange(location: sel.location - 1, length: 1))
            let next = nsString.substring(with: NSRange(location: sel.location, length: 1))
            if let prevCh = prev.first, let expected = autoPairs[prevCh], String(expected) == next {
                replaceCharacters(in: NSRange(location: sel.location - 1, length: 2), with: "")
                return
            }
        }
        super.deleteBackward(sender)
    }

    /// Collects merged, sorted non-overlapping line-aligned ranges covering all active selections.
    private func mergedLineBlocks(for selections: [NSRange], in nsString: NSString) -> [NSRange] {
        guard !selections.isEmpty else { return [] }
        let sorted = selections
            .map { r -> NSRange in
                let loc = max(0, min(r.location, nsString.length))
                let len = min(r.length, max(0, nsString.length - loc))
                return nsString.lineRange(for: NSRange(location: loc, length: len))
            }
            .sorted { $0.location < $1.location }

        var merged: [NSRange] = []
        for block in sorted {
            if let last = merged.last, block.location <= last.location + last.length {
                let end = max(last.location + last.length, block.location + block.length)
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(block)
            }
        }
        return merged
    }

    func indentSelectedLines(unindent: Bool) {
        guard isEditable else { return }
        let rawSelections = selectionManager.textSelections.map(\.range)
        guard !rawSelections.isEmpty else { return }
        if rawSelections.count == 1 {
            indentLines(in: rawSelections[0], unindent: unindent)
            return
        }

        let nsString = textStorage.string as NSString
        let blocks = mergedLineBlocks(for: rawSelections, in: nsString)
        var updatedSelections = rawSelections
        let indentWidth = indentStyle.tabWidth
        let indentSpaces = String(repeating: " ", count: indentWidth)
        let indentUnit = indentStyle.indentUnit
        let indentUnitLen = (indentUnit as NSString).length

        _undoManager?.beginUndoGrouping()
        for blockRange in blocks.reversed() {
            let curNS = textStorage.string as NSString
            guard blockRange.location + blockRange.length <= curNS.length else { continue }
            let block = curNS.substring(with: blockRange)
            let trailingLen = Self.trailingNewlineUTF16Length(of: block)
            let lineEnding: String = if block.contains("\r\n") {
                "\r\n"
            } else if trailingLen > 0 {
                (block as NSString).substring(from: (block as NSString).length - trailingLen)
            } else {
                preferredLineEnding()
            }
            let lines = block.components(separatedBy: lineEnding)
            let hadTrailingNewline = trailingLen > 0

            var newLines: [String] = []
            var firstLineDelta = 0
            for (idx, line) in lines.enumerated() {
                if idx == lines.count - 1 && line.isEmpty && hadTrailingNewline {
                    newLines.append("")
                    continue
                }
                if unindent {
                    let removed: Int
                    if line.hasPrefix(indentSpaces) {
                        removed = indentWidth
                        newLines.append(String(line.dropFirst(indentWidth)))
                    } else if line.hasPrefix("\t") {
                        removed = 1
                        newLines.append(String(line.dropFirst(1)))
                    } else {
                        let leadingSpaces = line.prefix(while: { $0 == " " }).count
                        removed = min(leadingSpaces, indentWidth)
                        newLines.append(String(line.dropFirst(removed)))
                    }
                    if idx == 0 { firstLineDelta = -removed }
                } else {
                    newLines.append(indentUnit + line)
                    if idx == 0 { firstLineDelta = indentUnitLen }
                }
            }

            let replacement = newLines.joined(separator: lineEnding)
            let totalDelta = (replacement as NSString).length - blockRange.length
            replaceCharacters(in: blockRange, with: replacement, skipUpdateSelection: true)

            for sIdx in updatedSelections.indices {
                let s = updatedSelections[sIdx]
                if s.location >= blockRange.location + blockRange.length {
                    updatedSelections[sIdx] = NSRange(location: s.location + totalDelta, length: s.length)
                } else if s.location >= blockRange.location {
                    if s.length == 0 {
                        let shifted = max(blockRange.location, s.location + firstLineDelta)
                        updatedSelections[sIdx] = NSRange(location: shifted, length: 0)
                    } else {
                        updatedSelections[sIdx] = NSRange(location: blockRange.location, length: (replacement as NSString).length)
                    }
                }
            }
        }
        _undoManager?.endUndoGrouping()

        let maxLen = textStorage.length
        let clamped = updatedSelections.map { r -> NSRange in
            let loc = max(0, min(r.location, maxLen))
            let len = min(r.length, max(0, maxLen - loc))
            return NSRange(location: loc, length: len)
        }
        selectionManager.setSelectedRanges(clamped)
    }

    func indentLines(in range: NSRange, unindent: Bool) {
        let nsString = textStorage.string as NSString
        let fullLinesRange = nsString.lineRange(for: range)
        let block = nsString.substring(with: fullLinesRange)
        let trailingLen = Self.trailingNewlineUTF16Length(of: block)
        let lineEnding: String = if block.contains("\r\n") {
            "\r\n"
        } else if trailingLen > 0 {
            (block as NSString).substring(from: (block as NSString).length - trailingLen)
        } else {
            preferredLineEnding()
        }
        let lines = block.components(separatedBy: lineEnding)
        let hadTrailingNewline = trailingLen > 0

        let indentWidth = indentStyle.tabWidth
        let indentSpaces = String(repeating: " ", count: indentWidth)
        let indentUnit = indentStyle.indentUnit

        var newLines: [String] = []
        var firstLineDelta = 0
        for (idx, line) in lines.enumerated() {
            if idx == lines.count - 1 && line.isEmpty && hadTrailingNewline {
                newLines.append("")
                continue
            }
            if unindent {
                let removed: Int
                if line.hasPrefix(indentSpaces) {
                    removed = indentWidth
                    newLines.append(String(line.dropFirst(indentWidth)))
                } else if line.hasPrefix("\t") {
                    removed = 1
                    newLines.append(String(line.dropFirst(1)))
                } else {
                    let leadingSpaces = line.prefix(while: { $0 == " " }).count
                    removed = min(leadingSpaces, indentWidth)
                    newLines.append(String(line.dropFirst(removed)))
                }
                if idx == 0 { firstLineDelta = -removed }
            } else {
                newLines.append(indentUnit + line)
                if idx == 0 { firstLineDelta = (indentUnit as NSString).length }
            }
        }

        let replacement = newLines.joined(separator: lineEnding)
        replaceCharacters(in: fullLinesRange, with: replacement, skipUpdateSelection: true)

        if range.length == 0 {
            let newCursor = max(fullLinesRange.location, min(range.location + firstLineDelta, textStorage.length))
            selectionManager.setSelectedRange(NSRange(location: newCursor, length: 0))
        } else {
            let updatedRange = NSRange(location: fullLinesRange.location, length: (replacement as NSString).length)
            selectionManager.setSelectedRange(updatedRange)
        }
    }

    func toggleComment() {
        guard isEditable else { return }
        let prefix = customLineCommentPrefix ?? currentLanguage.lineCommentPrefix ?? "//"
        let isHTMLBlockComment = (currentLanguage == .html || prefix == "<!--")
        let blockSuffix = isHTMLBlockComment ? "-->" : nil
        let nsString = textStorage.string as NSString
        let rawSelections = selectionManager.textSelections.map(\.range)
        guard !rawSelections.isEmpty else { return }

        let blocks = mergedLineBlocks(for: rawSelections, in: nsString)
        guard !blocks.isEmpty else { return }

        // Determine unified comment/uncomment mode across all selected blocks
        var allNonEmptyLines: [String] = []
        for blockRange in blocks {
            let block = nsString.substring(with: blockRange)
            let trailingLen = Self.trailingNewlineUTF16Length(of: block)
            let lineEnding: String = if block.contains("\r\n") {
                "\r\n"
            } else if trailingLen > 0 {
                (block as NSString).substring(from: (block as NSString).length - trailingLen)
            } else {
                preferredLineEnding()
            }
            let lines = block.components(separatedBy: lineEnding)
            let hadTrailingNewline = trailingLen > 0
            for (idx, line) in lines.enumerated() {
                if !(idx == lines.count - 1 && line.isEmpty && hadTrailingNewline) &&
                   !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    allNonEmptyLines.append(line)
                }
            }
        }

        let allCommented = !allNonEmptyLines.isEmpty && allNonEmptyLines.allSatisfy { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let suffix = blockSuffix {
                return trimmed.hasPrefix(prefix) && trimmed.hasSuffix(suffix)
            }
            return trimmed.hasPrefix(prefix)
        }

        var updatedSelections = rawSelections
        _undoManager?.beginUndoGrouping()
        for linesRange in blocks.reversed() {
            let curNS = textStorage.string as NSString
            guard linesRange.location + linesRange.length <= curNS.length else { continue }
            let block = curNS.substring(with: linesRange)
            let trailingLen = Self.trailingNewlineUTF16Length(of: block)
            let lineEnding: String = if block.contains("\r\n") {
                "\r\n"
            } else if trailingLen > 0 {
                (block as NSString).substring(from: (block as NSString).length - trailingLen)
            } else {
                preferredLineEnding()
            }
            let lines = block.components(separatedBy: lineEnding)
            let hadTrailingNewline = trailingLen > 0

            var updated: [String] = []
            var firstLineDelta = 0
            for (idx, line) in lines.enumerated() {
                if idx == lines.count - 1 && line.isEmpty && hadTrailingNewline {
                    updated.append("")
                    continue
                }
                if allCommented {
                    let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    let rest = String(line.dropFirst(indent.count))
                    if let suffix = blockSuffix {
                        var inner = rest
                        var removedPrefixLen = 0
                        if inner.hasPrefix(prefix + " ") {
                            inner.removeFirst(prefix.count + 1)
                            removedPrefixLen = prefix.count + 1
                        } else if inner.hasPrefix(prefix) {
                            inner.removeFirst(prefix.count)
                            removedPrefixLen = prefix.count
                        }
                        let trailingWS = String(inner.reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed())
                        var body = String(inner.dropLast(trailingWS.count))
                        if body.hasSuffix(" " + suffix) {
                            body.removeLast(suffix.count + 1)
                        } else if body.hasSuffix(suffix) {
                            body.removeLast(suffix.count)
                        }
                        updated.append("\(indent)\(body)\(trailingWS)")
                        if idx == 0 { firstLineDelta = -removedPrefixLen }
                    } else if rest.hasPrefix(prefix + " ") {
                        updated.append(indent + String(rest.dropFirst(prefix.count + 1)))
                        if idx == 0 { firstLineDelta = -(prefix.count + 1) }
                    } else if rest.hasPrefix(prefix) {
                        updated.append(indent + String(rest.dropFirst(prefix.count)))
                        if idx == 0 { firstLineDelta = -prefix.count }
                    } else {
                        updated.append(line)
                    }
                } else {
                    if line.trimmingCharacters(in: .whitespaces).isEmpty {
                        updated.append(line)
                    } else {
                        let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                        let rest = line.dropFirst(indent.count)
                        if let suffix = blockSuffix {
                            updated.append("\(indent)\(prefix) \(rest) \(suffix)")
                        } else {
                            updated.append("\(indent)\(prefix) \(rest)")
                        }
                        if idx == 0 { firstLineDelta = prefix.count + 1 }
                    }
                }
            }

            let replacement = updated.joined(separator: lineEnding)
            let repLen = (replacement as NSString).length
            let totalDelta = repLen - linesRange.length
            replaceCharacters(in: linesRange, with: replacement, skipUpdateSelection: true)

            for sIdx in updatedSelections.indices {
                let s = updatedSelections[sIdx]
                if s.location >= linesRange.location + linesRange.length {
                    updatedSelections[sIdx] = NSRange(location: s.location + totalDelta, length: s.length)
                } else if s.location >= linesRange.location {
                    if s.length == 0 {
                        updatedSelections[sIdx] = NSRange(location: max(linesRange.location, s.location + firstLineDelta), length: 0)
                    } else {
                        updatedSelections[sIdx] = NSRange(location: linesRange.location, length: repLen)
                    }
                }
            }
        }
        _undoManager?.endUndoGrouping()

        let maxLen = textStorage.length
        let clamped = updatedSelections.map { r -> NSRange in
            let loc = max(0, min(r.location, maxLen))
            let len = min(r.length, max(0, maxLen - loc))
            return NSRange(location: loc, length: len)
        }
        selectionManager.setSelectedRanges(clamped)
    }

    // MARK: - Line Editing & Multi-Cursor (⌘D, ⌥↑/↓, ⌥⇧↑/↓, ⌘⇧K, ⌘↵)

    func selectNextOccurrence() {
        let nsString = textStorage.string as NSString
        guard nsString.length > 0 else { return }

        let currentRanges = selectionManager.textSelections.map(\.range).sorted { $0.location < $1.location }
        guard let firstRange = currentRanges.first else { return }

        // If cursor has no selection, expand to the word under cursor.
        if currentRanges.count == 1 && firstRange.length == 0 {
            let wordRange = wordRangeAt(offset: firstRange.location, in: nsString)
            if wordRange.length > 0 {
                selectionManager.setSelectedRange(wordRange)
                scrollToRange(wordRange, center: false)
            }
            return
        }

        let needle = nsString.substring(with: firstRange)
        guard !needle.isEmpty else { return }

        let lastSelected = currentRanges.last ?? firstRange
        let searchStart = lastSelected.location + lastSelected.length
        var found = NSRange(location: NSNotFound, length: 0)

        if searchStart < nsString.length {
            let tail = NSRange(location: searchStart, length: nsString.length - searchStart)
            found = nsString.range(of: needle, options: [], range: tail)
        }
        // Wrap around to top of document if not found below.
        if found.location == NSNotFound && firstRange.location > 0 {
            let head = NSRange(location: 0, length: firstRange.location)
            found = nsString.range(of: needle, options: [], range: head)
        }

        guard found.location != NSNotFound else { return }
        if currentRanges.contains(where: { $0 == found }) {
            return
        }
        var updated = currentRanges
        updated.append(found)
        updated.sort { $0.location < $1.location }
        selectionManager.setSelectedRanges(updated)
        scrollToRange(found, center: false)
    }

    func moveSelectedLines(up: Bool) {
        guard isEditable else { return }
        let nsString = textStorage.string as NSString
        let rawSelections = selectionManager.textSelections.map(\.range)
        guard nsString.length > 0, !rawSelections.isEmpty else { return }

        let blocks = mergedLineBlocks(for: rawSelections, in: nsString)
        guard !blocks.isEmpty else { return }

        var updatedSelections = rawSelections
        if up {
            guard blocks.first!.location > 0 else { return }
            _undoManager?.beginUndoGrouping()
            for blockRange in blocks {
                let curNS = textStorage.string as NSString
                guard blockRange.location > 0, blockRange.location + blockRange.length <= curNS.length else { continue }
                let prevRange = curNS.lineRange(for: NSRange(location: blockRange.location - 1, length: 0))
                let prevText = curNS.substring(with: prevRange)
                let blockText = curNS.substring(with: blockRange)
                let combinedRange = NSRange(location: prevRange.location, length: prevRange.length + blockRange.length)

                let blockTrailingLen = Self.trailingNewlineUTF16Length(of: blockText)
                let prevTrailingLen = Self.trailingNewlineUTF16Length(of: prevText)

                let replacement: String
                if blockTrailingLen == 0 && prevTrailingLen > 0 {
                    let prevNS = prevText as NSString
                    let sep = prevNS.substring(from: prevNS.length - prevTrailingLen)
                    let trimmedPrev = prevNS.substring(to: prevNS.length - prevTrailingLen)
                    replacement = blockText + sep + trimmedPrev
                } else {
                    replacement = blockText + prevText
                }

                replaceCharacters(in: combinedRange, with: replacement, skipUpdateSelection: true)
                for sIdx in updatedSelections.indices {
                    let s = updatedSelections[sIdx]
                    if s.location >= blockRange.location && s.location <= blockRange.location + blockRange.length {
                        updatedSelections[sIdx] = NSRange(location: max(0, s.location - prevRange.length), length: s.length)
                    }
                }
            }
            _undoManager?.endUndoGrouping()
        } else {
            guard blocks.last!.location + blocks.last!.length < nsString.length else { return }
            _undoManager?.beginUndoGrouping()
            for blockRange in blocks.reversed() {
                let curNS = textStorage.string as NSString
                let blockEnd = blockRange.location + blockRange.length
                guard blockEnd < curNS.length else { continue }
                let nextRange = curNS.lineRange(for: NSRange(location: blockEnd, length: 0))
                let blockText = curNS.substring(with: blockRange)
                let nextText = curNS.substring(with: nextRange)
                let combinedRange = NSRange(location: blockRange.location, length: blockRange.length + nextRange.length)

                let nextTrailingLen = Self.trailingNewlineUTF16Length(of: nextText)
                let blockTrailingLen = Self.trailingNewlineUTF16Length(of: blockText)

                let replacement: String
                let delta: Int
                if nextTrailingLen == 0 && blockTrailingLen > 0 {
                    let blockNS = blockText as NSString
                    let sep = blockNS.substring(from: blockNS.length - blockTrailingLen)
                    let trimmedBlock = blockNS.substring(to: blockNS.length - blockTrailingLen)
                    replacement = nextText + sep + trimmedBlock
                    delta = (nextText as NSString).length + blockTrailingLen
                } else {
                    replacement = nextText + blockText
                    delta = nextRange.length
                }

                replaceCharacters(in: combinedRange, with: replacement, skipUpdateSelection: true)
                for sIdx in updatedSelections.indices {
                    let s = updatedSelections[sIdx]
                    if s.location >= blockRange.location && s.location <= blockRange.location + blockRange.length {
                        updatedSelections[sIdx] = NSRange(location: s.location + delta, length: s.length)
                    }
                }
            }
            _undoManager?.endUndoGrouping()
        }

        let maxLen = textStorage.length
        let clamped = updatedSelections.map { r -> NSRange in
            let loc = max(0, min(r.location, maxLen))
            let len = min(r.length, max(0, maxLen - loc))
            return NSRange(location: loc, length: len)
        }
        selectionManager.setSelectedRanges(clamped)
        scrollSelectionToVisible()
    }

    func duplicateSelectedLines(up: Bool) {
        guard isEditable else { return }
        let nsString = textStorage.string as NSString
        let rawSelections = selectionManager.textSelections.map(\.range)
        guard !rawSelections.isEmpty else { return }

        let blocks = mergedLineBlocks(for: rawSelections, in: nsString)
        guard !blocks.isEmpty else { return }

        var updatedSelections = rawSelections
        _undoManager?.beginUndoGrouping()
        for blockRange in blocks.reversed() {
            let curNS = textStorage.string as NSString
            guard blockRange.location + blockRange.length <= curNS.length else { continue }
            let blockText = curNS.substring(with: blockRange)
            let trailingLen = Self.trailingNewlineUTF16Length(of: blockText)
            let hasTrailingNewline = trailingLen > 0
            let sep = hasTrailingNewline
                ? (blockText as NSString).substring(from: (blockText as NSString).length - trailingLen)
                : preferredLineEnding()
            let normalizedBlock = hasTrailingNewline ? blockText : (blockText + sep)

            if up {
                let insertedLen = (normalizedBlock as NSString).length
                replaceCharacters(in: NSRange(location: blockRange.location, length: 0), with: normalizedBlock, skipUpdateSelection: true)
                for sIdx in updatedSelections.indices {
                    let s = updatedSelections[sIdx]
                    if s.location >= blockRange.location + blockRange.length {
                        updatedSelections[sIdx] = NSRange(location: s.location + insertedLen, length: s.length)
                    }
                }
            } else {
                let insertLoc = blockRange.location + blockRange.length
                let insertion = hasTrailingNewline ? blockText : (sep + blockText)
                let insertedLen = (insertion as NSString).length
                replaceCharacters(in: NSRange(location: insertLoc, length: 0), with: insertion, skipUpdateSelection: true)
                for sIdx in updatedSelections.indices {
                    let s = updatedSelections[sIdx]
                    if s.location >= blockRange.location {
                        updatedSelections[sIdx] = NSRange(location: s.location + insertedLen, length: s.length)
                    }
                }
            }
        }
        _undoManager?.endUndoGrouping()

        let maxLen = textStorage.length
        let clamped = updatedSelections.map { r -> NSRange in
            let loc = max(0, min(r.location, maxLen))
            let len = min(r.length, max(0, maxLen - loc))
            return NSRange(location: loc, length: len)
        }
        selectionManager.setSelectedRanges(clamped)
        scrollSelectionToVisible()
    }

    func deleteSelectedLines() {
        guard isEditable else { return }
        let nsString = textStorage.string as NSString
        guard nsString.length > 0, let sel = selectionManager.textSelections.first?.range else { return }

        var blockRange = nsString.lineRange(for: sel)
        // If deleting the last line that has no trailing newline, also eat the preceding line ending (\r\n, \n, or \r).
        if blockRange.location + blockRange.length == nsString.length,
           blockRange.location > 0,
           Self.trailingNewlineUTF16Length(of: nsString.substring(with: blockRange)) == 0 {
            let prevChar = nsString.character(at: blockRange.location - 1)
            if prevChar == 0x000A, blockRange.location >= 2, nsString.character(at: blockRange.location - 2) == 0x000D {
                blockRange = NSRange(location: blockRange.location - 2, length: blockRange.length + 2)
            } else if prevChar == 0x000A || prevChar == 0x000D {
                blockRange = NSRange(location: blockRange.location - 1, length: blockRange.length + 1)
            }
        }

        replaceCharacters(in: blockRange, with: "", skipUpdateSelection: true)
        let newLoc = min(blockRange.location, textStorage.length)
        selectionManager.setSelectedRange(NSRange(location: newLoc, length: 0))
        scrollSelectionToVisible()
    }

    func insertLine(above: Bool) {
        guard isEditable else { return }
        let nsString = textStorage.string as NSString
        guard let sel = selectionManager.textSelections.first?.range else { return }

        let lineRange = nsString.lineRange(for: NSRange(location: sel.location, length: 0))
        let lineText = nsString.substring(with: lineRange)
        let indent = String(lineText.prefix(while: { $0 == " " || $0 == "\t" }))
        let sep = preferredLineEnding()
        let sepLen = (sep as NSString).length

        if above {
            let insertion = indent + sep
            replaceCharacters(in: NSRange(location: lineRange.location, length: 0), with: insertion, skipUpdateSelection: true)
            let cursorLoc = lineRange.location + (indent as NSString).length
            selectionManager.setSelectedRange(NSRange(location: cursorLoc, length: 0))
        } else {
            let trailingLen = Self.trailingNewlineUTF16Length(of: lineText)
            let insertLoc = lineRange.location + lineRange.length - trailingLen
            let insertion = sep + indent
            replaceCharacters(in: NSRange(location: insertLoc, length: 0), with: insertion, skipUpdateSelection: true)
            let cursorLoc = insertLoc + sepLen + (indent as NSString).length
            selectionManager.setSelectedRange(NSRange(location: cursorLoc, length: 0))
        }
        scrollSelectionToVisible()
    }

    func wordRangeAt(offset: Int, in nsString: NSString) -> NSRange {
        let len = nsString.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        var pos = min(max(0, offset), len)
        if pos == len || !LocalCompletionProvider.isIdentifierChar(nsString.character(at: pos)) {
            if pos > 0 && LocalCompletionProvider.isIdentifierChar(nsString.character(at: pos - 1)) {
                pos -= 1
            } else {
                return NSRange(location: offset, length: 0)
            }
        }
        var start = pos
        while start > 0 && LocalCompletionProvider.isIdentifierChar(nsString.character(at: start - 1)) {
            start -= 1
        }
        var end = pos + 1
        while end < len && LocalCompletionProvider.isIdentifierChar(nsString.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: end - start)
    }
}
