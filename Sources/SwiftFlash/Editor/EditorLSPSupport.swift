import Foundation

// MARK: - Safe Call-Context Detector (for Signature Help)

enum CallContextDetector {
    /// Returns true if `utf16Offset` lies inside an unclosed `(...)` call expression
    /// while skipping string literals and `//` / `/* */` / `#` comments.
    static func isInsideCallArguments(in text: String, atUTF16Offset offset: Int, language: CodeLanguage) -> Bool {
        let ns = text as NSString
        let limit = max(0, min(offset, ns.length))
        guard limit > 0 else { return false }

        let usesHashComment = (language == .python || language == .shell || language == .yaml || language == .toml)
        var i = 0
        var inSingle = false
        var inDouble = false
        var inLineComment = false
        var inBlockComment = false
        var parenDepth = 0

        while i < limit {
            let c = ns.character(at: i)
            let next: unichar? = (i + 1 < limit) ? ns.character(at: i + 1) : nil

            if inLineComment {
                if c == 0x000A { inLineComment = false }
                i += 1
                continue
            }
            if inBlockComment {
                if c == 0x002A && next == 0x002F {
                    inBlockComment = false
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if inSingle {
                if c == 0x005C { i += 2; continue }
                if c == 0x0027 { inSingle = false }
                else if c == 0x000A { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if c == 0x005C { i += 2; continue }
                if c == 0x0022 { inDouble = false }
                else if c == 0x000A { inDouble = false }
                i += 1
                continue
            }

            if usesHashComment && c == 0x0023 {
                inLineComment = true
                i += 1
                continue
            }
            if !usesHashComment && c == 0x002F && next == 0x002F {
                inLineComment = true
                i += 2
                continue
            }
            if !usesHashComment && c == 0x002F && next == 0x002A {
                inBlockComment = true
                i += 2
                continue
            }
            if c == 0x0027 { inSingle = true; i += 1; continue }
            if c == 0x0022 { inDouble = true; i += 1; continue }

            if c == 0x0028 { // '('
                parenDepth += 1
            } else if c == 0x0029 { // ')'
                parenDepth = max(0, parenDepth - 1)
            }
            i += 1
        }
        if inSingle || inDouble || inLineComment || inBlockComment {
            return false
        }
        return parenDepth > 0
    }
}

// MARK: - Atomic Completion Edit Snapshot Validator

enum CompletionEditApplicator {
    struct ValidatedCompletionPlan: Equatable, Sendable {
        let mainRange: NSRange
        let mainReplacement: String
        /// Additional edits strictly ordered bottom-to-top, non-overlapping with `mainRange`.
        let sortedEdits: [LSPTextUtilities.ResolvedTextEdit]
        let snippetTemplate: String?
        /// UTF-16 offset where the main replacement starts AFTER applying any additional edits before it.
        let finalMainStartOffset: Int
    }

    enum RejectionReason: LocalizedError, Equatable, Sendable {
        case staleSnapshot
        case outOfBounds
        case overlappingEdits

        var errorDescription: String? {
            switch self {
            case .staleSnapshot: return "Document changed before completion was accepted"
            case .outOfBounds: return "Completion edit range is out of bounds"
            case .overlappingEdits: return "Completion edit conflicts with additional edits"
            }
        }
    }

    /// Validates the main completion edit and all `additionalTextEdits` against `snapshotText`
    /// before any buffer mutation happens. Zero partial insertions on failure.
    static func validate(
        item: LSPCompletionItem,
        fallbackRange: NSRange,
        snapshotText: String,
        useReplaceRange: Bool = true
    ) -> Result<ValidatedCompletionPlan, RejectionReason> {
        let ns = snapshotText as NSString
        let lineStarts = LSPTextUtilities.lineStartsUTF16(in: ns)

        // Resolve main edit range (InsertReplaceEdit -> textEditRange -> fallbackRange).
        let mainRange: NSRange
        let preferredLSPRange: LSPRange?
        if useReplaceRange, let rep = item.insertReplaceReplaceRange {
            preferredLSPRange = rep
        } else if let ins = item.insertReplaceInsertRange {
            preferredLSPRange = ins
        } else {
            preferredLSPRange = item.textEditRange
        }

        if let lspRange = preferredLSPRange {
            guard let start = LSPTextUtilities.strictUTF16Offset(for: lspRange.start, in: ns, lineStarts: lineStarts),
                  let end = LSPTextUtilities.strictUTF16Offset(for: lspRange.end, in: ns, lineStarts: lineStarts),
                  end >= start else {
                return .failure(.outOfBounds)
            }
            mainRange = NSRange(location: start, length: end - start)
        } else {
            guard fallbackRange.location >= 0,
                  fallbackRange.length >= 0,
                  fallbackRange.location + fallbackRange.length <= ns.length else {
                return .failure(.outOfBounds)
            }
            mainRange = fallbackRange
        }

        let mainText = item.insertText

        // Validate all additional text edits against the SAME snapshot.
        var allResolved: [LSPTextUtilities.ResolvedTextEdit] = [
            LSPTextUtilities.ResolvedTextEdit(range: mainRange, newText: mainText, order: item.additionalTextEdits.count)
        ]

        for (idx, extra) in item.additionalTextEdits.enumerated() {
            guard let start = LSPTextUtilities.strictUTF16Offset(for: extra.range.start, in: ns, lineStarts: lineStarts),
                  let end = LSPTextUtilities.strictUTF16Offset(for: extra.range.end, in: ns, lineStarts: lineStarts),
                  end >= start else {
                return .failure(.outOfBounds)
            }
            allResolved.append(LSPTextUtilities.ResolvedTextEdit(range: NSRange(location: start, length: end - start), newText: extra.newText, order: idx))
        }

        // Check overlap across main + additional edits.
        let ascending = allResolved.sorted { lhs, rhs in
            if lhs.range.location != rhs.range.location { return lhs.range.location < rhs.range.location }
            if lhs.range.length != rhs.range.length { return lhs.range.length < rhs.range.length }
            return lhs.order < rhs.order
        }
        for i in 1..<ascending.count {
            let prev = ascending[i - 1]
            let curr = ascending[i]
            let prevEnd = prev.range.location + prev.range.length
            if curr.range.location < prevEnd {
                return .failure(.overlappingEdits)
            }
            if prev.range.length > 0 && curr.range.length == 0 && curr.range.location == prev.range.location {
                return .failure(.overlappingEdits)
            }
        }

        // Compute how much earlier additional edits shift the main insertion start offset.
        var mainStartDelta = 0
        for extra in allResolved where extra.order != item.additionalTextEdits.count {
            let extraEnd = extra.range.location + extra.range.length
            if extraEnd <= mainRange.location {
                mainStartDelta += (extra.newText as NSString).length - extra.range.length
            }
        }

        let bottomToTop = ascending.sorted { lhs, rhs in
            if lhs.range.location != rhs.range.location { return lhs.range.location > rhs.range.location }
            if lhs.range.length != rhs.range.length { return lhs.range.length > rhs.range.length }
            return lhs.order > rhs.order
        }

        return .success(ValidatedCompletionPlan(
            mainRange: mainRange,
            mainReplacement: mainText,
            sortedEdits: bottomToTop,
            snippetTemplate: item.effectiveSnippetText,
            finalMainStartOffset: max(0, mainRange.location + mainStartDelta)
        ))
    }
}
