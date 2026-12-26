import Foundation
import SwiftUI

// MARK: - Word-Level Inline Diff (Pure Swift, LCS with Bounded Fallback)

struct DiffWordSegment: Equatable, Sendable {
    let text: String
    let isChanged: Bool
}

enum DiffWordDiffer {
    static let maxTokensPerLine = 256

    /// Splits text into word (alphanumeric/`_`), whitespace, and single punctuation/symbol tokens.
    static func tokenize(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var tokens: [String] = []
        var current = ""
        enum Kind { case none, word, space, symbol }
        var kind: Kind = .none

        func flush() {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }

        for ch in text {
            let nextKind: Kind
            if ch.isWhitespace {
                nextKind = .space
            } else if ch.isLetter || ch.isNumber || ch == "_" {
                nextKind = .word
            } else {
                nextKind = .symbol
            }

            if nextKind == .symbol {
                flush()
                tokens.append(String(ch))
                kind = .none
            } else if nextKind == kind {
                current.append(ch)
            } else {
                flush()
                current.append(ch)
                kind = nextKind
            }
        }
        flush()
        return tokens
    }

    /// Computes paired word-level changed segments for a deleted/added line pair.
    static func computePair(old: String, new: String) -> (old: [DiffWordSegment], new: [DiffWordSegment]) {
        if old == new {
            let seg = old.isEmpty ? [] : [DiffWordSegment(text: old, isChanged: false)]
            return (seg, seg)
        }
        let a = tokenize(old)
        let b = tokenize(new)
        if a.isEmpty {
            return ([], b.isEmpty ? [] : [DiffWordSegment(text: new, isChanged: true)])
        }
        if b.isEmpty {
            return ([DiffWordSegment(text: old, isChanged: true)], [])
        }

        // Trim common prefix and suffix first (fast path & reduces LCS matrix size dramatically).
        var prefixLen = 0
        let minCount = min(a.count, b.count)
        while prefixLen < minCount && a[prefixLen] == b[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (minCount - prefixLen)
            && a[a.count - 1 - suffixLen] == b[b.count - 1 - suffixLen] {
            suffixLen += 1
        }

        let midA = Array(a[prefixLen..<(a.count - suffixLen)])
        let midB = Array(b[prefixLen..<(b.count - suffixLen)])

        let prefixText = a[0..<prefixLen].joined()
        let suffixText = suffixLen > 0 ? a[(a.count - suffixLen)..<a.count].joined() : ""

        var oldSegs: [DiffWordSegment] = []
        var newSegs: [DiffWordSegment] = []
        if !prefixText.isEmpty {
            oldSegs.append(DiffWordSegment(text: prefixText, isChanged: false))
            newSegs.append(DiffWordSegment(text: prefixText, isChanged: false))
        }

        if midA.count > maxTokensPerLine || midB.count > maxTokensPerLine {
            // Bounded fallback for extremely long minified lines.
            if !midA.isEmpty {
                oldSegs.append(DiffWordSegment(text: midA.joined(), isChanged: true))
            }
            if !midB.isEmpty {
                newSegs.append(DiffWordSegment(text: midB.joined(), isChanged: true))
            }
        } else {
            let (mOld, mNew) = lcsDiff(midA, midB)
            oldSegs.append(contentsOf: mOld)
            newSegs.append(contentsOf: mNew)
        }

        if !suffixText.isEmpty {
            oldSegs.append(DiffWordSegment(text: suffixText, isChanged: false))
            newSegs.append(DiffWordSegment(text: suffixText, isChanged: false))
        }

        return (coalesce(oldSegs), coalesce(newSegs))
    }

    private static func lcsDiff(_ a: [String], _ b: [String]) -> ([DiffWordSegment], [DiffWordSegment]) {
        let m = a.count
        let n = b.count
        guard m > 0, n > 0 else {
            return (
                m > 0 ? [DiffWordSegment(text: a.joined(), isChanged: true)] : [],
                n > 0 ? [DiffWordSegment(text: b.joined(), isChanged: true)] : []
            )
        }

        // Bottom-up DP table over token arrays.
        let rowStride = n + 1
        var dp = [Int](repeating: 0, count: (m + 1) * rowStride)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if a[i] == b[j] {
                    dp[i * rowStride + j] = dp[(i + 1) * rowStride + (j + 1)] + 1
                } else {
                    dp[i * rowStride + j] = max(dp[(i + 1) * rowStride + j], dp[i * rowStride + (j + 1)])
                }
            }
        }

        var oldSegs: [DiffWordSegment] = []
        var newSegs: [DiffWordSegment] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if a[i] == b[j] {
                oldSegs.append(DiffWordSegment(text: a[i], isChanged: false))
                newSegs.append(DiffWordSegment(text: b[j], isChanged: false))
                i += 1
                j += 1
            } else if dp[(i + 1) * rowStride + j] >= dp[i * rowStride + (j + 1)] {
                oldSegs.append(DiffWordSegment(text: a[i], isChanged: true))
                i += 1
            } else {
                newSegs.append(DiffWordSegment(text: b[j], isChanged: true))
                j += 1
            }
        }
        while i < m {
            oldSegs.append(DiffWordSegment(text: a[i], isChanged: true))
            i += 1
        }
        while j < n {
            newSegs.append(DiffWordSegment(text: b[j], isChanged: true))
            j += 1
        }
        return (oldSegs, newSegs)
    }

    private static func coalesce(_ segments: [DiffWordSegment]) -> [DiffWordSegment] {
        var result: [DiffWordSegment] = []
        for seg in segments where !seg.text.isEmpty {
            if let last = result.last, last.isChanged == seg.isChanged {
                result[result.count - 1] = DiffWordSegment(text: last.text + seg.text, isChanged: last.isChanged)
            } else {
                result.append(seg)
            }
        }
        return result
    }

    static func attributedString(
        for segments: [DiffWordSegment],
        textColor: NSColor,
        highlightBackground: NSColor
    ) -> AttributedString {
        var result = AttributedString()
        for seg in segments {
            var part = AttributedString(seg.text)
            part.foregroundColor = Color(nsColor: textColor)
            if seg.isChanged {
                part.backgroundColor = Color(nsColor: highlightBackground)
            }
            result.append(part)
        }
        return result
    }
}

// MARK: - Collapsible Unchanged Context Blocks

enum DiffDisplayItem: Identifiable, Equatable, Sendable {
    case row(GitSideBySideRow)
    case foldedRegion(id: String, hiddenCount: Int, startRowIndex: Int, endRowIndex: Int)

    var id: String {
        switch self {
        case .row(let row): return "row-\(row.id)"
        case .foldedRegion(let id, _, _, _): return id
        }
    }
}

enum DiffUnifiedEntry: Identifiable, Equatable, Sendable {
    case line(
        id: String,
        kind: GitDiffLineKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        text: String,
        segments: [DiffWordSegment]?,
        sourceRow: GitSideBySideRow
    )
    case foldedRegion(id: String, hiddenCount: Int, startRowIndex: Int, endRowIndex: Int)

    var id: String {
        switch self {
        case .line(let id, _, _, _, _, _, _): return id
        case .foldedRegion(let id, _, _, _): return id
        }
    }
}

enum DiffFolder {
    static let defaultContextLines = 4

    /// Folds contiguous unchanged `.context` runs longer than `contextLines * 2 + 1`,
    /// preserving `contextLines` above and below each change.
    static func foldRows(
        _ rows: [GitSideBySideRow],
        contextLines: Int = defaultContextLines,
        expandedIDs: Set<String> = []
    ) -> [DiffDisplayItem] {
        guard !rows.isEmpty else { return [] }
        let ctx = max(0, contextLines)
        var items: [DiffDisplayItem] = []
        items.reserveCapacity(rows.count)

        var idx = 0
        while idx < rows.count {
            let row = rows[idx]
            if row.oldKind == .context && row.newKind == .context {
                var runEnd = idx + 1
                while runEnd < rows.count
                    && rows[runEnd].oldKind == .context
                    && rows[runEnd].newKind == .context {
                    runEnd += 1
                }
                let runLength = runEnd - idx
                let foldThreshold = ctx * 2 + 1
                if runLength > foldThreshold {
                    let foldStart = idx + ctx
                    let foldEnd = runEnd - ctx
                    let foldID = "fold-\(rows[foldStart].id)-\(rows[foldEnd - 1].id)"
                    if expandedIDs.contains(foldID) {
                        for r in idx..<runEnd {
                            items.append(.row(rows[r]))
                        }
                    } else {
                        for r in idx..<foldStart {
                            items.append(.row(rows[r]))
                        }
                        items.append(.foldedRegion(
                            id: foldID,
                            hiddenCount: foldEnd - foldStart,
                            startRowIndex: foldStart,
                            endRowIndex: foldEnd
                        ))
                        for r in foldEnd..<runEnd {
                            items.append(.row(rows[r]))
                        }
                    }
                } else {
                    for r in idx..<runEnd {
                        items.append(.row(rows[r]))
                    }
                }
                idx = runEnd
            } else {
                items.append(.row(row))
                idx += 1
            }
        }
        return items
    }

    /// Returns all stable foldable region IDs present in `rows`.
    static func allFoldableIDs(
        in rows: [GitSideBySideRow],
        contextLines: Int = defaultContextLines
    ) -> [String] {
        foldRows(rows, contextLines: contextLines, expandedIDs: []).compactMap { item in
            if case .foldedRegion(let id, _, _, _) = item { return id }
            return nil
        }
    }

    /// Builds a unified diff display list with word-level segments and collapsible context blocks.
    static func unifiedItems(
        from rows: [GitSideBySideRow],
        contextLines: Int = defaultContextLines,
        expandedIDs: Set<String> = []
    ) -> [DiffUnifiedEntry] {
        let folded = foldRows(rows, contextLines: contextLines, expandedIDs: expandedIDs)
        var entries: [DiffUnifiedEntry] = []
        entries.reserveCapacity(folded.count)

        for item in folded {
            switch item {
            case .foldedRegion(let id, let count, let start, let end):
                entries.append(.foldedRegion(id: id, hiddenCount: count, startRowIndex: start, endRowIndex: end))
            case .row(let row):
                if row.oldKind == .header {
                    entries.append(.line(
                        id: "u-h-\(row.id)",
                        kind: .header,
                        oldLineNumber: nil,
                        newLineNumber: nil,
                        text: row.oldText,
                        segments: nil,
                        sourceRow: row
                    ))
                } else if row.oldKind == .context && row.newKind == .context {
                    entries.append(.line(
                        id: "u-c-\(row.id)",
                        kind: .context,
                        oldLineNumber: row.oldLineNumber,
                        newLineNumber: row.newLineNumber,
                        text: row.oldText,
                        segments: nil,
                        sourceRow: row
                    ))
                } else if row.oldKind == .deleted && row.newKind == .added {
                    let pair = DiffWordDiffer.computePair(old: row.oldText, new: row.newText)
                    entries.append(.line(
                        id: "u-d-\(row.id)",
                        kind: .deleted,
                        oldLineNumber: row.oldLineNumber,
                        newLineNumber: nil,
                        text: row.oldText,
                        segments: pair.old,
                        sourceRow: row
                    ))
                    entries.append(.line(
                        id: "u-a-\(row.id)",
                        kind: .added,
                        oldLineNumber: nil,
                        newLineNumber: row.newLineNumber,
                        text: row.newText,
                        segments: pair.new,
                        sourceRow: row
                    ))
                } else if row.oldKind == .deleted {
                    entries.append(.line(
                        id: "u-d-\(row.id)",
                        kind: .deleted,
                        oldLineNumber: row.oldLineNumber,
                        newLineNumber: nil,
                        text: row.oldText,
                        segments: nil,
                        sourceRow: row
                    ))
                } else if row.newKind == .added {
                    entries.append(.line(
                        id: "u-a-\(row.id)",
                        kind: .added,
                        oldLineNumber: nil,
                        newLineNumber: row.newLineNumber,
                        text: row.newText,
                        segments: nil,
                        sourceRow: row
                    ))
                }
            }
        }
        return entries
    }

    /// Maps an original row index (e.g., from `hunkRowIndices` or `fileSection.startRowIndex`)
    /// to its visible index inside `displayItems`.
    static func visibleIndex(forOriginalRowIndex targetRowID: Int, in displayItems: [DiffDisplayItem]) -> Int? {
        for (idx, item) in displayItems.enumerated() {
            if case .row(let row) = item, row.id == targetRowID {
                return idx
            }
        }
        return nil
    }
}
