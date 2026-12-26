import Foundation

// MARK: - Find & Replace Pure Logic & State

struct EditorFindMatchingLine: Identifiable, Equatable, Sendable {
    var id: Int { lineNumber }
    let lineNumber: Int
    let firstMatchRange: NSRange
    let lineMatchRanges: [NSRange]
    let rawLineText: String
    let matchCount: Int
}

enum EditorFindEngine {
    static let defaultDisplayMatchLimit = 5000

    /// Groups ordered UTF-16 match ranges by their original 1-based line number.
    /// Never modifies `text` and never emits duplicate lines when a line has multiple hits.
    static func matchingLines(in text: String, matches: [NSRange]) -> [EditorFindMatchingLine] {
        guard !text.isEmpty, !matches.isEmpty else { return [] }
        let ns = text as NSString
        let totalLength = ns.length
        var lines: [EditorFindMatchingLine] = []
        var matchIdx = 0

        WorkspaceSearchEngine.enumerateLineRangesUTF16(in: ns) { span, stop in
            if matchIdx >= matches.count {
                stop = true
                return
            }
            while matchIdx < matches.count && matches[matchIdx].location < span.lineStart {
                matchIdx += 1
            }
            guard matchIdx < matches.count else {
                stop = true
                return
            }
            let firstOnLine = matches[matchIdx]
            guard firstOnLine.location < span.lineEnd || (span.lineStart == span.lineEnd && firstOnLine.location == span.lineStart) else {
                return
            }

            let lineLength = max(0, span.contentsEnd - span.lineStart)
            var relativeRanges: [NSRange] = []
            while matchIdx < matches.count {
                let candidate = matches[matchIdx]
                if candidate.location >= span.lineEnd && !(span.lineStart == span.lineEnd && candidate.location == span.lineStart) {
                    break
                }
                if candidate.location >= span.lineStart && NSMaxRange(candidate) <= totalLength {
                    let relLoc = candidate.location - span.lineStart
                    let clampedLen = max(0, min(candidate.length, lineLength - relLoc))
                    if clampedLen > 0 {
                        relativeRanges.append(NSRange(location: relLoc, length: clampedLen))
                    }
                }
                matchIdx += 1
            }
            guard !relativeRanges.isEmpty else { return }
            let rawLine = ns.substring(with: NSRange(location: span.lineStart, length: lineLength))
            lines.append(EditorFindMatchingLine(
                lineNumber: span.lineNumber,
                firstMatchRange: firstOnLine,
                lineMatchRanges: relativeRanges,
                rawLineText: rawLine,
                matchCount: relativeRanges.count
            ))
        }
        return lines
    }

    static func findMatches(
        in text: String, query: String, isCaseSensitive: Bool, isRegex: Bool,
        limit: Int? = defaultDisplayMatchLimit, wholeWord: Bool = false, scope: NSRange? = nil
    ) -> [NSRange] {
        let range = scope ?? NSRange(location: 0, length: text.utf16.count)
        guard !query.isEmpty, range.length > 0, range.location >= 0, NSMaxRange(range) <= text.utf16.count,
              let regex = try? WorkspaceSearchEngine.buildRegex(query: query, options: .init(
                caseSensitive: isCaseSensitive, wholeWord: wholeWord, useRegex: isRegex)) else { return [] }
        var result: [NSRange] = []
        regex.enumerateMatches(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range) { match, _, stop in
            guard let match, match.range.length > 0 else { return }
            result.append(match.range)
            if let limit, result.count >= limit { stop.pointee = true }
        }
        return result
    }

    static func validatedReplacementString(
        in text: String, matchRange: NSRange, query: String, replacement: String,
        isCaseSensitive: Bool, isRegex: Bool, wholeWord: Bool = false
    ) -> String? {
        guard !query.isEmpty, matchRange.location >= 0, matchRange.length > 0,
              NSMaxRange(matchRange) <= text.utf16.count,
              let regex = try? WorkspaceSearchEngine.buildRegex(query: query, options: .init(
                caseSensitive: isCaseSensitive, wholeWord: wholeWord, useRegex: isRegex)),
              let match = regex.firstMatch(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: matchRange),
              match.range == matchRange else { return nil }
        return isRegex ? regex.replacementString(for: match, in: text, offset: 0, template: replacement) : replacement
    }

    static func replacementString(
        in text: String,
        matchRange: NSRange,
        query: String,
        replacement: String,
        isCaseSensitive: Bool,
        isRegex: Bool
    ) -> String {
        validatedReplacementString(
            in: text,
            matchRange: matchRange,
            query: query,
            replacement: replacement,
            isCaseSensitive: isCaseSensitive,
            isRegex: isRegex
        ) ?? replacement
    }

    static func replaceAll(
        in text: String, query: String, replacement: String,
        isCaseSensitive: Bool, isRegex: Bool, wholeWord: Bool = false, scope: NSRange? = nil
    ) -> (updatedText: String, count: Int) {
        let nsText = text as NSString
        let totalLength = nsText.length
        let range = scope ?? NSRange(location: 0, length: totalLength)
        guard !query.isEmpty, range.length > 0, range.location >= 0, NSMaxRange(range) <= totalLength,
              let regex = try? WorkspaceSearchEngine.buildRegex(query: query, options: .init(
                caseSensitive: isCaseSensitive, wholeWord: wholeWord, useRegex: isRegex)) else { return (text, 0) }
        var output: NSMutableString?
        var cursor = 0
        var count = 0
        regex.enumerateMatches(
            in: text,
            options: [.withTransparentBounds, .withoutAnchoringBounds],
            range: range
        ) { match, _, _ in
            guard let match, match.range.length > 0 else { return }
            let matchRange = match.range
            guard matchRange.location >= cursor, NSMaxRange(matchRange) <= totalLength else { return }
            let buffer: NSMutableString
            if let existing = output {
                buffer = existing
            } else {
                buffer = NSMutableString(capacity: totalLength)
                output = buffer
            }
            if matchRange.location > cursor {
                buffer.append(nsText.substring(with: NSRange(location: cursor, length: matchRange.location - cursor)))
            }
            let value = isRegex
                ? regex.replacementString(for: match, in: text, offset: 0, template: replacement)
                : replacement
            buffer.append(value)
            cursor = NSMaxRange(matchRange)
            count += 1
        }
        guard let output else { return (text, 0) }
        if cursor < totalLength {
            output.append(nsText.substring(from: cursor))
        }
        return (output as String, count)
    }

    static func nextMatchIndex(
        in matches: [NSRange],
        fromCursor cursorLocation: Int,
        forward: Bool
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        if forward {
            if let idx = matches.firstIndex(where: { $0.location >= cursorLocation }) {
                return idx
            }
            return 0
        } else {
            if let idx = matches.lastIndex(where: { $0.location < cursorLocation }) {
                return idx
            }
            return matches.count - 1
        }
    }
}

@MainActor
final class EditorFindState: ObservableObject {
    @Published var isFindBarVisible: Bool = false
    @Published var isReplaceExpanded: Bool = false
    @Published var isGoToLineVisible: Bool = false
    @Published var focusRequestNonce: Int = 0

    @Published var findQuery: String = ""
    @Published var replaceQuery: String = ""
    @Published var goToLineInput: String = ""

    @Published var isCaseSensitive: Bool = false
    @Published var isRegex: Bool = false

    @Published var wholeWord = false
    @Published var scope: NSRange?
    @Published var invalidRegex = false
    @Published var truncated = false
    @Published var isMatchingLinesOnlyVisible: Bool = false
    @Published var matchingLines: [EditorFindMatchingLine] = []
    @Published var selectedMatchingLineNumber: Int? = nil
    var matchingLinesReturnSelection: NSRange? = nil
    var matchingLinesReturnTabID: UUID? = nil
    private var matchedWholeWord = false
    private var matchedScope: NSRange?
    private var history: [[String]] = [[], []]
    private var historyIndex = [-1, -1]
    private var drafts = ["", ""]

    func recordHistory(replacing: Bool = false) {
        for index in 0...(replacing ? 1 : 0) {
            let value = index == 0 ? findQuery : replaceQuery
            guard !value.isEmpty, value.utf8.count <= 256 else { continue }
            history[index].removeAll { $0 == value }
            history[index].insert(value, at: 0)
            history[index] = Array(history[index].prefix(20))
            historyIndex[index] = -1
        }
    }

    func browseHistory(replacing: Bool, older: Bool) {
        let i = replacing ? 1 : 0
        guard !history[i].isEmpty else { return }
        if historyIndex[i] == -1 { drafts[i] = replacing ? replaceQuery : findQuery }
        historyIndex[i] = max(-1, min(history[i].count - 1, historyIndex[i] + (older ? 1 : -1)))
        let text = historyIndex[i] == -1 ? drafts[i] : history[i][historyIndex[i]]
        if replacing { replaceQuery = text } else { findQuery = text }
    }

    @Published var matches: [NSRange] = []
    @Published var currentMatchIndex: Int = -1
    private(set) var matchesTabID: UUID? = nil
    private(set) var matchesContentVersion: UInt64 = 0
    private(set) var matchesQuery: String = ""
    private(set) var matchesCaseSensitive: Bool = false
    private(set) var matchesIsRegex: Bool = false
    private var hasNavigatedCurrentMatches: Bool = false

    func adjustScope(after edit: NSRange, insertedLength: Int) {
        guard let scope else { return }
        let delta = insertedLength - edit.length
        if NSMaxRange(edit) <= scope.location {
            self.scope = NSRange(location: scope.location + delta, length: scope.length)
        } else if edit.location >= NSMaxRange(scope) {
            return
        } else if edit.location >= scope.location && NSMaxRange(edit) <= NSMaxRange(scope) {
            self.scope = NSRange(location: scope.location, length: scope.length + delta)
        } else {
            // A rewrite crossing the boundary must never widen a scoped replacement to the document.
            self.scope = NSRange(location: edit.location, length: 0)
        }
    }

    func rebuildMatchingLines(in text: String) {
        guard isMatchingLinesOnlyVisible else {
            matchingLines = []
            selectedMatchingLineNumber = nil
            return
        }
        if invalidRegex || findQuery.isEmpty || matches.isEmpty {
            matchingLines = []
            selectedMatchingLineNumber = nil
            return
        }
        let grouped = EditorFindEngine.matchingLines(in: text, matches: matches)
        matchingLines = grouped
        if let current = selectedMatchingLineNumber, grouped.contains(where: { $0.lineNumber == current }) {
            return
        }
        selectedMatchingLineNumber = grouped.first?.lineNumber
    }

    func invalidateMatches() {
        matches = []
        currentMatchIndex = -1
        matchesTabID = nil
        matchesContentVersion = 0
        matchesQuery = ""
        hasNavigatedCurrentMatches = false
        matchingLines = []
        selectedMatchingLineNumber = nil
    }

    @MainActor
    func isMatchesValid(for tab: EditorTab) -> Bool {
        matchesTabID == tab.id
            && matchesContentVersion == tab.contentVersion
            && matchesQuery == findQuery
            && matchesCaseSensitive == isCaseSensitive
            && matchesIsRegex == isRegex && matchedWholeWord == wholeWord && matchedScope == scope
    }

    @MainActor
    func matches(for tab: EditorTab) -> [NSRange] {
        guard isMatchesValid(for: tab) else { return [] }
        return matches
    }

    func recomputeMatches(
        in text: String,
        tabID: UUID? = nil,
        contentVersion: UInt64 = 0,
        cursorLocation: Int? = nil
    ) {
        if matchesTabID != tabID { scope = nil }
        invalidRegex = isRegex && !findQuery.isEmpty && (try? NSRegularExpression(pattern: findQuery)) == nil
        let limit = EditorFindEngine.defaultDisplayMatchLimit
        let computed = EditorFindEngine.findMatches(
            in: text,
            query: findQuery,
            isCaseSensitive: isCaseSensitive,
            isRegex: isRegex, limit: limit + 1, wholeWord: wholeWord, scope: scope
        )
        truncated = computed.count > limit
        matchedWholeWord = wholeWord
        matchedScope = scope
        matches = Array(computed.prefix(limit))
        matchesTabID = tabID
        matchesContentVersion = contentVersion
        matchesQuery = findQuery
        matchesCaseSensitive = isCaseSensitive
        matchesIsRegex = isRegex
        hasNavigatedCurrentMatches = false
        if computed.isEmpty {
            currentMatchIndex = -1
        } else if let cursorLocation {
            currentMatchIndex = EditorFindEngine.nextMatchIndex(
                in: matches,
                fromCursor: cursorLocation,
                forward: true
            ) ?? 0
        } else if currentMatchIndex < 0 || currentMatchIndex >= computed.count {
            currentMatchIndex = 0
        }
        if isMatchingLinesOnlyVisible {
            rebuildMatchingLines(in: text)
        } else if !matchingLines.isEmpty {
            matchingLines = []
            selectedMatchingLineNumber = nil
        }
    }

    func stepMatch(forward: Bool, cursorLocation: Int) -> NSRange? {
        guard !matches.isEmpty else { return nil }
        if !hasNavigatedCurrentMatches {
            hasNavigatedCurrentMatches = true
            if forward, currentMatchIndex >= 0 && currentMatchIndex < matches.count {
                return matches[currentMatchIndex]
            }
            currentMatchIndex = EditorFindEngine.nextMatchIndex(
                in: matches,
                fromCursor: cursorLocation,
                forward: forward
            ) ?? 0
            return matches[currentMatchIndex]
        }
        if currentMatchIndex >= 0 && currentMatchIndex < matches.count {
            if forward {
                currentMatchIndex = (currentMatchIndex + 1) % matches.count
            } else {
                currentMatchIndex = (currentMatchIndex - 1 + matches.count) % matches.count
            }
        } else {
            currentMatchIndex = EditorFindEngine.nextMatchIndex(
                in: matches,
                fromCursor: cursorLocation,
                forward: forward
            ) ?? 0
        }
        return matches[currentMatchIndex]
    }
}
