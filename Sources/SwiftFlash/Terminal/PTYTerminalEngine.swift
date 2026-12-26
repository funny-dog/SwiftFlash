import AppKit
import Combine
import CoreText
import Darwin
import Foundation
import SwiftUI

// MARK: - Terminal Color & Cell Model

enum TerminalColorSpec: Equatable, Hashable, Sendable {
    case defaultForeground
    case defaultBackground
    case ansi(UInt8)        // 0...15
    case palette256(UInt8)  // 0...255
    case rgb(UInt8, UInt8, UInt8)

    @MainActor
    func resolveNSColor(isForeground: Bool) -> NSColor {
        switch self {
        case .defaultForeground:
            return ZedTheme.plainText
        case .defaultBackground:
            return ZedTheme.sidebarBackground
        case .ansi(let idx):
            return Self.ansiColor(idx)
        case .palette256(let idx):
            if idx < 16 {
                return Self.ansiColor(idx)
            } else if idx < 232 {
                let n = Int(idx) - 16
                let r = (n / 36) % 6
                let g = (n / 6) % 6
                let b = n % 6
                let map: [CGFloat] = [0, 95, 135, 175, 215, 255].map { $0 / 255.0 }
                return NSColor(srgbRed: map[r], green: map[g], blue: map[b], alpha: 1.0)
            } else {
                let gray = CGFloat(8 + (Int(idx) - 232) * 10) / 255.0
                return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1.0)
            }
        case .rgb(let r, let g, let b):
            return NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    }

    @MainActor
    private static func ansiColor(_ idx: UInt8) -> NSColor {
        switch idx {
        case 0: return ZedTheme.isDark ? NSColor(hex: 0x3E4451) : NSColor(hex: 0x282828)
        case 1: return ZedTheme.attribute
        case 2: return ZedTheme.string
        case 3: return ZedTheme.typeName
        case 4: return ZedTheme.function
        case 5: return ZedTheme.keyword
        case 6: return ZedTheme.operatorColor
        case 7: return ZedTheme.secondaryText
        case 8: return ZedTheme.comment
        case 9: return ZedTheme.attribute
        case 10: return ZedTheme.string
        case 11: return ZedTheme.typeName
        case 12: return ZedTheme.function
        case 13: return ZedTheme.keyword
        case 14: return ZedTheme.operatorColor
        case 15: return ZedTheme.primaryText
        default: return ZedTheme.plainText
        }
    }
}

struct TerminalCellAttributes: Equatable, Sendable {
    var fg: TerminalColorSpec = .defaultForeground
    var bg: TerminalColorSpec = .defaultBackground
    var bold: Bool = false
    var underline: Bool = false
    var inverse: Bool = false
}

struct TerminalCell: Equatable, Sendable {
    var char: Character = " "
    var attrs: TerminalCellAttributes = TerminalCellAttributes()
    /// 1 = standard cell, 2 = lead half of wide char, 0 = trailing continuation half
    var width: UInt8 = 1

    static let blank = TerminalCell()
}

// MARK: - Incremental UTF-8 Stream Decoder

struct UTF8StreamDecoder: Sendable {
    private var pending: [UInt8] = []

    mutating func decode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        pending.append(contentsOf: data)
        guard !pending.isEmpty else { return "" }

        var output = ""
        output.reserveCapacity(pending.count)
        var i = 0
        let n = pending.count

        while i < n {
            let b0 = pending[i]
            if b0 < 0x80 {
                output.unicodeScalars.append(UnicodeScalar(b0))
                i += 1
            } else if b0 >= 0xC2 && b0 <= 0xDF {
                if i + 1 >= n { break }
                let b1 = pending[i + 1]
                if (b1 & 0xC0) == 0x80,
                   let scalar = UnicodeScalar((UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)) {
                    output.unicodeScalars.append(scalar)
                    i += 2
                } else {
                    output.append("\u{FFFD}")
                    i += 1
                }
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                if i + 1 >= n { break }
                let b1 = pending[i + 1]
                // Validate first continuation byte immediately (rejects non-continuation, overlong E0 80..9F, and surrogates ED A0..BF)
                let b1Valid = (b1 & 0xC0) == 0x80
                    && !(b0 == 0xE0 && b1 < 0xA0)
                    && !(b0 == 0xED && b1 > 0x9F)
                if !b1Valid {
                    output.append("\u{FFFD}")
                    i += 1
                    continue
                }
                if i + 2 >= n { break }
                let b2 = pending[i + 2]
                if (b2 & 0xC0) != 0x80 {
                    output.append("\u{FFFD}")
                    i += 1
                    continue
                }
                let cp = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
                if cp >= 0x800, let scalar = UnicodeScalar(cp) {
                    output.unicodeScalars.append(scalar)
                    i += 3
                } else {
                    output.append("\u{FFFD}")
                    i += 1
                }
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                if i + 1 >= n { break }
                let b1 = pending[i + 1]
                // Validate first continuation byte immediately (rejects overlong F0 80..8F and >U+10FFFF F4 90..BF)
                let b1Valid = (b1 & 0xC0) == 0x80
                    && !(b0 == 0xF0 && b1 < 0x90)
                    && !(b0 == 0xF4 && b1 > 0x8F)
                if !b1Valid {
                    output.append("\u{FFFD}")
                    i += 1
                    continue
                }
                if i + 2 >= n { break }
                let b2 = pending[i + 2]
                if (b2 & 0xC0) != 0x80 {
                    output.append("\u{FFFD}")
                    i += 1
                    continue
                }
                if i + 3 >= n { break }
                let b3 = pending[i + 3]
                if (b3 & 0xC0) != 0x80 {
                    output.append("\u{FFFD}")
                    i += 1
                    continue
                }
                let cp = (UInt32(b0 & 0x07) << 18)
                    | (UInt32(b1 & 0x3F) << 12)
                    | (UInt32(b2 & 0x3F) << 6)
                    | UInt32(b3 & 0x3F)
                if cp >= 0x10000 && cp <= 0x10FFFF, let scalar = UnicodeScalar(cp) {
                    output.unicodeScalars.append(scalar)
                    i += 4
                } else {
                    output.append("\u{FFFD}")
                    i += 1
                }
            } else {
                output.append("\u{FFFD}")
                i += 1
            }
        }

        if i > 0 {
            pending.removeFirst(i)
        }
        return output
    }
}

struct TerminalSearchMatch: Equatable, Sendable {
    let combinedRow: Int
    let startCol: Int
    let endCol: Int // inclusive
}

/// Row-bucketed search-match index with sorted disjoint column spans per row.
/// Enables O(1) row lookup and amortized O(1) per-cell highlighting during CoreText drawing.
struct TerminalSearchMatchIndex: Equatable, Sendable {
    private let spansByRow: [Int: [ClosedRange<Int>]]

    struct RowCursor {
        private let spans: [ClosedRange<Int>]
        private var index: Int = 0

        init(spans: [ClosedRange<Int>]) {
            self.spans = spans
        }

        var isEmpty: Bool { spans.isEmpty }

        mutating func contains(column col: Int) -> Bool {
            while index < spans.count && col > spans[index].upperBound {
                index += 1
            }
            return index < spans.count && col >= spans[index].lowerBound
        }

        mutating func contains(column col: Int, comparisonCount: inout Int) -> Bool {
            while index < spans.count {
                comparisonCount += 1
                if col > spans[index].upperBound {
                    index += 1
                } else {
                    break
                }
            }
            guard index < spans.count else { return false }
            comparisonCount += 1
            return col >= spans[index].lowerBound
        }
    }

    init(matches: [TerminalSearchMatch] = []) {
        guard !matches.isEmpty else {
            self.spansByRow = [:]
            return
        }
        var rawByRow: [Int: [ClosedRange<Int>]] = [:]
        for match in matches {
            let lo = min(match.startCol, match.endCol)
            let hi = max(match.startCol, match.endCol)
            rawByRow[match.combinedRow, default: []].append(lo...hi)
        }
        var normalized: [Int: [ClosedRange<Int>]] = [:]
        normalized.reserveCapacity(rawByRow.count)
        for (row, spans) in rawByRow {
            if spans.count <= 1 {
                normalized[row] = spans
                continue
            }
            // Fast-path check: emulator.search emits sorted non-overlapping spans per row.
            var needsNormalize = false
            for i in 1..<spans.count where spans[i].lowerBound <= spans[i - 1].upperBound {
                needsNormalize = true
                break
            }
            if !needsNormalize {
                normalized[row] = spans
                continue
            }
            let sorted = spans.sorted {
                $0.lowerBound == $1.lowerBound ? $0.upperBound < $1.upperBound : $0.lowerBound < $1.lowerBound
            }
            var merged: [ClosedRange<Int>] = []
            merged.reserveCapacity(sorted.count)
            for span in sorted {
                if let last = merged.last, span.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
                } else {
                    merged.append(span)
                }
            }
            normalized[row] = merged
        }
        self.spansByRow = normalized
    }

    var isEmpty: Bool { spansByRow.isEmpty }

    func spans(inRow combinedRow: Int) -> [ClosedRange<Int>] {
        spansByRow[combinedRow] ?? []
    }

    func makeRowCursor(forRow combinedRow: Int) -> RowCursor {
        RowCursor(spans: spansByRow[combinedRow] ?? [])
    }
}

/// Fixed-capacity ring buffer for terminal scrollback lines with O(1) eviction when full
/// and 0-based `RandomAccessCollection` indexing preserving combined history row numbers.
struct TerminalScrollbackBuffer: RandomAccessCollection, Sendable {
    private var storage: [[TerminalCell]] = []
    private var head: Int = 0
    private(set) var count: Int = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = Swift.max(1, capacity)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { count }

    subscript(position: Int) -> [TerminalCell] {
        precondition(position >= 0 && position < count, "Scrollback index out of bounds")
        return storage[(head + position) % storage.count]
    }

    mutating func append(_ row: [TerminalCell]) {
        if storage.count < capacity {
            storage.append(row)
            count += 1
        } else {
            storage[head] = row
            head = (head + 1) % capacity
        }
    }

    mutating func append<S: Sequence>(contentsOf rows: S) where S.Element == [TerminalCell] {
        for row in rows {
            append(row)
        }
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        head = 0
        count = 0
    }
}

// MARK: - VT100 / xterm Terminal Emulator Buffer

final class VT100TerminalEmulator: @unchecked Sendable {
    private enum ParseState {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
        case charset
    }

    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var grid: [[TerminalCell]]
    private(set) var scrollback = TerminalScrollbackBuffer(capacity: VT100TerminalEmulator.defaultMaxScrollback)
    static let defaultMaxScrollback = 2500

    private var savedMainGrid: [[TerminalCell]]?
    private var savedMainCursor: (row: Int, col: Int) = (0, 0)
    private(set) var isUsingAlternateScreen: Bool = false

    private(set) var cursorRow: Int = 0
    private(set) var cursorCol: Int = 0
    private var savedCursor: (row: Int, col: Int, attrs: TerminalCellAttributes)?
    private var wrapPending: Bool = false

    private var scrollTop: Int = 0
    private var scrollBottom: Int

    private(set) var cursorVisible: Bool = true
    private(set) var applicationCursorKeys: Bool = false
    private(set) var bracketedPasteMode: Bool = false
    private(set) var title: String = ""
    private(set) var reportedWorkingDirectory: URL?

    private var currentAttrs = TerminalCellAttributes()
    private var parseState: ParseState = .ground
    private var csiBuffer: String = ""
    private var oscBuffer: String = ""
    private var utf8Decoder = UTF8StreamDecoder()

    var onWriteBack: (@Sendable (Data) -> Void)?
    var onTitleChanged: (@Sendable (String) -> Void)?
    var onWorkingDirectoryChanged: (@Sendable (URL) -> Void)?

    init(cols: Int = 100, rows: Int = 24) {
        self.cols = max(20, cols)
        self.rows = max(4, rows)
        self.scrollBottom = self.rows - 1
        self.grid = Self.makeBlankGrid(rows: self.rows, cols: self.cols)
    }

    private static func makeBlankRow(cols: Int) -> [TerminalCell] {
        Array(repeating: TerminalCell.blank, count: cols)
    }

    private static func makeBlankGrid(rows: Int, cols: Int) -> [[TerminalCell]] {
        Array(repeating: makeBlankRow(cols: cols), count: rows)
    }

    func clearScrollback() {
        scrollback.removeAll(keepingCapacity: false)
    }

    func search(query: String, caseSensitive: Bool) -> [TerminalSearchMatch] {
        guard !query.isEmpty else { return [] }
        let total = totalHistoryRows
        let needle = caseSensitive ? query : query.lowercased()
        guard !needle.isEmpty else { return [] }
        var results: [TerminalSearchMatch] = []
        results.reserveCapacity(32)

        for r in 0..<total {
            let row = rowAtCombinedIndex(r)
            var chars: [Character] = []
            var colMap: [Int] = []
            chars.reserveCapacity(row.count)
            colMap.reserveCapacity(row.count)
            for (colIdx, cell) in row.enumerated() where cell.width != 0 {
                chars.append(cell.char)
                colMap.append(colIdx)
            }
            while chars.last == " " {
                chars.removeLast()
                colMap.removeLast()
            }
            guard !chars.isEmpty else { continue }
            let rawLine = String(chars)
            let haystack = caseSensitive ? rawLine : rawLine.lowercased()
            var searchStart = haystack.startIndex
            while searchStart < haystack.endIndex,
                  let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
                let startOffset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
                let matchLen = haystack.distance(from: range.lowerBound, to: range.upperBound)
                let endOffset = startOffset + max(1, matchLen) - 1
                if startOffset < colMap.count && endOffset < colMap.count {
                    results.append(TerminalSearchMatch(
                        combinedRow: r,
                        startCol: colMap[startOffset],
                        endCol: colMap[endOffset]
                    ))
                    if results.count >= 2000 { return results }
                }
                searchStart = range.upperBound
            }
        }
        return results
    }

    func reset() {
        isUsingAlternateScreen = false
        savedMainGrid = nil
        grid = Self.makeBlankGrid(rows: rows, cols: cols)
        scrollback.removeAll()
        cursorRow = 0
        cursorCol = 0
        wrapPending = false
        scrollTop = 0
        scrollBottom = rows - 1
        currentAttrs = TerminalCellAttributes()
        cursorVisible = true
        applicationCursorKeys = false
        bracketedPasteMode = false
        parseState = .ground
        csiBuffer = ""
        oscBuffer = ""
    }

    func resize(cols newCols: Int, rows newRows: Int) {
        let clampedCols = max(20, min(400, newCols))
        let clampedRows = max(4, min(200, newRows))
        guard clampedCols != cols || clampedRows != rows else { return }

        var sourceRows = grid
        var newCursorRow = cursorRow

        // When shrinking height on the primary screen with the cursor below the new bottom,
        // push excess top lines into scrollback so the active command line stays visible.
        if !isUsingAlternateScreen, clampedRows < sourceRows.count, newCursorRow >= clampedRows {
            let overflow = min(sourceRows.count - clampedRows, newCursorRow - (clampedRows - 1))
            if overflow > 0 {
                scrollback.append(contentsOf: sourceRows[0..<overflow])
                sourceRows.removeFirst(overflow)
                newCursorRow -= overflow
            }
        }

        var resized: [[TerminalCell]] = []
        resized.reserveCapacity(clampedRows)
        for r in 0..<clampedRows {
            if r < sourceRows.count {
                var row = sourceRows[r]
                if row.count < clampedCols {
                    row.append(contentsOf: Array(repeating: TerminalCell.blank, count: clampedCols - row.count))
                } else if row.count > clampedCols {
                    row.removeLast(row.count - clampedCols)
                    if let last = row.last, last.width == 2 {
                        row[row.count - 1] = TerminalCell.blank
                    }
                }
                resized.append(row)
            } else {
                resized.append(Self.makeBlankRow(cols: clampedCols))
            }
        }

        cols = clampedCols
        rows = clampedRows
        grid = resized
        scrollTop = 0
        scrollBottom = rows - 1
        cursorRow = max(0, min(newCursorRow, rows - 1))
        cursorCol = min(cursorCol, cols - 1)
        wrapPending = false
    }

    func feed(_ data: Data) {
        let str = utf8Decoder.decode(data)
        feed(string: str)
    }

    func feed(string: String) {
        for ch in string {
            if ch == "\r\n" {
                processCharacter("\r")
                processCharacter("\n")
            } else {
                processCharacter(ch)
            }
        }
    }

    /// Returns visible plain text of the active screen (for testing & selection copy).
    func plainScreenText() -> String {
        grid.map { rowText($0) }.joined(separator: "\n")
    }

    func rowText(_ row: [TerminalCell]) -> String {
        var s = ""
        s.reserveCapacity(row.count)
        for cell in row where cell.width != 0 {
            s.append(cell.char)
        }
        while s.last == " " {
            s.removeLast()
        }
        return s
    }

    var totalHistoryRows: Int {
        scrollback.count + rows
    }

    func rowAtCombinedIndex(_ index: Int) -> [TerminalCell] {
        if index < scrollback.count {
            return scrollback[index]
        }
        let screenIdx = index - scrollback.count
        if screenIdx >= 0 && screenIdx < grid.count {
            return grid[screenIdx]
        }
        return Self.makeBlankRow(cols: cols)
    }

    /// Extracts the full logical line around `combinedRow`, stitching adjacent soft-wrapped rows
    /// (rows whose final column contains a non-space cell) so long file paths wrapped across
    /// narrow terminal panes remain clickable for `Cmd+Click` jump-to-source.
    func logicalLineText(atCombinedRow combinedRow: Int) -> String {
        let total = totalHistoryRows
        guard total > 0, combinedRow >= 0, combinedRow < total else { return "" }

        func rowFilledToRightEdge(_ rowCells: [TerminalCell]) -> Bool {
            guard rowCells.count >= cols, let last = rowCells.last else { return false }
            if last.width == 0 {
                return rowCells.count >= 2 && rowCells[rowCells.count - 2].char != " "
            }
            return last.char != " "
        }

        func rawRowString(_ rowCells: [TerminalCell], trimTrailingSpaces: Bool) -> String {
            var s = ""
            s.reserveCapacity(rowCells.count)
            for cell in rowCells where cell.width != 0 {
                s.append(cell.char)
            }
            if trimTrailingSpaces {
                while s.last == " " { s.removeLast() }
            }
            return s
        }

        var startRow = combinedRow
        var backSteps = 0
        while startRow > 0 && backSteps < 4 {
            let prev = rowAtCombinedIndex(startRow - 1)
            if rowFilledToRightEdge(prev) {
                startRow -= 1
                backSteps += 1
            } else {
                break
            }
        }

        var endRow = combinedRow
        var fwdSteps = 0
        while endRow + 1 < total && fwdSteps < 4 {
            let cur = rowAtCombinedIndex(endRow)
            if rowFilledToRightEdge(cur) {
                endRow += 1
                fwdSteps += 1
            } else {
                break
            }
        }

        var combined = ""
        for r in startRow...endRow {
            combined += rawRowString(rowAtCombinedIndex(r), trimTrailingSpaces: r == endRow)
        }
        return combined
    }

    // MARK: - Character State Machine

    private func processCharacter(_ ch: Character) {
        switch parseState {
        case .ground:
            handleGround(ch)
        case .escape:
            handleEscape(ch)
        case .charset:
            parseState = .ground
        case .csi:
            handleCSI(ch)
        case .osc:
            handleOSC(ch)
        case .oscEscape:
            if ch == "\\" {
                finishOSC()
            }
            parseState = .ground
        }
    }

    private func handleGround(_ ch: Character) {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            putPrintable(ch)
            return
        }
        switch scalar.value {
        case 0x1B: // ESC
            parseState = .escape
        case 0x07: // BEL
            break
        case 0x08: // BS
            wrapPending = false
            if cursorCol > 0 { cursorCol -= 1 }
        case 0x09: // TAB
            wrapPending = false
            let nextTab = ((cursorCol / 8) + 1) * 8
            cursorCol = min(cols - 1, nextTab)
        case 0x0A, 0x0B, 0x0C: // LF / VT / FF
            lineFeed()
        case 0x0D: // CR
            wrapPending = false
            cursorCol = 0
        case 0x00...0x1F, 0x7F:
            break
        default:
            putPrintable(ch)
        }
    }

    private func handleEscape(_ ch: Character) {
        switch ch {
        case "[":
            csiBuffer = ""
            parseState = .csi
        case "]":
            oscBuffer = ""
            parseState = .osc
        case "(", ")", "*", "+":
            parseState = .charset
        case "7":
            savedCursor = (cursorRow, cursorCol, currentAttrs)
            parseState = .ground
        case "8":
            if let saved = savedCursor {
                cursorRow = min(saved.row, rows - 1)
                cursorCol = min(saved.col, cols - 1)
                currentAttrs = saved.attrs
                wrapPending = false
            }
            parseState = .ground
        case "D": // IND
            lineFeed()
            parseState = .ground
        case "E": // NEL
            cursorCol = 0
            lineFeed()
            parseState = .ground
        case "M": // RI (Reverse Index)
            reverseIndex()
            parseState = .ground
        case "c": // RIS
            reset()
        default:
            parseState = .ground
        }
    }

    private func handleCSI(_ ch: Character) {
        guard let scalar = ch.unicodeScalars.first else {
            parseState = .ground
            return
        }
        let v = scalar.value
        if v >= 0x40 && v <= 0x7E {
            dispatchCSI(final: ch, paramsRaw: csiBuffer)
            csiBuffer = ""
            parseState = .ground
        } else if v == 0x1B {
            csiBuffer = ""
            parseState = .escape
        } else {
            if csiBuffer.count < 128 {
                csiBuffer.append(ch)
            }
        }
    }

    private func handleOSC(_ ch: Character) {
        if ch == "\u{07}" {
            finishOSC()
            parseState = .ground
        } else if ch == "\u{1B}" {
            parseState = .oscEscape
        } else if oscBuffer.count < 1024 {
            oscBuffer.append(ch)
        }
    }

    private func finishOSC() {
        let content = oscBuffer
        oscBuffer = ""
        guard let sep = content.firstIndex(of: ";") else { return }
        let code = String(content[..<sep])
        let value = String(content[content.index(after: sep)...])

        switch code {
        case "0", "2":
            title = value
            onTitleChanged?(value)
        case "7":
            if let url = URL(string: value), url.isFileURL {
                let resolved = url.standardized
                reportedWorkingDirectory = resolved
                onWorkingDirectoryChanged?(resolved)
            }
        default:
            break
        }
    }

    // MARK: - CSI Dispatcher

    private func dispatchCSI(final: Character, paramsRaw: String) {
        // Ignore private sequences starting with '<', '=', '>' (e.g. modifyOtherKeys ESC[>4;2m,
        // Kitty keyboard protocol ESC[>1u) or containing CSI intermediate bytes (0x20...0x2F, e.g. DECSCUSR ESC[2 q).
        if let first = paramsRaw.first, first == "<" || first == "=" || first == ">" {
            return
        }
        if paramsRaw.unicodeScalars.contains(where: { $0.value >= 0x20 && $0.value <= 0x2F }) {
            return
        }

        let isPrivate = paramsRaw.hasPrefix("?")
        let stripped = isPrivate ? String(paramsRaw.dropFirst()) : paramsRaw
        let cleanParams = stripped.filter { $0.isNumber || $0 == ";" }
        let params: [Int] = cleanParams.isEmpty
            ? []
            : cleanParams.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }

        func param(_ index: Int, default defaultVal: Int) -> Int {
            guard index < params.count, params[index] > 0 else { return defaultVal }
            return params[index]
        }

        if isPrivate {
            switch final {
            case "h":
                for p in params { setPrivateMode(p, enabled: true) }
            case "l":
                for p in params { setPrivateMode(p, enabled: false) }
            default:
                break
            }
            return
        }

        switch final {
        case "A": // CUU
            wrapPending = false
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1))
        case "B": // CUD
            wrapPending = false
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1))
        case "C": // CUF
            wrapPending = false
            cursorCol = min(cols - 1, cursorCol + param(0, default: 1))
        case "D": // CUB
            wrapPending = false
            cursorCol = max(0, cursorCol - param(0, default: 1))
        case "E": // CNL
            wrapPending = false
            cursorCol = 0
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1))
        case "F": // CPL
            wrapPending = false
            cursorCol = 0
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1))
        case "G": // CHA
            wrapPending = false
            cursorCol = max(0, min(cols - 1, param(0, default: 1) - 1))
        case "d": // VPA
            wrapPending = false
            cursorRow = max(0, min(rows - 1, param(0, default: 1) - 1))
        case "H", "f": // CUP / HVP
            wrapPending = false
            cursorRow = max(0, min(rows - 1, param(0, default: 1) - 1))
            cursorCol = max(0, min(cols - 1, param(1, default: 1) - 1))
        case "J": // ED
            let mode = params.first ?? 0
            eraseDisplay(mode: mode)
        case "K": // EL
            let mode = params.first ?? 0
            eraseLine(mode: mode)
        case "L": // IL
            insertLines(param(0, default: 1))
        case "M": // DL
            deleteLines(param(0, default: 1))
        case "P": // DCH
            deleteChars(param(0, default: 1))
        case "@": // ICH
            insertChars(param(0, default: 1))
        case "X": // ECH
            let n = param(0, default: 1)
            let end = min(cols, cursorCol + n)
            let blank = blankCellWithBackground()
            clearIntersectingWideChars(inRow: cursorRow, range: cursorCol..<end, replacement: blank)
            for c in cursorCol..<end {
                grid[cursorRow][c] = blank
            }
        case "S": // SU
            scrollUp(lines: param(0, default: 1))
        case "T": // SD
            scrollDown(lines: param(0, default: 1))
        case "r": // DECSTBM
            let top = max(0, param(0, default: 1) - 1)
            let bottom = min(rows - 1, param(1, default: rows) - 1)
            if top < bottom {
                scrollTop = top
                scrollBottom = bottom
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = 0
            cursorCol = 0
            wrapPending = false
        case "s":
            savedCursor = (cursorRow, cursorCol, currentAttrs)
        case "u":
            if let saved = savedCursor {
                cursorRow = min(saved.row, rows - 1)
                cursorCol = min(saved.col, cols - 1)
                currentAttrs = saved.attrs
                wrapPending = false
            }
        case "m": // SGR
            applySGR(params.isEmpty ? [0] : params)
        case "n": // DSR
            if params.first == 6 {
                let response = "\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R"
                if let data = response.data(using: .utf8) {
                    onWriteBack?(data)
                }
            }
        default:
            break
        }
    }

    private func setPrivateMode(_ mode: Int, enabled: Bool) {
        switch mode {
        case 1:
            applicationCursorKeys = enabled
        case 25:
            cursorVisible = enabled
        case 47, 1047, 1049:
            if enabled {
                if !isUsingAlternateScreen {
                    savedMainGrid = grid
                    savedMainCursor = (cursorRow, cursorCol)
                    isUsingAlternateScreen = true
                    grid = Self.makeBlankGrid(rows: rows, cols: cols)
                    cursorRow = 0
                    cursorCol = 0
                    scrollTop = 0
                    scrollBottom = rows - 1
                    wrapPending = false
                }
            } else {
                if isUsingAlternateScreen {
                    isUsingAlternateScreen = false
                    if let saved = savedMainGrid {
                        grid = saved
                        savedMainGrid = nil
                        resizeGridToCurrentDimensions()
                    }
                    cursorRow = min(savedMainCursor.row, rows - 1)
                    cursorCol = min(savedMainCursor.col, cols - 1)
                    scrollTop = 0
                    scrollBottom = rows - 1
                    wrapPending = false
                }
            }
        case 2004:
            bracketedPasteMode = enabled
        default:
            break
        }
    }

    private func resizeGridToCurrentDimensions() {
        while grid.count < rows {
            grid.append(Self.makeBlankRow(cols: cols))
        }
        if grid.count > rows {
            grid.removeLast(grid.count - rows)
        }
        for r in 0..<grid.count {
            if grid[r].count < cols {
                grid[r].append(contentsOf: Array(repeating: TerminalCell.blank, count: cols - grid[r].count))
            } else if grid[r].count > cols {
                grid[r].removeLast(grid[r].count - cols)
                if let last = grid[r].last, last.width == 2 {
                    grid[r][grid[r].count - 1] = TerminalCell.blank
                }
            }
        }
    }

    // MARK: - SGR Parsing

    private func applySGR(_ params: [Int]) {
        var i = 0
        while i < params.count {
            let code = params[i]
            switch code {
            case 0:
                currentAttrs = TerminalCellAttributes()
            case 1:
                currentAttrs.bold = true
            case 4:
                currentAttrs.underline = true
            case 7:
                currentAttrs.inverse = true
            case 22:
                currentAttrs.bold = false
            case 24:
                currentAttrs.underline = false
            case 27:
                currentAttrs.inverse = false
            case 30...37:
                currentAttrs.fg = .ansi(UInt8(code - 30))
            case 38:
                if i + 2 < params.count && params[i + 1] == 5 {
                    currentAttrs.fg = .palette256(UInt8(clamping: params[i + 2]))
                    i += 2
                } else if i + 4 < params.count && params[i + 1] == 2 {
                    currentAttrs.fg = .rgb(
                        UInt8(clamping: params[i + 2]),
                        UInt8(clamping: params[i + 3]),
                        UInt8(clamping: params[i + 4])
                    )
                    i += 4
                }
            case 39:
                currentAttrs.fg = .defaultForeground
            case 40...47:
                currentAttrs.bg = .ansi(UInt8(code - 40))
            case 48:
                if i + 2 < params.count && params[i + 1] == 5 {
                    currentAttrs.bg = .palette256(UInt8(clamping: params[i + 2]))
                    i += 2
                } else if i + 4 < params.count && params[i + 1] == 2 {
                    currentAttrs.bg = .rgb(
                        UInt8(clamping: params[i + 2]),
                        UInt8(clamping: params[i + 3]),
                        UInt8(clamping: params[i + 4])
                    )
                    i += 4
                }
            case 49:
                currentAttrs.bg = .defaultBackground
            case 90...97:
                currentAttrs.fg = .ansi(UInt8(code - 90 + 8))
            case 100...107:
                currentAttrs.bg = .ansi(UInt8(code - 100 + 8))
            default:
                break
            }
            i += 1
        }
    }

    // MARK: - Screen Operations

    private func blankCellWithBackground() -> TerminalCell {
        var attrs = TerminalCellAttributes()
        attrs.bg = currentAttrs.bg
        return TerminalCell(char: " ", attrs: attrs, width: 1)
    }

    /// Clears any wide-character partner cell lying just outside `range` when
    /// `range` cuts into a wide character at its leading or trailing boundary.
    private func clearIntersectingWideChars(
        inRow row: Int,
        range: Range<Int>,
        replacement: TerminalCell
    ) {
        guard row >= 0, row < grid.count else { return }
        let rowCount = grid[row].count
        let lo = max(0, min(range.lowerBound, rowCount))
        let hi = max(lo, min(range.upperBound, rowCount))
        guard lo < hi else { return }

        if grid[row][lo].width == 0, lo > 0 {
            grid[row][lo - 1] = replacement
        }
        if grid[row][hi - 1].width == 2, hi < rowCount {
            grid[row][hi] = replacement
        }
    }

    private func putPrintable(_ ch: Character) {
        let charWidth: Int = Self.isWideCharacter(ch) ? 2 : 1

        if wrapPending {
            wrapPending = false
            cursorCol = 0
            lineFeed()
        }

        if charWidth == 2 && cursorCol >= cols - 1 {
            let blank = blankCellWithBackground()
            clearIntersectingWideChars(inRow: cursorRow, range: cursorCol..<(cursorCol + 1), replacement: blank)
            grid[cursorRow][cursorCol] = blank
            cursorCol = 0
            lineFeed()
        }

        // Clear all existing wide characters intersecting the entire target write span.
        let spanEnd = min(cols, cursorCol + charWidth)
        clearIntersectingWideChars(inRow: cursorRow, range: cursorCol..<spanEnd, replacement: TerminalCell.blank)

        grid[cursorRow][cursorCol] = TerminalCell(char: ch, attrs: currentAttrs, width: UInt8(charWidth))
        if charWidth == 2 && cursorCol + 1 < cols {
            grid[cursorRow][cursorCol + 1] = TerminalCell(char: " ", attrs: currentAttrs, width: 0)
        }

        if cursorCol + charWidth >= cols {
            cursorCol = cols - 1
            wrapPending = true
        } else {
            cursorCol += charWidth
        }
    }

    private func lineFeed() {
        wrapPending = false
        if cursorRow == scrollBottom {
            scrollUp(lines: 1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        wrapPending = false
        if cursorRow == scrollTop {
            scrollDown(lines: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUp(lines count: Int) {
        let n = min(count, scrollBottom - scrollTop + 1)
        guard n > 0 else { return }
        for _ in 0..<n {
            let removed = grid.remove(at: scrollTop)
            if !isUsingAlternateScreen && scrollTop == 0 && scrollBottom == rows - 1 {
                scrollback.append(removed)
            }
            grid.insert(Self.makeBlankRow(cols: cols), at: scrollBottom)
        }
    }

    private func scrollDown(lines count: Int) {
        let n = min(count, scrollBottom - scrollTop + 1)
        guard n > 0 else { return }
        for _ in 0..<n {
            grid.remove(at: scrollBottom)
            grid.insert(Self.makeBlankRow(cols: cols), at: scrollTop)
        }
    }

    private func insertLines(_ count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        let n = min(count, scrollBottom - cursorRow + 1)
        for _ in 0..<n {
            grid.remove(at: scrollBottom)
            grid.insert(Self.makeBlankRow(cols: cols), at: cursorRow)
        }
    }

    private func deleteLines(_ count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        let n = min(count, scrollBottom - cursorRow + 1)
        for _ in 0..<n {
            grid.remove(at: cursorRow)
            grid.insert(Self.makeBlankRow(cols: cols), at: scrollBottom)
        }
    }

    private func insertChars(_ count: Int) {
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = blankCellWithBackground()
        if grid[cursorRow][cursorCol].width == 0, cursorCol > 0 {
            grid[cursorRow][cursorCol - 1] = blank
            grid[cursorRow][cursorCol] = blank
        }
        grid[cursorRow].insert(contentsOf: Array(repeating: blank, count: n), at: cursorCol)
        grid[cursorRow].removeLast(n)
        if grid[cursorRow][cols - 1].width == 2 {
            grid[cursorRow][cols - 1] = blank
        }
    }

    private func deleteChars(_ count: Int) {
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = blankCellWithBackground()
        clearIntersectingWideChars(inRow: cursorRow, range: cursorCol..<(cursorCol + n), replacement: blank)
        grid[cursorRow].removeSubrange(cursorCol..<(cursorCol + n))
        grid[cursorRow].append(contentsOf: Array(repeating: blank, count: n))
    }

    private func eraseDisplay(mode: Int) {
        switch mode {
        case 0:
            eraseLine(mode: 0)
            if cursorRow + 1 < rows {
                for r in (cursorRow + 1)..<rows {
                    grid[r] = Array(repeating: blankCellWithBackground(), count: cols)
                }
            }
        case 1:
            for r in 0..<cursorRow {
                grid[r] = Array(repeating: blankCellWithBackground(), count: cols)
            }
            eraseLine(mode: 1)
        case 2:
            for r in 0..<rows {
                grid[r] = Array(repeating: blankCellWithBackground(), count: cols)
            }
        case 3:
            scrollback.removeAll()
            for r in 0..<rows {
                grid[r] = Array(repeating: blankCellWithBackground(), count: cols)
            }
        default:
            break
        }
    }

    private func eraseLine(mode: Int) {
        switch mode {
        case 0:
            let blank = blankCellWithBackground()
            clearIntersectingWideChars(inRow: cursorRow, range: cursorCol..<cols, replacement: blank)
            for c in cursorCol..<cols {
                grid[cursorRow][c] = blank
            }
        case 1:
            let end = min(cursorCol, cols - 1) + 1
            let blank = blankCellWithBackground()
            clearIntersectingWideChars(inRow: cursorRow, range: 0..<end, replacement: blank)
            for c in 0..<end {
                grid[cursorRow][c] = blank
            }
        case 2:
            grid[cursorRow] = Array(repeating: blankCellWithBackground(), count: cols)
        default:
            break
        }
    }

    private static func isWideCharacter(_ ch: Character) -> Bool {
        if ch.unicodeScalars.contains(where: { $0.value == 0xFE0F }) {
            return true
        }
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        if v < 0x1100 { return false }
        return (0x1100...0x115F).contains(v)
            || (0x231A...0x231B).contains(v)
            || (0x23E9...0x23EC).contains(v)
            || v == 0x23F0 || v == 0x23F3
            || (0x25FD...0x25FE).contains(v)
            || (0x2614...0x2615).contains(v)
            || (0x2648...0x2653).contains(v)
            || v == 0x267F || v == 0x2693 || v == 0x26A1
            || (0x26AA...0x26AB).contains(v)
            || (0x26BD...0x26BE).contains(v)
            || (0x26C4...0x26C5).contains(v)
            || v == 0x26CE || v == 0x26D4 || v == 0x26EA
            || (0x26F2...0x26F3).contains(v)
            || v == 0x26F5 || v == 0x26FA || v == 0x26FD
            || v == 0x2705 || (0x270A...0x270B).contains(v)
            || v == 0x2728 || v == 0x274C || v == 0x274E
            || (0x2753...0x2755).contains(v) || v == 0x2757
            || (0x2795...0x2797).contains(v)
            || v == 0x27B0 || v == 0x27BF
            || (0x2B1B...0x2B1C).contains(v) || v == 0x2B50 || v == 0x2B55
            || (0x2E80...0x9FFF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE19).contains(v)
            || (0xFE30...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F000...0x1FAFF).contains(v)
            || (0x20000...0x2FFFD).contains(v)
    }
}

// MARK: - POSIX PTY Process Controller

final class PTYProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "dev.swiftflash.pty.io", qos: .userInitiated)
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var isWriteSourceResumed = false
    private var pendingWriteBuffer = Data()
    private var isClosed = false

    var onOutput: (@Sendable (Data) -> Void)?
    var onExit: (@Sendable (Int32) -> Void)?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isClosed && masterFD >= 0 && childPID > 0
    }

    var activePID: pid_t {
        lock.lock()
        defer { lock.unlock() }
        return (!isClosed && masterFD >= 0) ? childPID : -1
    }

    /// Returns true if a foreground child process group other than the login shell is attached to the PTY.
    var hasActiveForegroundProcess: Bool {
        lock.lock()
        let fd = masterFD
        let shellPID = childPID
        let closed = isClosed
        lock.unlock()
        guard !closed, fd >= 0, shellPID > 0 else { return false }
        let fgPGID = tcgetpgrp(fd)
        return fgPGID > 0 && fgPGID != shellPID
    }

    func start(workingDirectory: URL, cols: Int, rows: Int) throws {
        stop()

        var ws = winsize(
            ws_row: UInt16(clamping: max(4, rows)),
            ws_col: UInt16(clamping: max(20, cols)),
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        var fd: Int32 = -1
        let shellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        } ?? "/bin/zsh"

        let envDict = ToolchainEnvironment.augmentedEnvironment(extraVariables: [
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "LANG": ProcessInfo.processInfo.environment["LANG"] ?? "en_US.UTF-8",
            "LC_ALL": ProcessInfo.processInfo.environment["LC_ALL"] ?? "en_US.UTF-8",
            "TERM_PROGRAM": "SwiftFlash"
        ])
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        let shellName = URL(fileURLWithPath: shellPath).lastPathComponent
        let argvStrings = ["-\(shellName)"]

        // Pre-allocate C strings before forkpty so child never touches Swift heap/locks.
        let cShell = strdup(shellPath)
        let cDir = strdup(workingDirectory.path)
        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]

        defer {
            free(cShell)
            free(cDir)
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        let pid = forkpty(&fd, nil, nil, &ws)
        if pid < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        if pid == 0 {
            // Child process: async-signal-safe calls only.
            if let cDir {
                _ = chdir(cDir)
            }
            if let cShell {
                execve(cShell, cArgv, cEnvp)
            }
            _exit(127)
        }

        // Parent process: mark FD_CLOEXEC so spawned tools/LSPs never inherit master PTY fd.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let rSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        rSource.setEventHandler { [weak self] in
            self?.readAvailableBytes()
        }
        rSource.setCancelHandler { [fd] in
            Darwin.close(fd)
        }

        let wSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        wSource.setEventHandler { [weak self] in
            self?.drainWriteBufferOnIOQueue()
        }

        lock.lock()
        masterFD = fd
        childPID = pid
        isClosed = false
        pendingWriteBuffer.removeAll(keepingCapacity: true)
        readSource = rSource
        writeSource = wSource
        isWriteSourceResumed = false
        lock.unlock()

        rSource.resume()
    }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let closed = self.isClosed
            let fd = self.masterFD
            if !closed && fd >= 0 {
                self.pendingWriteBuffer.append(data)
            }
            self.lock.unlock()
            guard !closed, fd >= 0 else { return }
            self.drainWriteBufferOnIOQueue()
        }
    }

    private func drainWriteBufferOnIOQueue() {
        while true {
            lock.lock()
            guard !isClosed, masterFD >= 0 else {
                pendingWriteBuffer.removeAll(keepingCapacity: false)
                if isWriteSourceResumed {
                    isWriteSourceResumed = false
                    writeSource?.suspend()
                }
                lock.unlock()
                return
            }

            guard !pendingWriteBuffer.isEmpty else {
                if isWriteSourceResumed {
                    isWriteSourceResumed = false
                    writeSource?.suspend()
                }
                lock.unlock()
                return
            }

            let fd = masterFD
            let chunk = pendingWriteBuffer
            lock.unlock()

            let writeResult: (written: Int, err: Int32) = chunk.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return (chunk.count, 0) }
                let n = Darwin.write(fd, base, chunk.count)
                return n >= 0 ? (n, 0) : (-1, errno)
            }

            if writeResult.written > 0 {
                lock.lock()
                let removeCount = min(writeResult.written, pendingWriteBuffer.count)
                if removeCount > 0 {
                    pendingWriteBuffer.removeFirst(removeCount)
                }
                lock.unlock()
                continue
            } else if writeResult.err == EINTR {
                continue
            } else if writeResult.err == EAGAIN || writeResult.err == EWOULDBLOCK {
                // Kernel PTY input buffer full: resume writeSource and yield ioQueue immediately
                // so readSource keeps draining child echo and avoids circular deadlock.
                lock.lock()
                if !isClosed, let wSource = writeSource, !isWriteSourceResumed {
                    isWriteSourceResumed = true
                    wSource.resume()
                }
                lock.unlock()
                return
            } else {
                lock.lock()
                pendingWriteBuffer.removeAll(keepingCapacity: false)
                if isWriteSourceResumed {
                    isWriteSourceResumed = false
                    writeSource?.suspend()
                }
                lock.unlock()
                return
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        lock.lock()
        let fd = masterFD
        let pid = childPID
        let closed = isClosed
        var ws = winsize(
            ws_row: UInt16(clamping: max(4, rows)),
            ws_col: UInt16(clamping: max(20, cols)),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        if !closed, fd >= 0 {
            _ = ioctl(fd, TIOCSWINSZ, &ws)
        }
        lock.unlock()
        guard !closed, fd >= 0 else { return }

        if pid > 0 {
            _ = kill(-pid, SIGWINCH)
        }
    }

    func stop() {
        lock.lock()
        let pid = childPID
        let rSource = readSource
        let wSource = writeSource
        let wasWriteResumed = isWriteSourceResumed
        let alreadyClosed = isClosed
        isClosed = true
        childPID = -1
        masterFD = -1
        readSource = nil
        writeSource = nil
        isWriteSourceResumed = false
        pendingWriteBuffer.removeAll(keepingCapacity: false)
        // Balance suspend/resume while holding `lock` so drainWriteBufferOnIOQueue cannot race.
        if let wSource {
            if !wasWriteResumed {
                wSource.resume()
            }
            wSource.cancel()
        }
        lock.unlock()

        guard !alreadyClosed || rSource != nil || wSource != nil || pid > 0 else { return }
        rSource?.cancel()

        if pid > 0 {
            _ = kill(-pid, SIGHUP)
            ProcessRunner.terminateProcessTree(rootPID: pid)
            // Reap asynchronously with a 300ms grace window + SIGKILL fallback so no <defunct> zombies leak.
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                let deadline = Date().addingTimeInterval(0.3)
                while Date() < deadline {
                    let reaped = waitpid(pid, &status, WNOHANG)
                    if reaped == pid || reaped < 0 {
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.025)
                }
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
        }
    }

    private func readAvailableBytes() {
        lock.lock()
        let fd = masterFD
        let closed = isClosed
        lock.unlock()
        guard !closed, fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 16_384)
        var totalRead = 0
        let maxBytesPerBurst = 65_536

        while totalRead < maxBytesPerBurst {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                totalRead += count
                let chunk = Data(buffer[0..<count])
                onOutput?(chunk)
            } else if count == 0 {
                handleProcessExit()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                handleProcessExit()
                return
            }
        }
    }

    private func handleProcessExit() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let pid = childPID
        let rSource = readSource
        let wSource = writeSource
        let wasWriteResumed = isWriteSourceResumed
        childPID = -1
        masterFD = -1
        readSource = nil
        writeSource = nil
        isWriteSourceResumed = false
        pendingWriteBuffer.removeAll(keepingCapacity: false)
        lock.unlock()

        if let wSource {
            if !wasWriteResumed {
                wSource.resume()
            }
            wSource.cancel()
        }
        rSource?.cancel()
        var exitCode: Int32 = 0
        if pid > 0 {
            var status: Int32 = 0
            if waitpid(pid, &status, 0) > 0 {
                if (status & 0x7F) == 0 {
                    exitCode = (status >> 8) & 0xFF
                } else {
                    exitCode = 128 + (status & 0x7F)
                }
            }
        }
        onExit?(exitCode)
    }

    deinit {
        stop()
    }
}

// MARK: - PTY Terminal Tab Session

@MainActor
final class PTYTerminalTabSession: Identifiable, ObservableObject {
    let id = UUID()
    @Published var title: String
    @Published var isCustomTitle: Bool = false
    @Published var currentDirectory: URL
    @Published var isAlive: Bool = false
    @Published var lastExitCode: Int32? = nil
    @Published var renderTick: UInt64 = 0

    // C3: Terminal inline search state
    @Published var isSearchVisible: Bool = false
    @Published var searchQuery: String = ""
    @Published var searchCaseSensitive: Bool = false
    @Published var searchMatches: [TerminalSearchMatch] = [] {
        didSet {
            searchMatchIndex = TerminalSearchMatchIndex(matches: searchMatches)
        }
    }
    private(set) var searchMatchIndex = TerminalSearchMatchIndex()
    @Published var activeSearchIndex: Int = 0
    @Published var searchFocusNonce: Int = 0
    @Published var scrollToBottomNonce: Int = 0
    @Published var restoreTerminalFocusNonce: Int = 0
    /// Preserves viewport scrollback offset when a session moves between panel and editor tab.
    var scrollOffsetRows: Int = 0

    let emulator: VT100TerminalEmulator
    private let pty = PTYProcessController()
    private var hasStarted = false
    var hasStartedProcess: Bool { hasStarted }
    var childPID: pid_t { pty.activePID }
    var hasActiveForegroundTask: Bool { pty.hasActiveForegroundProcess }
    private var generation: UInt64 = 0
    private var pendingOutputBuffer = Data()
    private var outputFlushTask: Task<Void, Never>?

    init(workingDirectory: URL, title: String? = nil) {
        self.currentDirectory = workingDirectory.standardized
        self.title = title ?? workingDirectory.lastPathComponent
        self.isCustomTitle = (title != nil)
        self.emulator = VT100TerminalEmulator(cols: 100, rows: 24)

        emulator.onWriteBack = { [weak pty] data in
            pty?.write(data)
        }
        emulator.onTitleChanged = { [weak self] newTitle in
            let cleaned = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isCustomTitle else { return }
                self.title = cleaned
            }
        }
        emulator.onWorkingDirectoryChanged = { [weak self] newURL in
            Task { @MainActor [weak self] in
                self?.currentDirectory = newURL
            }
        }
    }

    func rename(to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        title = trimmed
        isCustomTitle = true
    }

    func clearScrollback() {
        emulator.clearScrollback()
        if isSearchVisible { updateSearchMatches() }
        renderTick &+= 1
    }

    func scrollToBottom() {
        scrollToBottomNonce &+= 1
    }

    func openSearch() {
        isSearchVisible = true
        searchFocusNonce &+= 1
        updateSearchMatches()
    }

    func closeSearch() {
        isSearchVisible = false
        searchMatches = []
        activeSearchIndex = 0
        restoreTerminalFocusNonce &+= 1
        renderTick &+= 1
    }

    func updateSearchMatches() {
        guard !searchQuery.isEmpty else {
            searchMatches = []
            activeSearchIndex = 0
            renderTick &+= 1
            return
        }
        searchMatches = emulator.search(query: searchQuery, caseSensitive: searchCaseSensitive)
        if searchMatches.isEmpty {
            activeSearchIndex = 0
        } else if activeSearchIndex >= searchMatches.count {
            activeSearchIndex = searchMatches.count - 1
        }
        renderTick &+= 1
    }

    func nextSearchMatch() {
        guard !searchMatches.isEmpty else { return }
        activeSearchIndex = (activeSearchIndex + 1) % searchMatches.count
        renderTick &+= 1
    }

    func previousSearchMatch() {
        guard !searchMatches.isEmpty else { return }
        activeSearchIndex = (activeSearchIndex - 1 + searchMatches.count) % searchMatches.count
        renderTick &+= 1
    }

    private func bindPTYCallbacks(forGeneration expectedGen: UInt64) {
        pty.onOutput = { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                self.pendingOutputBuffer.append(data)
                if self.outputFlushTask == nil {
                    self.outputFlushTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 12_000_000)
                        guard let self, !Task.isCancelled else { return }
                        self.outputFlushTask = nil
                        guard self.generation == expectedGen else { return }
                        self.flushPendingOutput()
                    }
                }
            }
        }
        pty.onExit = { [weak self] code in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                self.flushPendingOutput()
                self.isAlive = false
                self.lastExitCode = code
                let msg = "\r\n\u{1B}[33m" + L10n("terminal.exitCodeFormat", Int(code)) + "\u{1B}[0m\r\n"
                self.emulator.feed(string: msg)
                self.renderTick &+= 1
            }
        }
    }

    private func flushPendingOutput() {
        guard !pendingOutputBuffer.isEmpty else { return }
        let chunk = pendingOutputBuffer
        pendingOutputBuffer.removeAll(keepingCapacity: true)
        emulator.feed(chunk)
        renderTick &+= 1
    }

    func startIfNeeded(cols: Int = 100, rows: Int = 24) {
        guard !hasStarted else { return }
        hasStarted = true
        restart(cols: cols, rows: rows)
    }

    func restart(in directory: URL? = nil, cols: Int? = nil, rows: Int? = nil) {
        if let directory {
            currentDirectory = directory.standardized
            title = directory.lastPathComponent
        }
        generation &+= 1
        let activeGen = generation
        outputFlushTask?.cancel()
        outputFlushTask = nil
        pendingOutputBuffer.removeAll(keepingCapacity: true)

        let targetCols = cols ?? emulator.cols
        let targetRows = rows ?? emulator.rows
        emulator.resize(cols: targetCols, rows: targetRows)
        bindPTYCallbacks(forGeneration: activeGen)
        do {
            try pty.start(workingDirectory: currentDirectory, cols: targetCols, rows: targetRows)
            isAlive = true
            lastExitCode = nil
            renderTick &+= 1
        } catch {
            isAlive = false
            lastExitCode = -1
            emulator.feed(string: "\u{1B}[31m" + L10n("terminal.failedExecuteFormat", error.localizedDescription) + "\u{1B}[0m\r\n")
            renderTick &+= 1
        }
    }

    func sendInput(_ data: Data) {
        if !isAlive {
            restart()
        }
        pty.write(data)
    }

    func sendCommand(_ command: String) {
        startIfNeeded()
        if !isAlive {
            restart()
        }
        let payload = command.hasSuffix("\n") ? command : command + "\r"
        if let data = payload.data(using: .utf8) {
            pty.write(data)
        }
    }

    func clearScreen() {
        emulator.reset()
        renderTick &+= 1
        if isAlive {
            pty.write(Data([0x0C])) // Ctrl+L to redraw shell prompt cleanly
        }
    }

    func resize(cols: Int, rows: Int) {
        emulator.resize(cols: cols, rows: rows)
        if isAlive {
            pty.resize(cols: cols, rows: rows)
        }
        renderTick &+= 1
    }

    func shutdown() {
        generation &+= 1
        outputFlushTask?.cancel()
        outputFlushTask = nil
        pendingOutputBuffer.removeAll(keepingCapacity: false)
        pty.stop()
        isAlive = false
    }
}

// MARK: - Multi-Tab Terminal Manager (with Stable 2-Pane Split)

enum TerminalSplitAxis: String, Codable, Equatable, Sendable {
    case single
    case horizontal // left / right
    case vertical   // top / bottom
}

enum TerminalSplitPane: Equatable, Sendable {
    case primary
    case secondary
}

@MainActor
final class TerminalTabManager: ObservableObject {
    @Published var tabs: [PTYTerminalTabSession] = []
    @Published var activeTabID: UUID?

    // C2: Stable 2-pane split layout
    @Published var splitAxis: TerminalSplitAxis = .single
    @Published var splitRatio: CGFloat = 0.5
    @Published var secondarySession: PTYTerminalTabSession? = nil
    @Published var focusedPane: TerminalSplitPane = .primary
    /// Guard flag raised while relocating the live terminal view between panel and editor tab.
    /// Prevents accidental creation of a replacement shell during view re-parenting.
    @Published var isRelocating: Bool = false

    var activeTab: PTYTerminalTabSession? {
        if let activeTabID, let found = tabs.first(where: { $0.id == activeTabID }) {
            return found
        }
        return tabs.first
    }

    var focusedSession: PTYTerminalTabSession? {
        if splitAxis != .single, focusedPane == .secondary, let secondarySession {
            return secondarySession
        }
        return activeTab
    }

    init(workingDirectory: URL) {
        let initial = PTYTerminalTabSession(workingDirectory: workingDirectory)
        self.tabs = [initial]
        self.activeTabID = initial.id
    }

    @discardableResult
    func createTab(in directory: URL, title: String? = nil) -> PTYTerminalTabSession {
        if isRelocating, let existing = activeTab {
            return existing
        }
        let tab = PTYTerminalTabSession(workingDirectory: directory, title: title)
        tabs.append(tab)
        activeTabID = tab.id
        focusedPane = .primary
        return tab
    }

    @discardableResult
    func duplicateTabDirectory(id: UUID, fallbackDirectory: URL) -> PTYTerminalTabSession {
        let dir = tabs.first(where: { $0.id == id })?.currentDirectory ?? fallbackDirectory
        return createTab(in: dir)
    }

    func renameTab(id: UUID, to newTitle: String) {
        tabs.first(where: { $0.id == id })?.rename(to: newTitle)
    }

    func moveTab(id: UUID, to targetID: UUID) {
        guard let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == targetID }),
              from != to else { return }
        let moved = tabs.remove(at: from)
        tabs.insert(moved, at: to)
    }

    func closeTab(id: UUID, fallbackDirectory: URL, confirmActiveTask: Bool = false) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        if confirmActiveTask && tabs[idx].hasActiveForegroundTask {
            guard Self.confirmClosingActiveTerminal(title: tabs[idx].title) else { return }
        }
        tabs[idx].shutdown()
        tabs.remove(at: idx)
        if tabs.isEmpty {
            let fresh = PTYTerminalTabSession(workingDirectory: fallbackDirectory)
            tabs = [fresh]
            activeTabID = fresh.id
        } else if activeTabID == id {
            activeTabID = tabs[min(idx, tabs.count - 1)].id
        }
    }

    func closeOtherTabs(keeping keepID: UUID, fallbackDirectory: URL) {
        let toClose = tabs.filter { $0.id != keepID }
        if toClose.contains(where: \.hasActiveForegroundTask) {
            guard Self.confirmClosingActiveTerminal(title: "\(toClose.count)") else { return }
        }
        for tab in toClose {
            tab.shutdown()
        }
        tabs.removeAll { $0.id != keepID }
        if tabs.isEmpty {
            let fresh = PTYTerminalTabSession(workingDirectory: fallbackDirectory)
            tabs = [fresh]
            activeTabID = fresh.id
        } else {
            activeTabID = keepID
        }
    }

    func closeAllTabs(fallbackDirectory: URL) {
        if tabs.contains(where: \.hasActiveForegroundTask) || (secondarySession?.hasActiveForegroundTask == true) {
            guard Self.confirmClosingActiveTerminal(title: L10n("terminal.allTabs")) else { return }
        }
        for tab in tabs { tab.shutdown() }
        closeSecondarySplit(confirmActiveTask: false)
        let fresh = PTYTerminalTabSession(workingDirectory: fallbackDirectory)
        tabs = [fresh]
        activeTabID = fresh.id
    }

    // C2: Dual split operations
    func splitTerminal(axis: TerminalSplitAxis, fallbackDirectory: URL) {
        guard axis != .single else {
            closeSecondarySplit(confirmActiveTask: false)
            return
        }
        let dir = focusedSession?.currentDirectory ?? fallbackDirectory
        if secondarySession == nil {
            secondarySession = PTYTerminalTabSession(workingDirectory: dir)
        }
        splitAxis = axis
        focusedPane = .secondary
    }

    func closeSecondarySplit(confirmActiveTask: Bool = true) {
        if confirmActiveTask, let sec = secondarySession, sec.hasActiveForegroundTask {
            guard Self.confirmClosingActiveTerminal(title: sec.title) else { return }
        }
        secondarySession?.shutdown()
        secondarySession = nil
        splitAxis = .single
        focusedPane = .primary
    }

    func closeFocusedPane(fallbackDirectory: URL) {
        if splitAxis != .single && focusedPane == .secondary {
            closeSecondarySplit(confirmActiveTask: true)
        } else if let id = activeTabID {
            if splitAxis != .single, let sec = secondarySession {
                // Promote secondary pane into primary so closing the last split restores cleanly.
                tabs.first(where: { $0.id == id })?.shutdown()
                tabs.removeAll { $0.id == id }
                tabs.insert(sec, at: 0)
                activeTabID = sec.id
                secondarySession = nil
                splitAxis = .single
                focusedPane = .primary
            } else {
                closeTab(id: id, fallbackDirectory: fallbackDirectory, confirmActiveTask: true)
            }
        }
    }

    private static func confirmClosingActiveTerminal(title: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n("terminal.closeActive.titleFormat", title)
        alert.informativeText = L10n("terminal.closeActive.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("terminal.closeActive.confirm"))
        alert.addButton(withTitle: L10n("common.cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func exportPersistedLayout() -> PersistedTerminalLayout {
        let activeIdx = activeTabID.flatMap { id in tabs.firstIndex(where: { $0.id == id }) }
        return PersistedTerminalLayout(
            tabDirectories: tabs.map { $0.currentDirectory.standardized.path },
            tabTitles: tabs.map { $0.isCustomTitle ? $0.title : "" },
            activeTabIndex: activeIdx,
            splitAxis: splitAxis.rawValue,
            splitRatio: Double(splitRatio),
            secondaryDirectory: secondarySession?.currentDirectory.standardized.path
        )
    }

    /// Restores layout & valid directories ONLY — never persists or replays commands.
    func restoreLayout(_ layout: PersistedTerminalLayout, fallbackDirectory: URL) {
        guard !isRelocating else { return }
        let fm = FileManager.default
        var validTabs: [PTYTerminalTabSession] = []
        for (idx, path) in layout.tabDirectories.enumerated() {
            var isDir: ObjCBool = false
            let dirURL: URL
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                dirURL = URL(fileURLWithPath: path).standardized
            } else {
                dirURL = fallbackDirectory.standardized
            }
            let customTitle: String? = {
                guard let titles = layout.tabTitles, idx < titles.count, !titles[idx].isEmpty else { return nil }
                return titles[idx]
            }()
            validTabs.append(PTYTerminalTabSession(workingDirectory: dirURL, title: customTitle))
        }
        guard !validTabs.isEmpty else { return }
        for old in tabs { old.shutdown() }
        secondarySession?.shutdown()
        tabs = validTabs
        let activeIdx = min(max(0, layout.activeTabIndex ?? 0), validTabs.count - 1)
        activeTabID = validTabs[activeIdx].id

        if let axisRaw = layout.splitAxis,
           let axis = TerminalSplitAxis(rawValue: axisRaw),
           axis != .single,
           let secPath = layout.secondaryDirectory {
            var isDir: ObjCBool = false
            let secURL = (fm.fileExists(atPath: secPath, isDirectory: &isDir) && isDir.boolValue)
                ? URL(fileURLWithPath: secPath).standardized
                : fallbackDirectory.standardized
            secondarySession = PTYTerminalTabSession(workingDirectory: secURL)
            splitAxis = axis
            splitRatio = max(0.2, min(0.8, CGFloat(layout.splitRatio ?? 0.5)))
        } else {
            secondarySession = nil
            splitAxis = .single
        }
        focusedPane = .primary
    }

    func syncWorkspaceDirectory(_ url: URL) {
        guard let tab = activeTab else { return }
        // Only update unstarted sessions whose shell has not spawned yet.
        // Live/started sessions must display their real working directory (updated via OSC 7).
        guard !tab.hasStartedProcess && !tab.isAlive else { return }
        let std = url.standardized
        if tab.currentDirectory.standardized.path != std.path {
            tab.currentDirectory = std
            if !tab.isCustomTitle {
                tab.title = std.lastPathComponent
            }
        }
    }

    func shutdownAll() {
        for tab in tabs {
            tab.shutdown()
        }
        secondarySession?.shutdown()
        secondarySession = nil
        splitAxis = .single
    }
}

// MARK: - Native AppKit CoreText PTY View

@MainActor
final class PTYTerminalNSView: NSView, @preconcurrency NSTextInputClient {
    weak var session: PTYTerminalTabSession? {
        didSet {
            if oldValue !== session {
                scrollOffsetRows = session?.scrollOffsetRows ?? 0
                selectionStart = nil
                selectionEnd = nil
                rebindSession()
            }
        }
    }

    private var sessionCancellables: Set<AnyCancellable> = []
    private var themeCancellables: Set<AnyCancellable> = []

    private var terminalFont: NSFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var boldTerminalFont: NSFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private var cellWidth: CGFloat = 7.5
    private var cellHeight: CGFloat = 17.0
    private var fontAscent: CGFloat = 11.0
    private let paddingX: CGFloat = 10
    private let paddingY: CGFloat = 6

    private var scrollOffsetRows: Int = 0 {
        didSet {
            if let session, session.scrollOffsetRows != scrollOffsetRows {
                session.scrollOffsetRows = scrollOffsetRows
            }
        }
    }
    private var selectionStart: (row: Int, col: Int)?
    private var selectionEnd: (row: Int, col: Int)?
    private var markedTextStorage = NSMutableAttributedString()
    var workspaceRootURL: URL?
    var onOpenFileLocation: ((ParsedOutputLocation) -> Void)?
    var onBecameFocused: (() -> Void)?
    var multilinePasteConfirmHandler: ((_ lineCount: Int) -> Bool)? = nil

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { ThemeManager.shared.windowLayoutStyle != .floatingIslands }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
        updateFontMetrics()
        observeTheme()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func observeTheme() {
        let tm = ThemeManager.shared
        tm.$currentThemeID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &themeCancellables)
        tm.$activeThemePluginID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &themeCancellables)
        tm.$windowLayoutStyle
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.layer?.isOpaque = (ThemeManager.shared.windowLayoutStyle != .floatingIslands)
                self.layer?.backgroundColor = NSColor.clear.cgColor
                self.needsDisplay = true
            }
            .store(in: &themeCancellables)
        tm.$editorFontFamily
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateFontMetrics()
                self?.syncGridSizeToBounds()
                self?.needsDisplay = true
            }
            .store(in: &themeCancellables)
        tm.$terminalFontSize
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateFontMetrics()
                self?.syncGridSizeToBounds()
                self?.needsDisplay = true
            }
            .store(in: &themeCancellables)
    }

    private func rebindSession() {
        sessionCancellables.removeAll()
        guard let session else { return }
        session.$renderTick
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.session?.emulator.isUsingAlternateScreen == true {
                    self.scrollOffsetRows = 0
                }
                self.autoScrollToActiveSearchMatchIfNeeded()
                self.needsDisplay = true
            }
            .store(in: &sessionCancellables)
        session.$scrollToBottomNonce
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.scrollOffsetRows = 0
                self.needsDisplay = true
            }
            .store(in: &sessionCancellables)
        session.$restoreTerminalFocusNonce
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
                self.needsDisplay = true
            }
            .store(in: &sessionCancellables)
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.scrollOffsetRows = max(0, min(session.emulator.scrollback.count, session.scrollOffsetRows))
            self.syncGridSizeToBounds()
            let (cols, rows) = self.computedGridDimensions()
            session.startIfNeeded(cols: cols, rows: rows)
        }
        needsDisplay = true
    }

    private func autoScrollToActiveSearchMatchIfNeeded() {
        guard let session,
              session.isSearchVisible,
              !session.searchMatches.isEmpty,
              session.activeSearchIndex < session.searchMatches.count else { return }
        let emulator = session.emulator
        let match = session.searchMatches[session.activeSearchIndex]
        let topCombinedRow = max(0, emulator.scrollback.count - scrollOffsetRows)
        let bottomCombinedRow = topCombinedRow + emulator.rows - 1
        if match.combinedRow < topCombinedRow || match.combinedRow > bottomCombinedRow {
            let desiredTop = max(0, match.combinedRow - emulator.rows / 2)
            scrollOffsetRows = max(0, min(emulator.scrollback.count, emulator.scrollback.count - desiredTop))
        }
    }

    private func updateFontMetrics() {
        let size = ThemeManager.shared.terminalFontSize
        let base = ThemeManager.shared.terminalFont(size: size)
        terminalFont = base
        boldTerminalFont = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)

        let sample = NSAttributedString(string: "W", attributes: [.font: base])
        let line = CTLineCreateWithAttributedString(sample)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        cellWidth = max(6.0, ceil(width * 2.0) / 2.0)
        fontAscent = ascent
        cellHeight = max(14.0, ceil((ascent + descent + leading) * 1.25))
    }

    private func computedGridDimensions() -> (cols: Int, rows: Int) {
        let usableW = max(120, bounds.width - paddingX * 2)
        let usableH = max(48, bounds.height - paddingY * 2)
        let cols = max(20, Int(floor(usableW / cellWidth)))
        let rows = max(4, Int(floor(usableH / cellHeight)))
        return (cols, rows)
    }

    private func syncGridSizeToBounds() {
        guard bounds.width > 40, bounds.height > 30, let session else { return }
        let (cols, rows) = computedGridDimensions()
        if cols != session.emulator.cols || rows != session.emulator.rows {
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.session === session else { return }
                let (latestCols, latestRows) = self.computedGridDimensions()
                if latestCols != session.emulator.cols || latestRows != session.emulator.rows {
                    session.resize(cols: latestCols, rows: latestRows)
                }
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncGridSizeToBounds()
    }

    override func layout() {
        super.layout()
        syncGridSizeToBounds()
    }

    override func becomeFirstResponder() -> Bool {
        onBecameFocused?()
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    // MARK: - Mouse & Scrollback

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onBecameFocused?()
        let pt = convert(event.locationInWindow, from: nil)
        let coord = cellCoordinate(at: pt)

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), event.clickCount == 1, let session {
            let lineText = session.emulator.logicalLineText(atCombinedRow: coord.row)
            // C5: Support Cmd+Click on HTTP/HTTPS URLs as well as file paths
            if let url = Self.extractWebURL(in: lineText) {
                NSWorkspace.shared.open(url)
                return
            }
            let location = OutputLocationParser.parseLocation(from: lineText, workspaceRoot: session.currentDirectory)
                ?? workspaceRootURL.flatMap { OutputLocationParser.parseLocation(from: lineText, workspaceRoot: $0) }
            if let location {
                onOpenFileLocation?(location)
                return
            }
        }

        // C4: Double-click selects word, triple-click selects entire row
        if event.clickCount == 2, let emulator = session?.emulator {
            let row = emulator.rowAtCombinedIndex(coord.row)
            let range = Self.wordRange(at: coord.col, in: row)
            selectionStart = (coord.row, range.lowerBound)
            selectionEnd = (coord.row, range.upperBound)
            needsDisplay = true
            return
        }
        if event.clickCount >= 3, let emulator = session?.emulator {
            selectionStart = (coord.row, 0)
            selectionEnd = (coord.row, max(0, emulator.cols - 1))
            needsDisplay = true
            return
        }

        selectionStart = coord
        selectionEnd = coord
        needsDisplay = true
    }

    static func wordRange(at col: Int, in row: [TerminalCell]) -> ClosedRange<Int> {
        guard !row.isEmpty else { return 0...0 }
        let clamped = max(0, min(col, row.count - 1))
        func isWordChar(_ ch: Character) -> Bool {
            ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "." || ch == "/"
        }
        guard isWordChar(row[clamped].char) else { return clamped...clamped }
        var left = clamped
        while left > 0 && isWordChar(row[left - 1].char) { left -= 1 }
        var right = clamped
        while right + 1 < row.count && isWordChar(row[right + 1].char) { right += 1 }
        return left...right
    }

    static func extractWebURL(in text: String) -> URL? {
        guard text.contains("http://") || text.contains("https://") else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>\"'\)\]]+"#),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        var raw = (text as NSString).substring(with: match.range)
        while let last = raw.last, ".,;:!?".contains(last) {
            raw.removeLast()
        }
        return URL(string: raw)
    }

    // C4: Finder file drag-and-drop with POSIX shell escaping
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pb = sender.draggingPasteboard
        guard pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else {
            return false
        }
        let escaped = urls.map { ProjectTaskDetector.shellQuoted($0.path) }.joined(separator: " ") + " "
        if let data = escaped.data(using: .utf8) {
            session?.sendInput(data)
        }
        window?.makeFirstResponder(self)
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        selectionEnd = cellCoordinate(at: pt)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if selectionStart?.row == selectionEnd?.row && selectionStart?.col == selectionEnd?.col {
            selectionStart = nil
            selectionEnd = nil
            needsDisplay = true
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let emulator = session?.emulator else { return }
        if emulator.isUsingAlternateScreen {
            // Forward scroll as arrow keys inside TUI apps like less/vim.
            let lines = max(1, Int(abs(event.scrollingDeltaY) / 14))
            let seq = event.scrollingDeltaY > 0 ? "\u{1B}[A" : "\u{1B}[B"
            if let data = String(repeating: seq, count: min(lines, 5)).data(using: .utf8) {
                session?.sendInput(data)
            }
            return
        }
        let maxScroll = emulator.scrollback.count
        guard maxScroll > 0 else {
            scrollOffsetRows = 0
            return
        }
        let delta = event.hasPreciseScrollingDeltas
            ? Int(round(event.scrollingDeltaY / max(4.0, cellHeight * 0.6)))
            : Int(round(event.scrollingDeltaY * 3))
        if delta != 0 {
            scrollOffsetRows = max(0, min(maxScroll, scrollOffsetRows + delta))
            needsDisplay = true
        }
    }

    private func cellCoordinate(at point: NSPoint) -> (row: Int, col: Int) {
        guard let emulator = session?.emulator else { return (0, 0) }
        let visRow = max(0, min(emulator.rows - 1, Int(floor((point.y - paddingY) / cellHeight))))
        let col = max(0, min(emulator.cols - 1, Int(floor((point.x - paddingX) / cellWidth))))
        let topCombinedRow = max(0, emulator.scrollback.count - scrollOffsetRows)
        return (topCombinedRow + visRow, col)
    }

    private func normalizedSelection() -> (start: (row: Int, col: Int), end: (row: Int, col: Int))? {
        guard let a = selectionStart, let b = selectionEnd else { return nil }
        if a.row < b.row || (a.row == b.row && a.col <= b.col) {
            return (a, b)
        }
        return (b, a)
    }

    private func selectedPlainText() -> String? {
        guard let sel = normalizedSelection(), let emulator = session?.emulator else { return nil }
        var lines: [String] = []
        for r in sel.start.row...sel.end.row {
            let row = emulator.rowAtCombinedIndex(r)
            let c0 = (r == sel.start.row) ? sel.start.col : 0
            let c1 = (r == sel.end.row) ? min(sel.end.col, row.count - 1) : row.count - 1
            guard c0 <= c1, c0 < row.count else {
                lines.append("")
                continue
            }
            var s = ""
            for c in c0...c1 where row[c].width != 0 {
                s.append(row[c].char)
            }
            while s.last == " " { s.removeLast() }
            lines.append(s)
        }
        let result = lines.joined(separator: "\n")
        return result.isEmpty ? nil : result
    }

    // MARK: - Keyboard & Clipboard

    override func selectAll(_ sender: Any?) {
        guard let emulator = session?.emulator else { return }
        let lastRow = max(0, emulator.totalHistoryRows - 1)
        selectionStart = (0, 0)
        selectionEnd = (lastRow, max(0, emulator.cols - 1))
        needsDisplay = true
    }

    @objc func copy(_ sender: Any?) {
        if let text = selectedPlainText() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    static func requiresMultilinePasteConfirmation(_ text: String) -> Bool {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.hasSuffix("\n") ? String(normalized.dropLast()) : normalized
        return trimmed.contains("\n")
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        if Self.requiresMultilinePasteConfirmation(text) {
            let lineCount = text.components(separatedBy: .newlines).count
            let allowed: Bool
            if let handler = multilinePasteConfirmHandler {
                allowed = handler(lineCount)
            } else {
                let alert = NSAlert()
                alert.messageText = L10n("terminal.pasteMultiline.titleFormat", lineCount)
                alert.informativeText = L10n("terminal.pasteMultiline.message")
                alert.alertStyle = .warning
                alert.addButton(withTitle: L10n("menu.edit.paste"))
                alert.addButton(withTitle: L10n("common.cancel"))
                allowed = (alert.runModal() == .alertFirstButtonReturn)
            }
            guard allowed else { return }
        }
        scrollOffsetRows = 0
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        let payload: String
        if session?.emulator.bracketedPasteMode == true {
            let safeText = normalized
                .replacingOccurrences(of: "\u{1B}[201~", with: "")
                .replacingOccurrences(of: "\u{1B}[200~", with: "")
            payload = "\u{1B}[200~" + safeText + "\u{1B}[201~"
        } else {
            payload = normalized
        }
        if let data = payload.data(using: .utf8) {
            session?.sendInput(data)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command {
            if chars == "c", selectedPlainText() != nil {
                copy(nil)
                return true
            }
            if chars == "v" {
                paste(nil)
                return true
            }
            if chars == "a" {
                selectAll(nil)
                return true
            }
            if chars == "f" {
                session?.openSearch()
                return true
            }
            if chars == "k" {
                session?.clearScreen()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let session else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        scrollOffsetRows = 0
        selectionStart = nil
        selectionEnd = nil

        // Control key combinations (Ctrl+A..Z, Ctrl+[, Ctrl+\, Ctrl+], Ctrl+Space)
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.first {
            if let ctrlByte = Self.controlByte(for: raw) {
                session.sendInput(Data([ctrlByte]))
                return
            }
        }

        let appCursor = session.emulator.applicationCursorKeys
        switch Int(event.keyCode) {
        case 36, 76: // Return / Enter
            session.sendInput(Data([0x0D]))
            return
        case 51: // Backspace
            session.sendInput(Data([0x7F]))
            return
        case 117: // Forward Delete
            session.sendInput(Data("\u{1B}[3~".utf8))
            return
        case 48: // Tab / Shift+Tab
            session.sendInput(flags.contains(.shift) ? Data("\u{1B}[Z".utf8) : Data([0x09]))
            return
        case 53: // Escape
            session.sendInput(Data([0x1B]))
            return
        case 126: // Up
            session.sendInput(Data((appCursor ? "\u{1B}OA" : "\u{1B}[A").utf8))
            return
        case 125: // Down
            session.sendInput(Data((appCursor ? "\u{1B}OB" : "\u{1B}[B").utf8))
            return
        case 124: // Right (Option+Right = forward-word \ef)
            if flags.contains(.option) {
                session.sendInput(Data("\u{1B}f".utf8))
            } else {
                session.sendInput(Data((appCursor ? "\u{1B}OC" : "\u{1B}[C").utf8))
            }
            return
        case 123: // Left (Option+Left = backward-word \eb)
            if flags.contains(.option) {
                session.sendInput(Data("\u{1B}b".utf8))
            } else {
                session.sendInput(Data((appCursor ? "\u{1B}OD" : "\u{1B}[D").utf8))
            }
            return
        case 115: // Home
            session.sendInput(Data((appCursor ? "\u{1B}OH" : "\u{1B}[H").utf8))
            return
        case 119: // End
            session.sendInput(Data((appCursor ? "\u{1B}OF" : "\u{1B}[F").utf8))
            return
        case 116: // PageUp
            session.sendInput(Data("\u{1B}[5~".utf8))
            return
        case 121: // PageDown
            session.sendInput(Data("\u{1B}[6~".utf8))
            return
        default:
            break
        }

        interpretKeyEvents([event])
    }

    private static func controlByte(for ch: Character) -> UInt8? {
        guard let ascii = ch.asciiValue else { return nil }
        switch ascii {
        case 0x61...0x7A: return ascii - 0x60 // a-z -> 1...26
        case 0x41...0x5A: return ascii - 0x40 // A-Z -> 1...26
        case 0x20, 0x40: return 0x00          // Space / @
        case 0x5B: return 0x1B                // [
        case 0x5C: return 0x1C                // \
        case 0x5D: return 0x1D                // ]
        case 0x5E: return 0x1E                // ^
        case 0x5F: return 0x1F                // _
        default: return nil
        }
    }

    // MARK: - NSTextInputClient (IME Support)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let a = string as? NSAttributedString {
            text = a.string
        } else {
            return
        }
        markedTextStorage = NSMutableAttributedString()
        if let data = text.data(using: .utf8) {
            session?.sendInput(data)
        }
        needsDisplay = true
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let s = string as? String {
            markedTextStorage = NSMutableAttributedString(string: s)
        } else if let a = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: a)
        }
        needsDisplay = true
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        needsDisplay = true
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        markedTextStorage.length > 0 ? NSRange(location: 0, length: markedTextStorage.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { markedTextStorage.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let emulator = session?.emulator, let window else { return .zero }
        let localRect = NSRect(
            x: paddingX + CGFloat(emulator.cursorCol) * cellWidth,
            y: paddingY + CGFloat(emulator.cursorRow) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
        let inWindow = convert(localRect, to: nil)
        return window.convertToScreen(inWindow)
    }

    override func doCommand(by selector: Selector) {
        // Handled explicitly in keyDown so NSBeep does not fire.
    }

    // MARK: - CoreText Rendering

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if ThemeManager.shared.windowLayoutStyle != .floatingIslands {
            let bgColor = ZedTheme.sidebarBackground
            bgColor.setFill()
            dirtyRect.fill()
        }

        guard let emulator = session?.emulator else { return }

        let topCombinedRow = max(0, emulator.scrollback.count - scrollOffsetRows)
        let sel = normalizedSelection()
        let isFocused = (window?.firstResponder === self)
        let searchVisible = (session?.isSearchVisible == true) && !(session?.searchMatches.isEmpty ?? true)
        let searchIndex = searchVisible ? session?.searchMatchIndex : nil
        let activeSearchMatch: TerminalSearchMatch? = {
            guard searchVisible, let s = session, s.activeSearchIndex < s.searchMatches.count else { return nil }
            return s.searchMatches[s.activeSearchIndex]
        }()

        for visRow in 0..<emulator.rows {
            let combinedIdx = topCombinedRow + visRow
            let y = paddingY + CGFloat(visRow) * cellHeight
            if y + cellHeight < dirtyRect.minY || y > dirtyRect.maxY {
                continue
            }

            let rowCells = emulator.rowAtCombinedIndex(combinedIdx)
            let colCount = min(emulator.cols, rowCells.count)

            // 1. Background, Search Highlights & Selection cells
            var rowSearchCursor = searchIndex?.makeRowCursor(forRow: combinedIdx)
            let rowActiveMatch: TerminalSearchMatch? = (activeSearchMatch?.combinedRow == combinedIdx) ? activeSearchMatch : nil

            for col in 0..<colCount {
                let cell = rowCells[col]
                let isSelected = Self.isCellSelected(row: combinedIdx, col: col, selection: sel)
                let matchedActive = rowActiveMatch.map { col >= $0.startCol && col <= $0.endCol } ?? false
                let matchedOther = !matchedActive && (rowSearchCursor?.contains(column: col) ?? false)
                let cellBg: NSColor
                if isSelected {
                    cellBg = ZedTheme.selectionBackground
                } else if matchedActive {
                    cellBg = ZedTheme.cursor.withAlphaComponent(0.55)
                } else if matchedOther {
                    cellBg = ZedTheme.typeName.withAlphaComponent(0.32)
                } else if cell.attrs.inverse {
                    cellBg = cell.attrs.fg.resolveNSColor(isForeground: true)
                } else if cell.attrs.bg != .defaultBackground {
                    cellBg = cell.attrs.bg.resolveNSColor(isForeground: false)
                } else {
                    continue
                }
                cellBg.setFill()
                let spanW = cellWidth * CGFloat(max(1, Int(cell.width)))
                NSRect(x: paddingX + CGFloat(col) * cellWidth, y: y, width: spanW, height: cellHeight).fill()
            }

            // 2. Run-batched foreground glyph drawing for fast 120Hz rendering
            var col = 0
            while col < colCount {
                let cell = rowCells[col]
                if cell.width == 0 || (cell.char == " " && !cell.attrs.underline) {
                    col += 1
                    continue
                }

                let startCol = col
                let startAttrs = cell.attrs
                let isSelected = Self.isCellSelected(row: combinedIdx, col: col, selection: sel)
                var textRun = String(cell.char)
                var advanceCols = Int(max(1, cell.width))
                col += advanceCols

                if cell.width == 1 {
                    while col < colCount {
                        let next = rowCells[col]
                        if next.width != 1 || next.attrs != startAttrs
                            || Self.isCellSelected(row: combinedIdx, col: col, selection: sel) != isSelected {
                            break
                        }
                        textRun.append(next.char)
                        advanceCols += 1
                        col += 1
                    }
                }

                let fgColor: NSColor
                if startAttrs.inverse && !isSelected {
                    fgColor = startAttrs.bg.resolveNSColor(isForeground: false)
                } else {
                    fgColor = startAttrs.fg.resolveNSColor(isForeground: true)
                }

                let font = startAttrs.bold ? boldTerminalFont : terminalFont
                var drawAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fgColor
                ]
                if startAttrs.underline {
                    drawAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }

                let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: textRun, attributes: drawAttrs))
                let drawX = paddingX + CGFloat(startCol) * cellWidth
                let baselineY = y + fontAscent + (cellHeight - (fontAscent + abs(font.descender))) / 2.0

                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: drawX, y: baselineY)
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()
            }
        }

        // 3. Cursor rendering (only when viewing live bottom)
        if scrollOffsetRows == 0 && emulator.cursorVisible {
            let cx = paddingX + CGFloat(emulator.cursorCol) * cellWidth
            let cy = paddingY + CGFloat(emulator.cursorRow) * cellHeight
            let cursorRect = NSRect(x: cx, y: cy + 1, width: max(2, cellWidth), height: max(12, cellHeight - 2))
            if isFocused {
                ZedTheme.cursor.withAlphaComponent(0.75).setFill()
                cursorRect.fill()
            } else {
                ZedTheme.cursor.withAlphaComponent(0.6).setStroke()
                let path = NSBezierPath(rect: cursorRect.insetBy(dx: 0.5, dy: 0.5))
                path.lineWidth = 1
                path.stroke()
            }
        }

        // 4. IME composition overlay if typing CJK
        if markedTextStorage.length > 0 {
            let cx = paddingX + CGFloat(emulator.cursorCol) * cellWidth
            let cy = paddingY + CGFloat(emulator.cursorRow) * cellHeight
            let text = markedTextStorage.string
            let attrs: [NSAttributedString.Key: Any] = [
                .font: terminalFont,
                .foregroundColor: ZedTheme.primaryText,
                .backgroundColor: ZedTheme.activeTabBackground,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            (text as NSString).draw(at: NSPoint(x: cx, y: cy), withAttributes: attrs)
        }
    }

    private static func isCellSelected(
        row: Int,
        col: Int,
        selection: (start: (row: Int, col: Int), end: (row: Int, col: Int))?
    ) -> Bool {
        guard let sel = selection else { return false }
        if row < sel.start.row || row > sel.end.row { return false }
        if row == sel.start.row && col < sel.start.col { return false }
        if row == sel.end.row && col > sel.end.col { return false }
        return true
    }
}

// MARK: - SwiftUI Bridge for PTYTerminalNSView

struct PTYTerminalRepresentable: NSViewRepresentable {
    @ObservedObject var session: PTYTerminalTabSession
    var workspaceRootURL: URL? = nil
    var onOpenFileLocation: ((ParsedOutputLocation) -> Void)? = nil
    var onBecameFocused: (() -> Void)? = nil

    func makeNSView(context: Context) -> PTYTerminalNSView {
        let view = PTYTerminalNSView()
        view.session = session
        view.workspaceRootURL = workspaceRootURL
        view.onOpenFileLocation = onOpenFileLocation
        view.onBecameFocused = onBecameFocused
        return view
    }

    func updateNSView(_ nsView: PTYTerminalNSView, context: Context) {
        if nsView.session !== session {
            nsView.session = session
        }
        nsView.workspaceRootURL = workspaceRootURL
        nsView.onOpenFileLocation = onOpenFileLocation
        nsView.onBecameFocused = onBecameFocused
    }
}
