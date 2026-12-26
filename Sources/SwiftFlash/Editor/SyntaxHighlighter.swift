import AppKit
import Foundation

// MARK: - Dynamic Theme Proxy (Backed by Cached ResolvedThemeColors)

@MainActor
enum ZedTheme {
    private static var colors: ResolvedThemeColors { ThemeManager.shared.resolvedColors }
    static var palette: ThemePalette { colors.palette }
    static var isDark: Bool { palette.isDark }

    static var background: NSColor { colors.background }
    static var sidebarBackground: NSColor { colors.sidebarBackground }
    static var tabBarBackground: NSColor { colors.tabBarBackground }
    static var activeTabBackground: NSColor { colors.activeTabBackground }
    static var statusBarBackground: NSColor { colors.statusBarBackground }
    static var gutterBackground: NSColor { colors.gutterBackground }
    static var border: NSColor { colors.border }

    static var activeLineBackground: NSColor { colors.activeLineBackground }
    static var selectionBackground: NSColor { colors.selectionBackground }
    static var cursor: NSColor { colors.cursor }

    static var primaryText: NSColor { colors.primaryText }
    static var secondaryText: NSColor { colors.secondaryText }
    static var mutedText: NSColor { colors.mutedText }
    static var hoverBackground: NSColor { colors.hoverBackground }
    static var pillBackground: NSColor { colors.pillBackground }
    static var pillText: NSColor { colors.pillText }

    static var plainText: NSColor { colors.plainText }
    static var gutterText: NSColor { colors.gutterText }
    static var gutterActiveText: NSColor { colors.gutterActiveText }

    static var keyword: NSColor { colors.keyword }
    static var typeName: NSColor { colors.typeName }
    static var function: NSColor { colors.function }
    static var string: NSColor { colors.string }
    static var comment: NSColor { colors.comment }
    static var number: NSColor { colors.number }
    static var attribute: NSColor { colors.attribute }
    static var operatorColor: NSColor { colors.operatorColor }
}

// MARK: - Shared Language Keywords (Single Source of Truth)

enum LanguageKeywords {
    static let swift: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class",
        "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in", "init",
        "inout", "internal", "is", "let", "mutating", "nil", "nonisolated", "nonmutating", "open",
        "operator", "override", "package", "private", "protocol", "public", "repeat", "required",
        "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript", "super",
        "switch", "throw", "throws", "true", "try", "typealias", "unowned", "var", "weak",
        "where", "while"
    ]

    static let rust: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
        "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod",
        "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super",
        "trait", "true", "type", "unsafe", "use", "where", "while"
    ]

    static let python: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def",
        "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if",
        "import", "in", "is", "lambda", "match", "None", "nonlocal", "not", "or", "pass",
        "raise", "return", "True", "try", "while", "with", "yield"
    ]

    static let jsTs: Set<String> = [
        "as", "async", "await", "break", "case", "catch", "class", "const", "continue",
        "debugger", "default", "delete", "do", "else", "enum", "export", "extends", "false",
        "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof",
        "interface", "let", "new", "null", "package", "private", "protected", "public", "return",
        "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof",
        "undefined", "var", "void", "while", "with", "yield"
    ]

    static let cFamily: Set<String> = [
        "auto", "bool", "BOOL", "break", "case", "char", "class", "const", "continue", "default",
        "define", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if",
        "include", "inline", "int", "long", "namespace", "nil", "NO", "NULL", "nullptr",
        "private", "protected", "public", "register", "return", "short", "signed", "sizeof",
        "static", "struct", "switch", "template", "this", "typedef", "typename", "union",
        "unsigned", "using", "virtual", "void", "volatile", "while", "YES"
    ]

    static let shell: Set<String> = [
        "case", "do", "done", "echo", "elif", "else", "esac", "exit", "export", "false", "fi",
        "for", "function", "if", "in", "local", "return", "set", "source", "then", "true",
        "unset", "until", "while"
    ]

    static let go: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "error",
        "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface", "iota",
        "map", "nil", "package", "range", "return", "select", "struct", "switch", "true", "type",
        "var"
    ]

    static func keywordSet(for language: CodeLanguage) -> Set<String> {
        switch language {
        case .swift: return swift
        case .rust: return rust
        case .python: return python
        case .typescript, .javascript: return jsTs
        case .c: return cFamily
        case .shell: return shell
        case .go: return go
        default: return []
        }
    }

    static func completionExtras(for language: CodeLanguage) -> [String] {
        switch language {
        case .swift:
            return ["@MainActor", "@Published", "@State", "@ObservedObject", "@Sendable"]
        case .rust:
            return ["Some", "None", "Ok", "Err", "Result", "Option", "Vec", "String"]
        case .python:
            return ["self", "cls", "print", "len", "range", "enumerate", "isinstance"]
        case .typescript, .javascript:
            return ["Promise", "Array", "Record", "Partial", "console"]
        case .go:
            return ["make", "len", "cap", "append"]
        default:
            return []
        }
    }
}

struct HighlightToken: Sendable {
    let range: NSRange
    let colorHex: UInt32
}

/// 1-byte lexical entry state stored at every 128-line checkpoint (100k lines < 1 KB).
enum LexicalBlockState: UInt8, Equatable, Sendable {
    case normal = 0
    case blockComment = 1
    case tripleDoubleQuote = 2
    case tripleSingleQuote = 3
    case backtickString = 4
}

struct LexicalEntryLookup: Equatable, Sendable {
    let state: LexicalBlockState
    /// `false` when computed from a bounded lookback window far past the last exact checkpoint.
    let isExact: Bool
}

struct LexicalCheckpointTable: Sendable {
    static let strideLines = 128
    static let approximateLookbackLines = 96
    static let defaultInitialLines = 2048
    static let defaultBatchLines = 2048

    /// Entry state at line `index * strideLines`.
    private(set) var states: [LexicalBlockState] = [.normal]
    /// UTF-16 offset of line `index * strideLines`.
    private(set) var lineStarts: [Int] = [0]
    /// Exact scanning frontier (UTF-16 offset & 0-based line count processed so far).
    private(set) var exactEndOffset: Int = 0
    private(set) var exactLineEnd: Int = 0
    private(set) var isComplete: Bool = true
    private var frontierState: LexicalBlockState = .normal

    static func build(for nsText: NSString, language: CodeLanguage) -> LexicalCheckpointTable {
        var table = LexicalCheckpointTable()
        table.rebuild(fromCheckpointIndex: 0, in: nsText, language: language, maxLines: nil)
        return table
    }

    /// Builds only the first `maxInitialLines` checkpoints synchronously so large files open immediately.
    static func initialPartial(
        for nsText: NSString,
        language: CodeLanguage,
        maxInitialLines: Int = defaultInitialLines
    ) -> LexicalCheckpointTable {
        var table = LexicalCheckpointTable()
        table.rebuild(fromCheckpointIndex: 0, in: nsText, language: language, maxLines: max(strideLines, maxInitialLines))
        return table
    }

    /// Advances the exact checkpoint frontier by up to `batchLines` lines.
    /// Returns the newly exact UTF-16 offset range if work was done, or `nil` when already complete.
    mutating func advanceCheckpoints(
        batchLines: Int = defaultBatchLines,
        in nsText: NSString,
        language: CodeLanguage
    ) -> Range<Int>? {
        let totalLen = nsText.length
        guard !isComplete, totalLen > 0 else {
            isComplete = true
            exactEndOffset = totalLen
            return nil
        }
        guard language != .plainText, language != .markdown, language != .json, language != .diff else {
            let start = exactEndOffset
            isComplete = true
            exactEndOffset = totalLen
            return start..<totalLen
        }

        let startOffset = min(exactEndOffset, totalLen)
        var offset = startOffset
        var lineIndex = exactLineEnd
        var currentState = frontierState
        var processedLines = 0
        let limit = max(Self.strideLines, batchLines)

        while offset < totalLen && processedLines < limit {
            let nextLineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let lineEnd = nextLineRange.location + nextLineRange.length
            currentState = SyntaxHighlighter.advanceLexicalState(
                in: nsText,
                range: NSRange(location: offset, length: max(0, lineEnd - offset)),
                initialState: currentState,
                language: language
            )
            offset = lineEnd
            lineIndex += 1
            processedLines += 1
            if lineIndex % Self.strideLines == 0 && offset < totalLen {
                states.append(currentState)
                lineStarts.append(offset)
            }
            if lineEnd <= nextLineRange.location {
                break
            }
        }

        exactEndOffset = offset
        exactLineEnd = lineIndex
        frontierState = currentState
        isComplete = (offset >= totalLen)
        return offset > startOffset ? startOffset..<offset : nil
    }

    mutating func update(fromLine editedLine: Int, in nsText: NSString, language: CodeLanguage) {
        let targetIdx = max(0, editedLine / Self.strideLines)
        if targetIdx >= states.count || targetIdx >= lineStarts.count {
            if isComplete {
                rebuild(fromCheckpointIndex: 0, in: nsText, language: language, maxLines: nil)
            } else {
                // Keep partial table intact; wait for background convergence to reach this line.
                exactEndOffset = min(exactEndOffset, nsText.length)
            }
            return
        }
        rebuild(
            fromCheckpointIndex: targetIdx,
            in: nsText,
            language: language,
            maxLines: isComplete ? nil : Self.defaultInitialLines
        )
    }

    private mutating func rebuild(
        fromCheckpointIndex startIdx: Int,
        in nsText: NSString,
        language: CodeLanguage,
        maxLines: Int?
    ) {
        let totalLen = nsText.length
        if startIdx == 0 || states.isEmpty || lineStarts.isEmpty {
            states = [.normal]
            lineStarts = [0]
        } else {
            let clamped = min(startIdx, min(states.count, lineStarts.count) - 1)
            states = Array(states.prefix(clamped + 1))
            lineStarts = Array(lineStarts.prefix(clamped + 1))
        }

        guard totalLen > 0, language != .plainText, language != .markdown, language != .json, language != .diff else {
            exactEndOffset = totalLen
            exactLineEnd = 0
            frontierState = .normal
            isComplete = true
            return
        }

        let startCheckpoint = states.count - 1
        var offset = min(lineStarts[startCheckpoint], totalLen)
        var currentState = states[startCheckpoint]
        var lineIndex = startCheckpoint * Self.strideLines
        var processedLines = 0

        while offset < totalLen {
            if let maxLines, processedLines >= maxLines {
                break
            }
            let nextLineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let lineEnd = nextLineRange.location + nextLineRange.length
            currentState = SyntaxHighlighter.advanceLexicalState(
                in: nsText,
                range: NSRange(location: offset, length: max(0, lineEnd - offset)),
                initialState: currentState,
                language: language
            )
            offset = lineEnd
            lineIndex += 1
            processedLines += 1
            if lineIndex % Self.strideLines == 0 && offset < totalLen {
                states.append(currentState)
                lineStarts.append(offset)
            }
            if lineEnd <= nextLineRange.location {
                break
            }
        }

        exactEndOffset = offset
        exactLineEnd = lineIndex
        frontierState = currentState
        isComplete = (offset >= totalLen)
    }

    /// Fast lexical state lookup that never blocks the main thread on far jumps:
    /// when `targetOffset` lies far past the exact checkpoint frontier, scans only a bounded
    /// `approximateLookbackLines` window before `targetOffset` and reports `isExact: false`.
    func lookupEntryState(
        atUTF16Offset targetOffset: Int,
        in nsText: NSString,
        language: CodeLanguage,
        approximateLookbackLines: Int = LexicalCheckpointTable.approximateLookbackLines
    ) -> LexicalEntryLookup {
        let clamped = max(0, min(targetOffset, nsText.length))
        guard clamped > 0, !lineStarts.isEmpty, states.count == lineStarts.count else {
            return LexicalEntryLookup(state: .normal, isExact: true)
        }
        guard language != .plainText, language != .markdown, language != .json, language != .diff else {
            return LexicalEntryLookup(state: .normal, isExact: true)
        }

        // Exact path when covered by the built checkpoint frontier.
        if isComplete || clamped <= exactEndOffset {
            return LexicalEntryLookup(
                state: exactEntryState(atUTF16Offset: clamped, in: nsText, language: language),
                isExact: true
            )
        }

        // Far jump past exact frontier: compute immediate bounded-window approximate state.
        let lookbackStart = Self.lookbackLineStartOffset(
            from: clamped,
            linesBack: max(1, approximateLookbackLines),
            in: nsText
        )
        // If lookback actually reaches back into our exact frontier, upgrade to exact!
        if lookbackStart <= exactEndOffset {
            return LexicalEntryLookup(
                state: exactEntryState(atUTF16Offset: clamped, in: nsText, language: language),
                isExact: true
            )
        }
        let approxState = SyntaxHighlighter.advanceLexicalState(
            in: nsText,
            range: NSRange(location: lookbackStart, length: clamped - lookbackStart),
            initialState: .normal,
            language: language
        )
        return LexicalEntryLookup(state: approxState, isExact: false)
    }

    func entryState(atUTF16Offset targetOffset: Int, in nsText: NSString, language: CodeLanguage) -> LexicalBlockState {
        let clamped = max(0, min(targetOffset, nsText.length))
        guard clamped > 0, !lineStarts.isEmpty, states.count == lineStarts.count else {
            return .normal
        }
        return exactEntryState(atUTF16Offset: clamped, in: nsText, language: language)
    }

    private func exactEntryState(atUTF16Offset clamped: Int, in nsText: NSString, language: CodeLanguage) -> LexicalBlockState {
        // Binary search for the nearest checkpoint with lineStarts[idx] <= clamped
        var lo = 0
        var hi = lineStarts.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= clamped {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let startOffset = lineStarts[best]
        let startState = states[best]
        guard clamped > startOffset else { return startState }
        return SyntaxHighlighter.advanceLexicalState(
            in: nsText,
            range: NSRange(location: startOffset, length: clamped - startOffset),
            initialState: startState,
            language: language
        )
    }

    static func lookbackLineStartOffset(from offset: Int, linesBack: Int, in nsText: NSString) -> Int {
        var pos = max(0, min(offset, nsText.length))
        pos = nsText.lineRange(for: NSRange(location: pos, length: 0)).location
        var remaining = linesBack
        while remaining > 0 && pos > 0 {
            let prevRange = nsText.lineRange(for: NSRange(location: pos - 1, length: 0))
            pos = prevRange.location
            remaining -= 1
        }
        return pos
    }
}

// MARK: - High-Speed Async Viewport Syntax Highlighter

final class SyntaxHighlighter: @unchecked Sendable {
    static let shared = SyntaxHighlighter()

    private let identifierRegex = try! NSRegularExpression(pattern: #"\b[A-Za-z_][A-Za-z0-9_]*\b"#)
    private let functionCallRegex = try! NSRegularExpression(pattern: #"\b([a-z_][A-Za-z0-9_]*)\s*\("#)
    private let memberAccessRegex = try! NSRegularExpression(pattern: #"(?:^|[\s(\[,=])\.([A-Za-z_][A-Za-z0-9_]*)\b"#)
    private let parameterLabelRegex = try! NSRegularExpression(pattern: #"(?:^|[\s(,])([a-z_][A-Za-z0-9_]*)\s*:(?!:)"#)
    private let numberRegex = try! NSRegularExpression(pattern: #"\b(?:0x[0-9A-Fa-f_]+|0b[01_]+|\d[\d_]*(?:\.[\d_]+)?)\b"#)
    private let attributeRegex = try! NSRegularExpression(pattern: #"(?:@[A-Za-z_][A-Za-z0-9_]*|#[A-Za-z_][A-Za-z0-9_]*)"#)
    private let stringDoubleRegex = try! NSRegularExpression(pattern: #""(?:\\.|[^"\\\n])*""#)
    private let markdownHeadingRegex = try! NSRegularExpression(pattern: #"^#{1,6}\s+.*$"#, options: [.anchorsMatchLines])
    private let markdownCodeRegex = try! NSRegularExpression(pattern: #"`[^`\n]+`"#)
    private let jsonKeyRegex = try! NSRegularExpression(pattern: #""([^"\\\n]|\\.)*"\s*(?=:)"#)
    private let diffHeaderRegex = try! NSRegularExpression(pattern: #"^(?:diff --git|index|---|\+\+\+|commit|Author:|Date:).*$"#, options: [.anchorsMatchLines])
    private let diffHunkRegex = try! NSRegularExpression(pattern: #"^@@.*@@.*$"#, options: [.anchorsMatchLines])
    private let diffAddRegex = try! NSRegularExpression(pattern: #"^\+.*$"#, options: [.anchorsMatchLines])
    private let diffDeleteRegex = try! NSRegularExpression(pattern: #"^-.*$"#, options: [.anchorsMatchLines])

    static func semanticTokenColorHex(for tokenType: String, palette: ThemePalette) -> UInt32? {
        switch tokenType {
        case "type", "class", "struct", "enum", "interface", "typeParameter", "namespace":
            return palette.typeNameHex
        case "function", "method":
            return palette.functionHex
        case "property", "enumMember", "macro", "decorator", "event":
            return palette.attributeHex
        case "number":
            return palette.numberHex
        case "string":
            return palette.stringHex
        case "comment":
            return palette.commentHex
        case "keyword":
            return palette.keywordHex
        case "operator":
            return palette.operatorHex
        default:
            return nil
        }
    }

    /// Computes syntax highlight tokens for a slice of document text.
    /// Locations in returned tokens are relative to the full document (`baseOffset + localLocation`).
    func tokenize(
        slice: String,
        baseOffset: Int,
        language: CodeLanguage,
        palette: ThemePalette = ThemePalette.palette(for: .zedOneDark),
        initialState: LexicalBlockState = .normal,
        customLanguage: CustomLanguageConfig? = nil
    ) -> [HighlightToken] {
        guard (language != .plainText || customLanguage != nil), !slice.isEmpty else { return [] }
        let nsSlice = slice as NSString
        let fullRange = NSRange(location: 0, length: nsSlice.length)

        var tokens: [HighlightToken] = []
        tokens.reserveCapacity(max(32, nsSlice.length / 16))

        if language == .markdown {
            for m in markdownHeadingRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.attributeHex))
            }
            for m in markdownCodeRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.stringHex))
            }
            return tokens
        }

        if language == .json {
            for m in numberRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.numberHex))
            }
            for m in stringDoubleRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.stringHex))
            }
            for m in jsonKeyRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.attributeHex))
            }
            return tokens
        }

        if language == .diff {
            for m in diffAddRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.stringHex))
            }
            for m in diffDeleteRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.attributeHex))
            }
            for m in diffHunkRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.operatorHex))
            }
            for m in diffHeaderRegex.matches(in: slice, range: fullRange) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.functionHex))
            }
            return tokens
        }

        // 1. Lex strings and comments in a single left-to-right pass so comments inside strings
        //    (e.g. `"https://example.com"`, `"#ff0055"`) and quotes inside comments are never miscolored.
        let effectiveLang: CodeLanguage
        if language == .plainText, let custom = customLanguage {
            let comment = custom.lineComment?.trimmingCharacters(in: .whitespaces) ?? "//"
            effectiveLang = comment == "#" ? .python : .swift
        } else {
            effectiveLang = language
        }
        let protectedSpans = scanStringsAndComments(
            nsSlice: nsSlice,
            language: effectiveLang,
            palette: palette,
            initialState: initialState,
            customLineComment: customLanguage?.lineComment
        )
        let keywords: Set<String>
        if let customKW = customLanguage?.keywords, !customKW.isEmpty {
            keywords = Set(customKW)
        } else {
            keywords = LanguageKeywords.keywordSet(for: language)
        }

        // 2. Numbers (outside strings/comments)
        for m in numberRegex.matches(in: slice, range: fullRange) where !overlapsProtected(m.range, in: protectedSpans) {
            tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.numberHex))
        }

        // 3. Identifiers -> Keywords & PascalCase Type Names
        for m in identifierRegex.matches(in: slice, range: fullRange) where !overlapsProtected(m.range, in: protectedSpans) {
            let word = nsSlice.substring(with: m.range)
            if keywords.contains(word) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.keywordHex))
            } else if let first = word.first, first.isUppercase, word.count > 1 {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.typeNameHex))
            }
        }

        // 3b. Dot-member access / enum cases (e.g. `.macOS`, `.v14`) and named parameter labels (`name:`)
        if language == .swift {
            for m in memberAccessRegex.matches(in: slice, range: fullRange) where m.numberOfRanges > 1 {
                let memberRange = m.range(at: 1)
                guard !overlapsProtected(memberRange, in: protectedSpans) else { continue }
                let word = nsSlice.substring(with: memberRange)
                if !keywords.contains(word) {
                    tokens.append(HighlightToken(range: shifted(memberRange, by: baseOffset), colorHex: palette.operatorHex))
                }
            }
            for m in parameterLabelRegex.matches(in: slice, range: fullRange) where m.numberOfRanges > 1 {
                let labelRange = m.range(at: 1)
                guard !overlapsProtected(labelRange, in: protectedSpans) else { continue }
                let word = nsSlice.substring(with: labelRange)
                if !keywords.contains(word) {
                    tokens.append(HighlightToken(range: shifted(labelRange, by: baseOffset), colorHex: palette.operatorHex))
                }
            }
        }

        // 4. Function calls
        for m in functionCallRegex.matches(in: slice, range: fullRange) where m.numberOfRanges > 1 {
            let fnRange = m.range(at: 1)
            guard !overlapsProtected(fnRange, in: protectedSpans) else { continue }
            let word = nsSlice.substring(with: fnRange)
            if !keywords.contains(word) {
                tokens.append(HighlightToken(range: shifted(fnRange, by: baseOffset), colorHex: palette.functionHex))
            }
        }

        // 5. Attributes / Macros (`@MainActor`, `#selector`, etc.)
        if language == .swift || language == .python || language == .rust || language == .c {
            for m in attributeRegex.matches(in: slice, range: fullRange) where !overlapsProtected(m.range, in: protectedSpans) {
                tokens.append(HighlightToken(range: shifted(m.range, by: baseOffset), colorHex: palette.attributeHex))
            }
        }

        // 6. Emit non-overlapping string and comment spans from pass 1
        for span in protectedSpans {
            tokens.append(HighlightToken(range: shifted(span.range, by: baseOffset), colorHex: span.colorHex))
        }

        return tokens
    }

    private struct ProtectedSpan {
        let range: NSRange
        let colorHex: UInt32
    }

    /// Advances only the multi-line block lexical state across `range` without allocating tokens.
    /// Used by `LexicalCheckpointTable` to maintain 1-byte checkpoints every 128 lines.
    static func advanceLexicalState(
        in nsText: NSString,
        range: NSRange,
        initialState: LexicalBlockState,
        language: CodeLanguage
    ) -> LexicalBlockState {
        let end = min(nsText.length, range.location + range.length)
        guard range.location < end else { return initialState }

        let usesHashComment = (language == .python || language == .shell || language == .yaml || language == .toml)
        let usesSlashComment = (language == .swift || language == .rust || language == .typescript
            || language == .javascript || language == .c || language == .css || language == .go)
        let usesSingleQuoteStrings = (language == .python || language == .javascript || language == .typescript || language == .shell || language == .yaml || language == .toml)
        let usesCharLiterals = (language == .c || language == .go)
        let usesBacktickStrings = (language == .javascript || language == .typescript || language == .go)
        let usesTripleQuotes = (language == .python || language == .swift)

        let quoteD: unichar = 0x22
        let quoteS: unichar = 0x27
        let backtick: unichar = 0x60
        let backslash: unichar = 0x5C
        let slash: unichar = 0x2F
        let star: unichar = 0x2A
        let hash: unichar = 0x23
        let newline: unichar = 0x0A
        let cr: unichar = 0x0D

        var state = initialState
        var i = range.location

        while i < end {
            let ch = nsText.character(at: i)
            switch state {
            case .blockComment:
                if ch == star && i + 1 < end && nsText.character(at: i + 1) == slash {
                    state = .normal
                    i += 2
                } else {
                    i += 1
                }
            case .tripleDoubleQuote:
                if ch == backslash {
                    i = min(end, i + 2)
                } else if ch == quoteD && i + 2 < end && nsText.character(at: i + 1) == quoteD && nsText.character(at: i + 2) == quoteD {
                    state = .normal
                    i += 3
                } else {
                    i += 1
                }
            case .tripleSingleQuote:
                if ch == backslash {
                    i = min(end, i + 2)
                } else if ch == quoteS && i + 2 < end && nsText.character(at: i + 1) == quoteS && nsText.character(at: i + 2) == quoteS {
                    state = .normal
                    i += 3
                } else {
                    i += 1
                }
            case .backtickString:
                if language != .go && ch == backslash {
                    i = min(end, i + 2)
                } else if ch == backtick {
                    state = .normal
                    i += 1
                } else {
                    i += 1
                }
            case .normal:
                let next: unichar = (i + 1 < end) ? nsText.character(at: i + 1) : 0
                if usesSlashComment && ch == slash && next == slash {
                    i += 2
                    while i < end {
                        let c = nsText.character(at: i)
                        if language == .c && c == backslash {
                            if i + 1 < end && nsText.character(at: i + 1) == newline {
                                i += 2
                                continue
                            } else if i + 2 < end && nsText.character(at: i + 1) == cr && nsText.character(at: i + 2) == newline {
                                i += 3
                                continue
                            }
                        }
                        if c == newline { break }
                        i += 1
                    }
                    continue
                }
                if usesHashComment && ch == hash {
                    i += 1
                    while i < end && nsText.character(at: i) != newline { i += 1 }
                    continue
                }
                if usesSlashComment && ch == slash && next == star {
                    state = .blockComment
                    i += 2
                    continue
                }
                if usesTripleQuotes && ch == quoteD && i + 2 < end && nsText.character(at: i + 1) == quoteD && nsText.character(at: i + 2) == quoteD {
                    state = .tripleDoubleQuote
                    i += 3
                    continue
                }
                if language == .python && ch == quoteS && i + 2 < end && nsText.character(at: i + 1) == quoteS && nsText.character(at: i + 2) == quoteS {
                    state = .tripleSingleQuote
                    i += 3
                    continue
                }
                if ch == quoteD || (usesSingleQuoteStrings && ch == quoteS) || (usesCharLiterals && ch == quoteS) {
                    let delim = ch
                    i += 1
                    while i < end {
                        let c = nsText.character(at: i)
                        if c == newline { break }
                        if c == backslash {
                            if i + 1 < end && nsText.character(at: i + 1) == newline {
                                i += 2
                                continue
                            } else if i + 2 < end && nsText.character(at: i + 1) == cr && nsText.character(at: i + 2) == newline {
                                i += 3
                                continue
                            }
                            i = min(end, i + 2)
                            continue
                        }
                        i += 1
                        if c == delim { break }
                    }
                    continue
                }
                if usesBacktickStrings && ch == backtick {
                    state = .backtickString
                    i += 1
                    continue
                }
                i += 1
            }
        }
        return state
    }

    private func scanStringsAndComments(
        nsSlice: NSString,
        language: CodeLanguage,
        palette: ThemePalette,
        initialState: LexicalBlockState = .normal,
        customLineComment: String? = nil
    ) -> [ProtectedSpan] {
        let length = nsSlice.length
        guard length > 0 else { return [] }

        let customCommentTrimmed = customLineComment?.trimmingCharacters(in: .whitespaces)
        let customCommentUnits: [unichar]? = {
            guard let c = customCommentTrimmed, !c.isEmpty, c != "//", c != "#" else { return nil }
            let ns = c as NSString
            return (0..<ns.length).map { ns.character(at: $0) }
        }()
        let usesHashComment = (customCommentTrimmed == "#")
            || (customCommentTrimmed == nil && (language == .python || language == .shell || language == .yaml || language == .toml))
        let usesSlashComment = (customCommentTrimmed == "//")
            || (customCommentTrimmed == nil && (language == .swift || language == .rust || language == .typescript
                || language == .javascript || language == .c || language == .css || language == .go))
        let usesSingleQuoteStrings = (language == .python || language == .javascript || language == .typescript || language == .shell || language == .yaml || language == .toml)
        let usesCharLiterals = (language == .c || language == .go)
        let usesBacktickStrings = (language == .javascript || language == .typescript || language == .go)
        let usesTripleQuotes = (language == .python || language == .swift)

        var spans: [ProtectedSpan] = []
        var i = 0

        let quoteD: unichar = 0x22     // "
        let quoteS: unichar = 0x27     // '
        let backtick: unichar = 0x60   // `
        let backslash: unichar = 0x5C  // \
        let slash: unichar = 0x2F      // /
        let star: unichar = 0x2A       // *
        let hash: unichar = 0x23       // #
        let newline: unichar = 0x0A    // \n
        let cr: unichar = 0x0D         // \r

        // Continue any multi-line comment or string carried in from the nearest 128-line checkpoint.
        switch initialState {
        case .normal:
            break
        case .blockComment:
            let start = 0
            while i < length {
                if nsSlice.character(at: i) == star && i + 1 < length && nsSlice.character(at: i + 1) == slash {
                    i += 2
                    break
                }
                i += 1
            }
            spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.commentHex))
        case .tripleDoubleQuote, .tripleSingleQuote:
            let delim: unichar = (initialState == .tripleDoubleQuote) ? quoteD : quoteS
            let start = 0
            while i < length {
                let c = nsSlice.character(at: i)
                if c == backslash {
                    i = min(length, i + 2)
                    continue
                }
                if c == delim && i + 2 < length && nsSlice.character(at: i + 1) == delim && nsSlice.character(at: i + 2) == delim {
                    i += 3
                    break
                }
                i += 1
            }
            spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.stringHex))
        case .backtickString:
            let start = 0
            while i < length {
                let c = nsSlice.character(at: i)
                if language != .go && c == backslash {
                    i = min(length, i + 2)
                    continue
                }
                i += 1
                if c == backtick { break }
            }
            spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.stringHex))
        }

        while i < length {
            let ch = nsSlice.character(at: i)
            let next: unichar = (i + 1 < length) ? nsSlice.character(at: i + 1) : 0

            // Line comment (`//` or `#`), supporting C/C++ escaped-EOL line continuations
            if usesSlashComment && ch == slash && next == slash {
                let start = i
                i += 2
                while i < length {
                    let c = nsSlice.character(at: i)
                    if language == .c && c == backslash {
                        if i + 1 < length && nsSlice.character(at: i + 1) == newline {
                            i += 2
                            continue
                        } else if i + 2 < length && nsSlice.character(at: i + 1) == cr && nsSlice.character(at: i + 2) == newline {
                            i += 3
                            continue
                        }
                    }
                    if c == newline { break }
                    i += 1
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: i - start), colorHex: palette.commentHex))
                continue
            }
            if usesHashComment && ch == hash {
                let start = i
                i += 1
                while i < length && nsSlice.character(at: i) != newline {
                    i += 1
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: i - start), colorHex: palette.commentHex))
                continue
            }
            if let units = customCommentUnits, i + units.count <= length {
                var matched = true
                for k in 0..<units.count where nsSlice.character(at: i + k) != units[k] {
                    matched = false
                    break
                }
                if matched {
                    let start = i
                    i += units.count
                    while i < length && nsSlice.character(at: i) != newline {
                        i += 1
                    }
                    spans.append(ProtectedSpan(range: NSRange(location: start, length: i - start), colorHex: palette.commentHex))
                    continue
                }
            }

            // Block comment (`/* ... */`)
            if usesSlashComment && ch == slash && next == star {
                let start = i
                i += 2
                while i < length {
                    if nsSlice.character(at: i) == star && i + 1 < length && nsSlice.character(at: i + 1) == slash {
                        i += 2
                        break
                    }
                    i += 1
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: i - start), colorHex: palette.commentHex))
                continue
            }

            // Triple-quoted strings (`"""..."""` or `'''...'''`)
            if usesTripleQuotes && (ch == quoteD || (language == .python && ch == quoteS))
                && i + 2 < length
                && nsSlice.character(at: i + 1) == ch
                && nsSlice.character(at: i + 2) == ch {
                let delim = ch
                let start = i
                i += 3
                while i < length {
                    let c = nsSlice.character(at: i)
                    if c == backslash {
                        i = min(length, i + 2)
                        continue
                    }
                    if c == delim && i + 2 < length && nsSlice.character(at: i + 1) == delim && nsSlice.character(at: i + 2) == delim {
                        i += 3
                        break
                    }
                    i += 1
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.stringHex))
                continue
            }

            // Single-line double-quoted, single-quoted string, or C/Go char literal (`'/*'`, `'\''`)
            if ch == quoteD || (usesSingleQuoteStrings && ch == quoteS) || (usesCharLiterals && ch == quoteS) {
                let delim = ch
                let start = i
                i += 1
                while i < length {
                    let c = nsSlice.character(at: i)
                    if c == newline {
                        // Terminate unclosed string at end of line to prevent runaway highlighting.
                        break
                    }
                    if c == backslash {
                        // Handle escaped EOL continuation (`\` followed by `\n` or `\r\n`) safely
                        if i + 1 < length && nsSlice.character(at: i + 1) == newline {
                            i += 2
                            continue
                        } else if i + 2 < length && nsSlice.character(at: i + 1) == cr && nsSlice.character(at: i + 2) == newline {
                            i += 3
                            continue
                        }
                        i = min(length, i + 2)
                        continue
                    }
                    i += 1
                    if c == delim {
                        break
                    }
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.stringHex))
                continue
            }

            // Backtick template/raw string
            if usesBacktickStrings && ch == backtick {
                let start = i
                i += 1
                while i < length {
                    let c = nsSlice.character(at: i)
                    if language != .go && c == backslash {
                        i = min(length, i + 2)
                        continue
                    }
                    i += 1
                    if c == backtick {
                        break
                    }
                }
                spans.append(ProtectedSpan(range: NSRange(location: start, length: min(i, length) - start), colorHex: palette.stringHex))
                continue
            }

            i += 1
        }

        return spans
    }

    /// Binary searches sorted non-overlapping protected spans in O(log S).
    private func overlapsProtected(_ range: NSRange, in spans: [ProtectedSpan]) -> Bool {
        guard !spans.isEmpty else { return false }
        let targetStart = range.location
        let targetEnd = range.location + range.length
        var lo = 0
        var hi = spans.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let span = spans[mid].range
            let spanEnd = span.location + span.length
            if targetEnd <= span.location {
                hi = mid - 1
            } else if targetStart >= spanEnd {
                lo = mid + 1
            } else {
                return true
            }
        }
        return false
    }

    private func shifted(_ range: NSRange, by offset: Int) -> NSRange {
        NSRange(location: range.location + offset, length: range.length)
    }
}
