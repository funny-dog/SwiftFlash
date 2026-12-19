import Foundation

// MARK: - Declarative LSP Snippet Parser & Session

struct ParsedSnippetTabstop: Equatable, Sendable {
    let index: Int
    /// Ranges inside `expandedText` (UTF-16 offsets relative to snippet insertion start).
    var ranges: [NSRange]
    let defaultText: String
}

struct ParsedSnippet: Equatable, Sendable {
    let expandedText: String
    /// Ordered by tabstop index ascending, with `$0` (final exit stop) always last if present.
    let tabstops: [ParsedSnippetTabstop]
    /// True if any complex/unknown snippet syntax was safely degraded to plain text.
    let didDegradeUnknownSyntax: Bool
}

enum SnippetParser {
    /// Parses an LSP snippet template into expanded plain text plus UTF-16 tabstop ranges,
    /// preserving multi-line indentation and literal `$` characters.
    static func parse(_ template: String, lineIndent: String = "", lineEnding: String = "\n") -> ParsedSnippet {
        let normalizedTemplate = lineEnding == "\n"
            ? template
            : template.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: lineEnding)
        let scalars = Array(normalizedTemplate.unicodeScalars)
        var out = ""
        var i = 0
        var didDegrade = false
        var defaultsByIndex: [Int: String] = [:]
        var rangesByIndex: [Int: [NSRange]] = [:]

        func appendText(_ text: String) {
            if lineIndent.isEmpty {
                out.append(text)
                return
            }
            let pieces = text.components(separatedBy: lineEnding)
            for (pIdx, piece) in pieces.enumerated() {
                if pIdx > 0 {
                    out.append(lineEnding)
                    out.append(lineIndent)
                }
                out.append(piece)
            }
        }

        func appendRaw(_ text: String) {
            out.append(text)
        }

        func currentUTF16Offset() -> Int {
            out.utf16.count
        }

        func readDigits(from start: Int) -> (value: Int, nextIndex: Int)? {
            var idx = start
            var digits = ""
            while idx < scalars.count, scalars[idx].value >= 48, scalars[idx].value <= 57 {
                digits.unicodeScalars.append(scalars[idx])
                idx += 1
            }
            guard !digits.isEmpty, let num = Int(digits) else { return nil }
            return (num, idx)
        }

        func readUntilClosingBrace(from start: Int) -> (content: String, nextIndex: Int)? {
            var idx = start
            var depth = 1
            var content = ""
            while idx < scalars.count {
                let ch = scalars[idx]
                if ch == "\\", idx + 1 < scalars.count {
                    let next = scalars[idx + 1]
                    if next == "$" || next == "}" || next == "\\" {
                        content.unicodeScalars.append(next)
                        idx += 2
                        continue
                    }
                }
                if ch == "{" {
                    depth += 1
                    content.unicodeScalars.append(ch)
                    idx += 1
                    continue
                }
                if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return (content, idx + 1)
                    }
                    content.unicodeScalars.append(ch)
                    idx += 1
                    continue
                }
                content.unicodeScalars.append(ch)
                idx += 1
            }
            return nil
        }

        while i < scalars.count {
            let ch = scalars[i]

            // Handle escapes: \$, \}, \\
            if ch == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next == "$" || next == "}" || next == "\\" {
                    appendRaw(String(next))
                    i += 2
                    continue
                }
                appendRaw("\\")
                i += 1
                continue
            }

            // Handle newline with indentation preservation
            if ch == "\r", i + 1 < scalars.count, scalars[i + 1] == "\n" {
                appendRaw("\r\n" + lineIndent)
                i += 2
                continue
            }
            if ch == "\n" {
                appendRaw("\n" + lineIndent)
                i += 1
                continue
            }

            // Potential tabstop / placeholder starting with '$'
            if ch == "$" {
                // Case 1: Braced form ${...}
                if i + 1 < scalars.count, scalars[i + 1] == "{" {
                    if let (digits, afterDigits) = readDigits(from: i + 2) {
                        if afterDigits < scalars.count {
                            let sep = scalars[afterDigits]
                            if sep == "}" {
                                // ${1}
                                let start = currentUTF16Offset()
                                let placeholderText = defaultsByIndex[digits] ?? ""
                                if !placeholderText.isEmpty {
                                    appendText(placeholderText)
                                }
                                let end = currentUTF16Offset()
                                rangesByIndex[digits, default: []].append(NSRange(location: start, length: end - start))
                                i = afterDigits + 1
                                continue
                            } else if sep == ":" {
                                // ${1:default}
                                if let (defaultBody, nextIdx) = readUntilClosingBrace(from: afterDigits + 1) {
                                    let resolvedDefault: String
                                    if defaultBody.contains("${") || defaultBody.contains("$") {
                                        // Nested placeholder: recursively flatten default text safely.
                                        let inner = parse(defaultBody, lineIndent: "", lineEnding: lineEnding)
                                        resolvedDefault = inner.expandedText
                                        if inner.didDegradeUnknownSyntax { didDegrade = true }
                                    } else {
                                        resolvedDefault = defaultBody
                                    }
                                    if defaultsByIndex[digits] == nil {
                                        defaultsByIndex[digits] = resolvedDefault
                                    }
                                    let start = currentUTF16Offset()
                                    appendText(resolvedDefault)
                                    let end = currentUTF16Offset()
                                    rangesByIndex[digits, default: []].append(NSRange(location: start, length: end - start))
                                    i = nextIdx
                                    continue
                                } else {
                                    // Unclosed brace: preserve literally
                                    didDegrade = true
                                    appendRaw("$")
                                    i += 1
                                    continue
                                }
                            } else if sep == "|" {
                                // Choice placeholder ${1|a,b,c|}
                                if let (choiceBody, nextIdx) = readUntilClosingBrace(from: afterDigits + 1),
                                   choiceBody.hasSuffix("|") {
                                    let inner = String(choiceBody.dropLast())
                                    let firstOption = inner.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                                    if defaultsByIndex[digits] == nil {
                                        defaultsByIndex[digits] = firstOption
                                    }
                                    let start = currentUTF16Offset()
                                    appendText(firstOption)
                                    let end = currentUTF16Offset()
                                    rangesByIndex[digits, default: []].append(NSRange(location: start, length: end - start))
                                    i = nextIdx
                                    continue
                                } else {
                                    didDegrade = true
                                    appendRaw("$")
                                    i += 1
                                    continue
                                }
                            } else if sep == "/" {
                                // Regex transform ${1/pat/rep/flags}: safely degrade by keeping raw literal or empty
                                if let (_, nextIdx) = readUntilClosingBrace(from: afterDigits + 1) {
                                    didDegrade = true
                                    let rawSlice = String(String.UnicodeScalarView(scalars[i..<nextIdx]))
                                    appendRaw(rawSlice)
                                    i = nextIdx
                                    continue
                                }
                            }
                        }
                    } else if let (_, nextIdx) = readUntilClosingBrace(from: i + 2) {
                        // Unknown ${VARIABLE} expression: preserve verbatim so '$' is never swallowed.
                        didDegrade = true
                        let rawSlice = String(String.UnicodeScalarView(scalars[i..<nextIdx]))
                        appendRaw(rawSlice)
                        i = nextIdx
                        continue
                    }
                    // Fallback: keep literal '$'
                    didDegrade = true
                    appendRaw("$")
                    i += 1
                    continue
                }

                // Case 2: Bare numeric tabstop $1, $0
                if let (digits, afterDigits) = readDigits(from: i + 1) {
                    let start = currentUTF16Offset()
                    let mirrored = defaultsByIndex[digits] ?? ""
                    if !mirrored.isEmpty {
                        appendText(mirrored)
                    }
                    let end = currentUTF16Offset()
                    rangesByIndex[digits, default: []].append(NSRange(location: start, length: end - start))
                    i = afterDigits
                    continue
                }

                // Case 3: Ordinary '$' (e.g. $HOME, price is $ or $foo) -> preserve verbatim!
                appendRaw("$")
                i += 1
                continue
            }

            appendRaw(String(ch))
            i += 1
        }

        // Order tabstops: 1, 2, 3, ... then 0 at the very end.
        let orderedKeys = rangesByIndex.keys.sorted { lhs, rhs in
            if lhs == 0 { return false }
            if rhs == 0 { return true }
            return lhs < rhs
        }
        let orderedTabstops = orderedKeys.map { idx in
            ParsedSnippetTabstop(
                index: idx,
                ranges: (rangesByIndex[idx] ?? []).sorted { $0.location < $1.location },
                defaultText: defaultsByIndex[idx] ?? ""
            )
        }

        return ParsedSnippet(
            expandedText: out,
            tabstops: orderedTabstops,
            didDegradeUnknownSyntax: didDegrade
        )
    }

    static func leadingIndent(of line: String) -> String {
        String(line.prefix(while: { $0 == " " || $0 == "\t" }))
    }

    /// Returns true if the string appears to contain snippet tabstop syntax (ignoring escaped `\$`).
    static func containsSnippetSyntax(_ template: String) -> Bool {
        let scalars = Array(template.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\", i + 1 < scalars.count {
                i += 2
                continue
            }
            if scalars[i] == "$", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next.value >= 48 && next.value <= 57 {
                    return true
                }
                if next == "{", i + 2 < scalars.count, scalars[i + 2].value >= 48 && scalars[i + 2].value <= 57 {
                    return true
                }
            }
            i += 1
        }
        return false
    }
}

/// Interactive snippet session supporting Tab / Shift+Tab navigation and mirrored placeholder updates.
@MainActor
final class SnippetSession {
    struct MirrorEdit: Equatable {
        let range: NSRange
        let replacement: String
    }

    private(set) var tabstops: [ParsedSnippetTabstop]
    private(set) var activeGroupIndex: Int = 0
    private(set) var isActive: Bool = true
    let tabID: UUID?

    init?(parsed: ParsedSnippet, insertionOffset: Int, tabID: UUID? = nil) {
        guard !parsed.tabstops.isEmpty else { return nil }
        self.tabID = tabID
        self.tabstops = parsed.tabstops.map { group in
            ParsedSnippetTabstop(
                index: group.index,
                ranges: group.ranges.map {
                    NSRange(location: insertionOffset + $0.location, length: $0.length)
                },
                defaultText: group.defaultText
            )
        }
        self.activeGroupIndex = 0
        self.isActive = true
    }

    var currentGroup: ParsedSnippetTabstop? {
        guard isActive, tabstops.indices.contains(activeGroupIndex) else { return nil }
        return tabstops[activeGroupIndex]
    }

    var primarySelectionRange: NSRange? {
        currentGroup?.ranges.first
    }

    var activeRanges: [NSRange] {
        currentGroup?.ranges ?? []
    }

    /// Moves to the next tabstop. Ends the session when advancing past the final stop (`$0` or last stop).
    @discardableResult
    func advance() -> NSRange? {
        guard isActive else { return nil }
        if activeGroupIndex + 1 < tabstops.count {
            activeGroupIndex += 1
            let stop = tabstops[activeGroupIndex]
            if stop.index == 0 && activeGroupIndex == tabstops.count - 1 {
                // Keep range to jump to $0, then deactivate session
                let range = stop.ranges.first
                isActive = false
                return range
            }
            return stop.ranges.first
        }
        isActive = false
        return nil
    }

    /// Moves to the previous tabstop.
    @discardableResult
    func retreat() -> NSRange? {
        guard isActive else { return nil }
        if activeGroupIndex > 0 {
            activeGroupIndex -= 1
            return tabstops[activeGroupIndex].ranges.first
        }
        return tabstops[0].ranges.first
    }

    func cancel() {
        isActive = false
    }

    /// Updates snippet ranges after a user edit at `editedRange` replacing with `insertedText`.
    /// Returns mirror edits (sorted bottom-to-top) to apply programmatically if the edit fell inside
    /// a mirrored active tabstop.
    func handleUserEdit(
        editedRange: NSRange,
        insertedText: String,
        fullTextAfterEdit: String
    ) -> [MirrorEdit] {
        guard isActive, let group = currentGroup, !group.ranges.isEmpty else {
            return []
        }
        let delta = (insertedText as NSString).length - editedRange.length
        let editEnd = editedRange.location + editedRange.length

        // Check whether the edit falls inside any range of the active tabstop (prefer first range).
        guard let anchorIdx = group.ranges.firstIndex(where: { r in
            editedRange.location >= r.location && editEnd <= r.location + r.length
        }) else {
            // User edited outside the active tabstop -> exit snippet session safely.
            isActive = false
            return []
        }

        // Shift all ranges in all groups for the primary edit delta first.
        shiftRanges(from: editedRange, delta: delta, inclusiveGroupIndex: activeGroupIndex, inclusiveRangeIndex: anchorIdx)

        // Extract the updated text inside the edited placeholder range.
        let updatedAnchor = tabstops[activeGroupIndex].ranges[anchorIdx]
        let nsFull = fullTextAfterEdit as NSString
        guard updatedAnchor.location >= 0, updatedAnchor.location + updatedAnchor.length <= nsFull.length else {
            isActive = false
            return []
        }
        let newPlaceholderText = nsFull.substring(with: updatedAnchor)

        // Sync any mirrored occurrences in the same tabstop group.
        guard tabstops[activeGroupIndex].ranges.count > 1 else {
            return []
        }

        let mirrorIndices = tabstops[activeGroupIndex].ranges.indices
            .filter { $0 != anchorIdx }
            .sorted { tabstops[activeGroupIndex].ranges[$0].location > tabstops[activeGroupIndex].ranges[$1].location }

        var mirrorEdits: [MirrorEdit] = []
        for mIdx in mirrorIndices {
            let mRange = tabstops[activeGroupIndex].ranges[mIdx]
            let newLen = (newPlaceholderText as NSString).length
            let mirrorDelta = newLen - mRange.length
            mirrorEdits.append(MirrorEdit(range: mRange, replacement: newPlaceholderText))
            if mirrorDelta != 0 {
                shiftRanges(from: mRange, delta: mirrorDelta, inclusiveGroupIndex: activeGroupIndex, inclusiveRangeIndex: mIdx)
            } else {
                tabstops[activeGroupIndex].ranges[mIdx] = NSRange(location: mRange.location, length: newLen)
            }
        }
        return mirrorEdits
    }

    private func shiftRanges(
        from editRange: NSRange,
        delta: Int,
        inclusiveGroupIndex: Int,
        inclusiveRangeIndex: Int
    ) {
        let editStart = editRange.location
        let editEnd = editRange.location + editRange.length
        for gIdx in tabstops.indices {
            for rIdx in tabstops[gIdx].ranges.indices {
                let r = tabstops[gIdx].ranges[rIdx]
                if gIdx == inclusiveGroupIndex && rIdx == inclusiveRangeIndex {
                    tabstops[gIdx].ranges[rIdx] = NSRange(location: r.location, length: max(0, r.length + delta))
                } else if r.location >= editEnd {
                    tabstops[gIdx].ranges[rIdx] = NSRange(location: max(0, r.location + delta), length: r.length)
                } else if r.location <= editStart && r.location + r.length >= editEnd {
                    tabstops[gIdx].ranges[rIdx] = NSRange(location: r.location, length: max(0, r.length + delta))
                }
            }
        }
    }
}
