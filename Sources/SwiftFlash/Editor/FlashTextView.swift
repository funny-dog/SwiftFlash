import AppKit
@preconcurrency import CodeEditTextView

// MARK: - FlashTextView (Enhanced CodeEditTextView)

@MainActor
final class FlashTextView: TextView {
    var currentLanguage: CodeLanguage = .swift
    var indentStyle: IndentStyle = .spaces(4)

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
        if selections.count == 1, let range = selections.first, range.length > 0 {
            indentLines(in: range, unindent: false)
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
        // Multi-cursor backtab: process deduplicated lines from bottom to top and track shifted ranges.
        let nsString = textStorage.string as NSString
        var updatedRanges = selections
        var processedLineStarts: Set<Int> = []
        let indexed = selections.enumerated().sorted { $0.element.location > $1.element.location }
        for (originalIndex, range) in indexed {
            let lineRange = nsString.lineRange(for: NSRange(location: min(range.location, textStorage.length), length: 0))
            guard !processedLineStarts.contains(lineRange.location) else { continue }
            processedLineStarts.insert(lineRange.location)
            let lineText = (textStorage.string as NSString).substring(with: lineRange)
            let removed: Int
            if lineText.hasPrefix("    ") {
                removed = 4
            } else if lineText.hasPrefix("\t") {
                removed = 1
            } else {
                removed = min(lineText.prefix(while: { $0 == " " }).count, 4)
            }
            guard removed > 0 else { continue }
            replaceCharacters(in: NSRange(location: lineRange.location, length: removed), with: "", skipUpdateSelection: true)
            for idx in updatedRanges.indices {
                let r = updatedRanges[idx]
                if r.location >= lineRange.location + removed {
                    updatedRanges[idx] = NSRange(location: r.location - removed, length: r.length)
                } else if r.location > lineRange.location {
                    updatedRanges[idx] = NSRange(location: lineRange.location, length: r.length)
                }
            }
            _ = originalIndex
        }
        let maxLen = textStorage.length
        let clamped = updatedRanges.map { r -> NSRange in
            let loc = max(0, min(r.location, maxLen))
            let len = min(r.length, max(0, maxLen - loc))
            return NSRange(location: loc, length: len)
        }
        selectionManager.setSelectedRanges(clamped)
    }

    func handleSmartNewline() -> Bool {
        guard isEditable,
              selectionManager.textSelections.count == 1,
              let sel = selectionManager.textSelections.first?.range else {
            return false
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
              let ch = chars.first,
              selectionManager.textSelections.count == 1,
              let sel = selectionManager.textSelections.first?.range else {
            return false
        }

        let nsString = textStorage.string as NSString

        // Overtype existing closing bracket/quote
        if sel.length == 0,
           closingPairs.contains(ch),
           sel.location < nsString.length {
            let nextStr = nsString.substring(with: NSRange(location: sel.location, length: 1))
            if nextStr == String(ch) {
                selectionManager.setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                return true
            }
        }

        // Auto-close brackets and quotes
        if let closing = autoPairs[ch] {
            if sel.length > 0 {
                let selectedText = nsString.substring(with: sel)
                let wrapped = "\(ch)\(selectedText)\(closing)"
                replaceCharacters(in: sel, with: wrapped, skipUpdateSelection: true)
                selectionManager.setSelectedRange(NSRange(location: sel.location + 1, length: sel.length))
                return true
            } else {
                let shouldAutoClose: Bool
                if ch == "\"" || ch == "'" {
                    if sel.location > 0 {
                        let prev = nsString.substring(with: NSRange(location: sel.location - 1, length: 1))
                        shouldAutoClose = prev.rangeOfCharacter(from: .alphanumerics) == nil
                    } else {
                        shouldAutoClose = true
                    }
                } else {
                    shouldAutoClose = true
                }

                if shouldAutoClose {
                    replaceCharacters(in: sel, with: "\(ch)\(closing)", skipUpdateSelection: true)
                    selectionManager.setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                    return true
                }
            }
        }

        return false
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
        let prefix = currentLanguage.lineCommentPrefix ?? "//"
        let isHTMLBlockComment = (currentLanguage == .html || prefix == "<!--")
        let blockSuffix = isHTMLBlockComment ? "-->" : nil
        let nsString = textStorage.string as NSString
        let sel = selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        let linesRange = nsString.lineRange(for: sel)
        let block = nsString.substring(with: linesRange)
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

        let nonEmptyLines = lines.enumerated().filter { idx, line in
            !(idx == lines.count - 1 && line.isEmpty && hadTrailingNewline) &&
            !line.trimmingCharacters(in: .whitespaces).isEmpty
        }

        let allCommented = !nonEmptyLines.isEmpty && nonEmptyLines.allSatisfy { _, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let suffix = blockSuffix {
                return trimmed.hasPrefix(prefix) && trimmed.hasSuffix(suffix)
            }
            return trimmed.hasPrefix(prefix)
        }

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
        replaceCharacters(in: linesRange, with: replacement, skipUpdateSelection: true)
        if sel.length == 0 {
            let newCursor = max(linesRange.location, min(sel.location + firstLineDelta, textStorage.length))
            selectionManager.setSelectedRange(NSRange(location: newCursor, length: 0))
        } else {
            let updatedRange = NSRange(location: linesRange.location, length: (replacement as NSString).length)
            selectionManager.setSelectedRange(updatedRange)
        }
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
        guard nsString.length > 0, let sel = selectionManager.textSelections.first?.range else { return }

        let blockRange = nsString.lineRange(for: sel)
        if up {
            guard blockRange.location > 0 else { return }
            let prevRange = nsString.lineRange(for: NSRange(location: blockRange.location - 1, length: 0))
            let prevText = nsString.substring(with: prevRange)
            let blockText = nsString.substring(with: blockRange)
            let combinedRange = NSRange(location: prevRange.location, length: prevRange.length + blockRange.length)

            let blockTrailingLen = Self.trailingNewlineUTF16Length(of: blockText)
            let prevTrailingLen = Self.trailingNewlineUTF16Length(of: prevText)

            let replacement: String
            let newSelLocation: Int
            if blockTrailingLen == 0 && prevTrailingLen > 0 {
                let prevNS = prevText as NSString
                let sep = prevNS.substring(from: prevNS.length - prevTrailingLen)
                let trimmedPrev = prevNS.substring(to: prevNS.length - prevTrailingLen)
                replacement = blockText + sep + trimmedPrev
                newSelLocation = sel.location - prevRange.length
            } else {
                replacement = blockText + prevText
                newSelLocation = sel.location - prevRange.length
            }

            replaceCharacters(in: combinedRange, with: replacement, skipUpdateSelection: true)
            let clampedLoc = max(0, min(newSelLocation, textStorage.length))
            let clampedLen = min(sel.length, max(0, textStorage.length - clampedLoc))
            selectionManager.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
            scrollSelectionToVisible()
        } else {
            let blockEnd = blockRange.location + blockRange.length
            guard blockEnd < nsString.length else { return }
            let nextRange = nsString.lineRange(for: NSRange(location: blockEnd, length: 0))
            let blockText = nsString.substring(with: blockRange)
            let nextText = nsString.substring(with: nextRange)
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
            let clampedLoc = max(0, min(sel.location + delta, textStorage.length))
            let clampedLen = min(sel.length, max(0, textStorage.length - clampedLoc))
            selectionManager.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
            scrollSelectionToVisible()
        }
    }

    func duplicateSelectedLines(up: Bool) {
        guard isEditable else { return }
        let nsString = textStorage.string as NSString
        guard let sel = selectionManager.textSelections.first?.range else { return }

        let blockRange = nsString.lineRange(for: sel)
        let blockText = nsString.substring(with: blockRange)
        let trailingLen = Self.trailingNewlineUTF16Length(of: blockText)
        let hasTrailingNewline = trailingLen > 0
        let sep = hasTrailingNewline
            ? (blockText as NSString).substring(from: (blockText as NSString).length - trailingLen)
            : preferredLineEnding()
        let normalizedBlock = hasTrailingNewline ? blockText : (blockText + sep)

        if up {
            replaceCharacters(in: NSRange(location: blockRange.location, length: 0), with: normalizedBlock, skipUpdateSelection: true)
            selectionManager.setSelectedRange(sel)
        } else {
            let insertLoc = blockRange.location + blockRange.length
            let insertion = hasTrailingNewline ? blockText : (sep + blockText)
            let delta = hasTrailingNewline ? blockRange.length : ((blockText as NSString).length + (sep as NSString).length)
            replaceCharacters(in: NSRange(location: insertLoc, length: 0), with: insertion, skipUpdateSelection: true)
            let newLoc = min(sel.location + delta, textStorage.length)
            let newLen = min(sel.length, max(0, textStorage.length - newLoc))
            selectionManager.setSelectedRange(NSRange(location: newLoc, length: newLen))
        }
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

    private func wordRangeAt(offset: Int, in nsString: NSString) -> NSRange {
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
