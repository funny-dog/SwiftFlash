import Foundation

// MARK: - Lightweight Native Markdown AST

enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

struct MarkdownImageItem: Identifiable, Equatable, Sendable {
    let id: Int
    let alt: String
    let source: String
    let linkURL: String?
    let requestedWidth: CGFloat?

    init(id: Int, alt: String, source: String, linkURL: String? = nil, requestedWidth: CGFloat? = nil) {
        self.id = id
        self.alt = alt
        self.source = source
        self.linkURL = linkURL
        self.requestedWidth = requestedWidth
    }
}

enum MarkdownInlineSegment: Equatable, Sendable {
    case text(String)
    case image(MarkdownImageItem)
}

struct MarkdownListItem: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let checked: Bool?
    let children: [MarkdownBlock]
}

enum MarkdownBlock: Identifiable, Equatable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case blockquote(id: Int, blocks: [MarkdownBlock])
    case bulletList(id: Int, items: [MarkdownListItem])
    case orderedList(id: Int, start: Int, items: [MarkdownListItem])
    case table(id: Int, headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case thematicBreak(id: Int)
    case images(id: Int, items: [MarkdownImageItem])

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .codeBlock(let id, _, _),
             .blockquote(let id, _),
             .bulletList(let id, _),
             .orderedList(let id, _, _),
             .table(let id, _, _, _),
             .thematicBreak(let id),
             .images(let id, _):
            return id
        }
    }
}

struct MarkdownBlockSourceSpan: Equatable, Sendable {
    let blockID: Int
    /// 1-based inclusive start line in source Markdown.
    let startLine: Int
    /// 1-based inclusive end line in source Markdown.
    let endLine: Int
}

enum MarkdownScrollMapper: Sendable {
    struct PreviewTarget: Equatable, Sendable {
        let blockID: Int
        /// Clamped progress in [0, 1] inside the target block.
        let fractionWithinBlock: Double
    }

    private static func clamp01(_ value: Double) -> Double {
        if !value.isFinite { return 0 }
        return min(1, max(0, value))
    }

    static func previewTarget(forSourceLine line: Int, in document: MarkdownDocument) -> PreviewTarget? {
        guard !document.blockSpans.isEmpty else { return nil }
        let clampedLine = max(1, line)
        let spans = document.blockSpans
        if clampedLine <= spans[0].startLine {
            return PreviewTarget(blockID: spans[0].blockID, fractionWithinBlock: 0)
        }
        if let last = spans.last, clampedLine >= last.endLine {
            return PreviewTarget(blockID: last.blockID, fractionWithinBlock: 1)
        }
        for (idx, span) in spans.enumerated() {
            if clampedLine >= span.startLine && clampedLine <= span.endLine {
                let height = Double(max(1, span.endLine - span.startLine + 1))
                let frac = clamp01(Double(clampedLine - span.startLine) / height)
                return PreviewTarget(blockID: span.blockID, fractionWithinBlock: frac)
            }
            if idx + 1 < spans.count {
                let next = spans[idx + 1]
                if clampedLine > span.endLine && clampedLine < next.startLine {
                    return PreviewTarget(blockID: next.blockID, fractionWithinBlock: 0)
                }
            }
        }
        return PreviewTarget(blockID: spans[0].blockID, fractionWithinBlock: 0)
    }

    static func sourceLine(forBlockID blockID: Int, fractionWithinBlock: Double, in document: MarkdownDocument) -> Int {
        guard let span = document.blockSpans.first(where: { $0.blockID == blockID }) else {
            return sourceLine(forScrollFraction: fractionWithinBlock, in: document)
        }
        let f = clamp01(fractionWithinBlock)
        let range = max(0, span.endLine - span.startLine)
        return span.startLine + Int((f * Double(range)).rounded())
    }

    static func sourceLine(forScrollFraction fraction: Double, in document: MarkdownDocument) -> Int {
        let total = max(1, document.lineCount)
        let f = clamp01(fraction)
        return max(1, min(total, 1 + Int((f * Double(max(0, total - 1))).rounded())))
    }
}

struct MarkdownDocument: Equatable, Sendable {
    static let empty = MarkdownDocument(blocks: [], blockSpans: [], lineCount: 0)

    let blocks: [MarkdownBlock]
    let blockSpans: [MarkdownBlockSourceSpan]
    let lineCount: Int

    init(blocks: [MarkdownBlock], blockSpans: [MarkdownBlockSourceSpan] = [], lineCount: Int = 0) {
        self.blocks = blocks
        self.blockSpans = blockSpans
        self.lineCount = lineCount
    }

    func sourceSpan(forBlockID blockID: Int) -> MarkdownBlockSourceSpan? {
        blockSpans.first { $0.blockID == blockID }
    }

    // ponytail: zero-dependency line-based GFM block parser (depth cap 8);
    // swap to apple/swift-markdown if full CommonMark edge-case parity is ever needed.
    private static let maxNestingDepth = 8

    static func parse(_ source: String) -> MarkdownDocument {
        guard !source.isEmpty else { return .empty }
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var nextID = 0
        var spans: [MarkdownBlockSourceSpan] = []
        let blocks = parseLines(lines, depth: 0, nextID: &nextID, lineOffset: 0, topLevelSpans: &spans)
        return MarkdownDocument(blocks: blocks, blockSpans: spans, lineCount: lines.count)
    }

    static func codeLanguage(for infoString: String?) -> CodeLanguage {
        guard let raw = infoString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .plainText
        }
        let token = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first.map(String.init)?.lowercased() ?? ""
        switch token {
        case "swift": return .swift
        case "rs", "rust": return .rust
        case "py", "python", "pyi": return .python
        case "ts", "tsx", "typescript", "mts", "cts": return .typescript
        case "js", "jsx", "javascript", "mjs", "cjs": return .javascript
        case "json", "jsonc": return .json
        case "md", "markdown": return .markdown
        case "sh", "bash", "zsh", "shell", "console": return .shell
        case "c", "h", "cpp", "c++", "cc", "cxx", "hpp", "objc", "obj-c", "m", "mm": return .c
        case "go", "golang": return .go
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "html", "htm", "xml", "svg", "plist": return .html
        case "css", "scss", "sass", "less": return .css
        case "diff", "patch": return .diff
        default: return .plainText
        }
    }

    static func isMermaidLanguage(_ infoString: String?) -> Bool {
        guard let raw = infoString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let token = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first.map(String.init)?.lowercased() ?? ""
        return token == "mermaid" || token == "mmd"
    }

    /// Splits inline text containing `![alt](src)`, `[![alt](src)](link)`, or `<img ...>` into segments.
    static func extractInlineSegments(_ text: String) -> [MarkdownInlineSegment] {
        guard text.contains("![") || text.lowercased().contains("<img") else {
            return [.text(text)]
        }

        var segments: [MarkdownInlineSegment] = []
        var buffer = ""
        var idx = text.startIndex
        var nextID = 0

        func flushBuffer() {
            if !buffer.isEmpty {
                segments.append(.text(buffer))
                buffer = ""
            }
        }

        while idx < text.endIndex {
            // Skip inline code spans (`...` or ``...``) so example image syntax is never rendered or fetched.
            if text[idx] == "`" {
                var tickCount = 0
                var cursor = idx
                while cursor < text.endIndex && text[cursor] == "`" {
                    tickCount += 1
                    cursor = text.index(after: cursor)
                }
                let fence = String(repeating: "`", count: tickCount)
                var search = cursor
                var closedEnd: String.Index?
                while let range = text.range(of: fence, range: search..<text.endIndex) {
                    let afterMatch = range.upperBound
                    let prevIsTick = range.lowerBound > cursor && text[text.index(before: range.lowerBound)] == "`"
                    let nextIsTick = afterMatch < text.endIndex && text[afterMatch] == "`"
                    if !prevIsTick && !nextIsTick {
                        closedEnd = afterMatch
                        break
                    }
                    search = afterMatch
                }
                if let end = closedEnd {
                    buffer.append(contentsOf: text[idx..<end])
                    idx = end
                } else {
                    buffer.append(contentsOf: text[idx..<cursor])
                    idx = cursor
                }
                continue
            }
            if let parsed = parseImageToken(in: text, from: idx, id: nextID) {
                flushBuffer()
                segments.append(.image(parsed.item))
                nextID += 1
                idx = parsed.endIndex
            } else {
                buffer.append(text[idx])
                idx = text.index(after: idx)
            }
        }
        flushBuffer()
        return segments
    }

    // MARK: - Block Parser

    private static func allocateID(_ nextID: inout Int) -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private static func parseLines(_ lines: [String], depth: Int, nextID: inout Int) -> [MarkdownBlock] {
        var ignoredSpans: [MarkdownBlockSourceSpan] = []
        return parseLines(lines, depth: depth, nextID: &nextID, lineOffset: 0, topLevelSpans: &ignoredSpans)
    }

    private static func parseLines(
        _ lines: [String],
        depth: Int,
        nextID: inout Int,
        lineOffset: Int,
        topLevelSpans: inout [MarkdownBlockSourceSpan]
    ) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var i = 0
        let count = lines.count

        func appendBlock(_ block: MarkdownBlock, startIndex: Int, endExclusive: Int) {
            blocks.append(block)
            if depth == 0 {
                let startLine = lineOffset + startIndex + 1
                let endLine = max(startLine, lineOffset + endExclusive)
                topLevelSpans.append(MarkdownBlockSourceSpan(blockID: block.id, startLine: startLine, endLine: endLine))
            }
        }

        while i < count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Skip HTML comments (single-line or multi-line).
            if trimmed.hasPrefix("<!--") {
                if !trimmed.contains("-->") {
                    i += 1
                    while i < count && !lines[i].contains("-->") {
                        i += 1
                    }
                }
                i += 1
                continue
            }

            // Skip bare HTML layout wrappers (e.g. `<div align="center">`, `</div>`, `<br>`).
            if isIgnorableHTMLWrapperLine(trimmed) {
                i += 1
                continue
            }

            // Fenced code block (``` or ~~~).
            if let fence = parseFenceOpen(line) {
                let blockStart = i
                var codeLines: [String] = []
                i += 1
                while i < count {
                    if isFenceClose(lines[i], char: fence.char, minCount: fence.count) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                appendBlock(.codeBlock(
                    id: allocateID(&nextID),
                    language: fence.language.isEmpty ? nil : fence.language,
                    code: codeLines.joined(separator: "\n")
                ), startIndex: blockStart, endExclusive: i)
                continue
            }

            // ATX heading (# ... ######).
            if let heading = parseATXHeading(line) {
                let blockStart = i
                i += 1
                appendBlock(.heading(id: allocateID(&nextID), level: heading.level, text: heading.text), startIndex: blockStart, endExclusive: i)
                continue
            }

            // Thematic break (---, ***, ___).
            if isThematicBreak(line) {
                let blockStart = i
                i += 1
                appendBlock(.thematicBreak(id: allocateID(&nextID)), startIndex: blockStart, endExclusive: i)
                continue
            }

            // Blockquote (> ...).
            if depth < maxNestingDepth, parseBlockquotePrefix(line) != nil {
                let blockStart = i
                var quotedLines: [String] = []
                while i < count, let stripped = parseBlockquotePrefix(lines[i]) {
                    quotedLines.append(stripped)
                    i += 1
                }
                let inner = parseLines(quotedLines, depth: depth + 1, nextID: &nextID)
                appendBlock(.blockquote(id: allocateID(&nextID), blocks: inner), startIndex: blockStart, endExclusive: i)
                continue
            }

            // GFM Table (header row + separator row).
            if i + 1 < count, let alignments = parseTableSeparator(lines[i + 1], headerLine: line) {
                let rawHeaders = splitTableCells(line)
                if !rawHeaders.isEmpty && rawHeaders.count == alignments.count {
                    let blockStart = i
                    var rows: [[String]] = []
                    i += 2
                    while i < count {
                        let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                        if rowTrimmed.isEmpty || !rowTrimmed.contains("|") {
                            break
                        }
                        if parseFenceOpen(lines[i]) != nil || parseATXHeading(lines[i]) != nil || isThematicBreak(lines[i]) {
                            break
                        }
                        var cells = splitTableCells(lines[i])
                        if cells.count < rawHeaders.count {
                            cells.append(contentsOf: Array(repeating: "", count: rawHeaders.count - cells.count))
                        } else if cells.count > rawHeaders.count {
                            cells = Array(cells.prefix(rawHeaders.count))
                        }
                        rows.append(cells)
                        i += 1
                    }
                    appendBlock(.table(
                        id: allocateID(&nextID),
                        headers: rawHeaders,
                        alignments: alignments,
                        rows: rows
                    ), startIndex: blockStart, endExclusive: i)
                    continue
                }
            }

            // Image-only line: `![alt](src)`, `[![alt](src)](link)`, `<img ...>`, or multiple on one line.
            if let images = parseImageOnlyLine(trimmed, nextID: &nextID) {
                let blockStart = i
                i += 1
                appendBlock(.images(id: allocateID(&nextID), items: images), startIndex: blockStart, endExclusive: i)
                continue
            }

            // Bullet or ordered list.
            if depth < maxNestingDepth, let firstMarker = parseListMarker(line) {
                let blockStart = i
                let listResult = parseList(lines, startIndex: i, firstMarker: firstMarker, depth: depth, nextID: &nextID)
                i = listResult.nextIndex
                var endExclusive = i
                while endExclusive > blockStart + 1 && lines[endExclusive - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                    endExclusive -= 1
                }
                appendBlock(listResult.block, startIndex: blockStart, endExclusive: endExclusive)
                continue
            }

            // Paragraph (or Setext heading when followed by === or ---).
            let blockStart = i
            var paragraphLines: [String] = []
            var setextLevel: Int?
            while i < count {
                let current = lines[i]
                let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                if currentTrimmed.isEmpty {
                    break
                }
                if !paragraphLines.isEmpty, let level = parseSetextUnderline(currentTrimmed) {
                    setextLevel = level
                    i += 1
                    break
                }
                if !paragraphLines.isEmpty {
                    var probeID = nextID
                    if currentTrimmed.hasPrefix("<!--")
                        || isIgnorableHTMLWrapperLine(currentTrimmed)
                        || parseFenceOpen(current) != nil
                        || parseATXHeading(current) != nil
                        || isThematicBreak(current)
                        || (depth < maxNestingDepth && parseBlockquotePrefix(current) != nil)
                        || (depth < maxNestingDepth && parseListMarker(current) != nil)
                        || parseImageOnlyLine(currentTrimmed, nextID: &probeID) != nil
                        || (i + 1 < count && parseTableSeparator(lines[i + 1], headerLine: current) != nil) {
                        break
                    }
                }
                paragraphLines.append(currentTrimmed)
                i += 1
            }

            let joined = joinParagraphLines(paragraphLines)
            if !joined.isEmpty {
                if let level = setextLevel {
                    appendBlock(.heading(id: allocateID(&nextID), level: level, text: joined), startIndex: blockStart, endExclusive: i)
                } else {
                    appendBlock(.paragraph(id: allocateID(&nextID), text: joined), startIndex: blockStart, endExclusive: i)
                }
            }
        }

        return blocks
    }

    // MARK: - Line Matchers

    private struct FenceOpen {
        let char: Character
        let count: Int
        let language: String
    }

    private static func leadingIndentWidth(_ line: String) -> Int {
        var width = 0
        for ch in line {
            if ch == " " {
                width += 1
            } else if ch == "\t" {
                width += 4 - (width % 4)
            } else {
                break
            }
        }
        return width
    }

    private static func stripLeadingIndent(_ line: String, columns: Int) -> String {
        var remaining = columns
        var idx = line.startIndex
        while idx < line.endIndex && remaining > 0 {
            let ch = line[idx]
            if ch == " " {
                remaining -= 1
                idx = line.index(after: idx)
            } else if ch == "\t" {
                let tabWidth = 4
                if remaining >= tabWidth {
                    remaining -= tabWidth
                    idx = line.index(after: idx)
                } else {
                    let spaces = String(repeating: " ", count: tabWidth - remaining)
                    return spaces + line[line.index(after: idx)...]
                }
            } else {
                break
            }
        }
        return String(line[idx...])
    }

    private static func isIgnorableHTMLWrapperLine(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else { return false }
        let range = NSRange(location: 0, length: (trimmed as NSString).length)
        return htmlWrapperRegex.firstMatch(in: trimmed, range: range) != nil
    }

    private static let htmlWrapperRegex = try! NSRegularExpression(
        pattern: #"^</?(?:div|p|br|hr|center|details|summary)(?:\s+[^\s>][^>]*)?\s*/?>$"#,
        options: [.caseInsensitive]
    )

    private static func parseFenceOpen(_ line: String) -> FenceOpen? {
        let indent = leadingIndentWidth(line)
        guard indent <= 3 else { return nil }
        let content = stripLeadingIndent(line, columns: indent)
        guard let first = content.first, first == "`" || first == "~" else { return nil }
        var count = 0
        var idx = content.startIndex
        while idx < content.endIndex && content[idx] == first {
            count += 1
            idx = content.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let info = content[idx...].trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") {
            return nil
        }
        return FenceOpen(char: first, count: count, language: info)
    }

    private static func isFenceClose(_ line: String, char: Character, minCount: Int) -> Bool {
        let indent = leadingIndentWidth(line)
        guard indent <= 3 else { return false }
        let content = stripLeadingIndent(line, columns: indent)
        var count = 0
        var idx = content.startIndex
        while idx < content.endIndex && content[idx] == char {
            count += 1
            idx = content.index(after: idx)
        }
        guard count >= minCount else { return false }
        return content[idx...].trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseATXHeading(_ line: String) -> (level: Int, text: String)? {
        let indent = leadingIndentWidth(line)
        guard indent <= 3 else { return nil }
        let content = stripLeadingIndent(line, columns: indent)
        var level = 0
        var idx = content.startIndex
        while idx < content.endIndex && content[idx] == "#" {
            level += 1
            idx = content.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }
        if idx < content.endIndex && content[idx] != " " && content[idx] != "\t" {
            return nil
        }
        var text = content[idx...].trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("#") {
            var end = text.endIndex
            while end > text.startIndex && text[text.index(before: end)] == "#" {
                end = text.index(before: end)
            }
            if end == text.startIndex || text[text.index(before: end)].isWhitespace {
                text = text[..<end].trimmingCharacters(in: .whitespaces)
            }
        }
        return (level, text)
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let indent = leadingIndentWidth(line)
        guard indent <= 3 else { return false }
        let content = stripLeadingIndent(line, columns: indent)
        var marker: Character?
        var count = 0
        for ch in content {
            if ch == " " || ch == "\t" { continue }
            if ch == "-" || ch == "*" || ch == "_" {
                if let m = marker, m != ch { return false }
                marker = ch
                count += 1
            } else {
                return false
            }
        }
        return count >= 3
    }

    private static func parseSetextUnderline(_ trimmed: String) -> Int? {
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) {
            return 1
        }
        if trimmed.allSatisfy({ $0 == "-" }) {
            return 2
        }
        return nil
    }

    private static func parseBlockquotePrefix(_ line: String) -> String? {
        let indent = leadingIndentWidth(line)
        guard indent <= 3 else { return nil }
        let content = stripLeadingIndent(line, columns: indent)
        guard content.hasPrefix(">") else { return nil }
        var rest = content.dropFirst()
        if rest.first == " " || rest.first == "\t" {
            rest = rest.dropFirst()
        }
        return String(rest)
    }

    // MARK: - Image Parsing (Balanced Parens, Linked Badges & HTML <img>)

    private static func parseImageOnlyLine(_ trimmed: String, nextID: inout Int) -> [MarkdownImageItem]? {
        guard trimmed.contains("![") || trimmed.lowercased().contains("<img") else {
            return nil
        }
        var items: [MarkdownImageItem] = []
        var idx = trimmed.startIndex
        var localID = nextID

        while idx < trimmed.endIndex {
            while idx < trimmed.endIndex && trimmed[idx].isWhitespace {
                idx = trimmed.index(after: idx)
            }
            if idx == trimmed.endIndex { break }
            guard let parsed = parseImageToken(in: trimmed, from: idx, id: localID) else {
                return nil
            }
            items.append(parsed.item)
            localID += 1
            idx = parsed.endIndex
        }

        guard !items.isEmpty else { return nil }
        nextID = localID
        return items
    }

    private static func parseImageToken(
        in text: String,
        from start: String.Index,
        id: Int
    ) -> (item: MarkdownImageItem, endIndex: String.Index)? {
        let rest = text[start...]

        // Linked image: `[![alt](imgSrc)](linkURL)`
        if rest.hasPrefix("[![") {
            let innerStart = text.index(after: start)
            if let inner = parseMarkdownImage(in: text, from: innerStart, id: id, linkURL: nil),
               inner.endIndex < text.endIndex,
               text[inner.endIndex] == "]" {
                let afterCloseBracket = text.index(after: inner.endIndex)
                if let dest = parseParenthesizedDestination(in: text, from: afterCloseBracket) {
                    let linked = MarkdownImageItem(
                        id: id,
                        alt: inner.item.alt,
                        source: inner.item.source,
                        linkURL: dest.destination,
                        requestedWidth: inner.item.requestedWidth
                    )
                    return (linked, dest.endIndex)
                }
            }
        }

        // Standard Markdown image: `![alt](imgSrc "optional title")`
        if rest.hasPrefix("![") {
            return parseMarkdownImage(in: text, from: start, id: id, linkURL: nil)
        }

        // HTML `<img src="..." alt="..." width="...">`
        if rest.first == "<", let htmlImg = parseHTMLImageTag(in: text, from: start, id: id) {
            return htmlImg
        }

        return nil
    }

    private static func parseMarkdownImage(
        in text: String,
        from start: String.Index,
        id: Int,
        linkURL: String?
    ) -> (item: MarkdownImageItem, endIndex: String.Index)? {
        guard text[start...].hasPrefix("![") else { return nil }
        var cursor = text.index(start, offsetBy: 2)
        let altStart = cursor
        while cursor < text.endIndex && text[cursor] != "]" {
            if text[cursor] == "\\" {
                let next = text.index(after: cursor)
                if next < text.endIndex {
                    cursor = text.index(after: next)
                    continue
                }
            }
            cursor = text.index(after: cursor)
        }
        guard cursor < text.endIndex, text[cursor] == "]" else { return nil }
        let alt = String(text[altStart..<cursor])
        let afterBracket = text.index(after: cursor)
        guard let dest = parseParenthesizedDestination(in: text, from: afterBracket), !dest.destination.isEmpty else {
            return nil
        }
        return (MarkdownImageItem(id: id, alt: alt, source: dest.destination, linkURL: linkURL), dest.endIndex)
    }

    /// Parses `(url "optional title")` with support for balanced parentheses (e.g. shields.io badges) and `<angle bracket>` URLs.
    private static func parseParenthesizedDestination(
        in text: String,
        from start: String.Index
    ) -> (destination: String, endIndex: String.Index)? {
        guard start < text.endIndex, text[start] == "(" else { return nil }
        var cursor = text.index(after: start)
        while cursor < text.endIndex && text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
        guard cursor < text.endIndex else { return nil }

        let destination: String
        if text[cursor] == "<" {
            let urlStart = text.index(after: cursor)
            guard let urlEnd = text[urlStart...].firstIndex(of: ">") else { return nil }
            destination = String(text[urlStart..<urlEnd]).trimmingCharacters(in: .whitespaces)
            cursor = text.index(after: urlEnd)
        } else {
            let urlStart = cursor
            var parenDepth = 0
            while cursor < text.endIndex {
                let ch = text[cursor]
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    if parenDepth == 0 {
                        break
                    }
                    parenDepth -= 1
                } else if ch.isWhitespace && parenDepth == 0 {
                    break
                } else if ch == "\\" {
                    let next = text.index(after: cursor)
                    if next < text.endIndex {
                        cursor = text.index(after: next)
                        continue
                    }
                }
                cursor = text.index(after: cursor)
            }
            destination = String(text[urlStart..<cursor])
        }

        while cursor < text.endIndex && text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }

        // Optional title: "..." or '...'
        if cursor < text.endIndex && (text[cursor] == "\"" || text[cursor] == "'") {
            let quote = text[cursor]
            cursor = text.index(after: cursor)
            while cursor < text.endIndex && text[cursor] != quote {
                if text[cursor] == "\\" {
                    let next = text.index(after: cursor)
                    if next < text.endIndex {
                        cursor = text.index(after: next)
                        continue
                    }
                }
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex, text[cursor] == quote else { return nil }
            cursor = text.index(after: cursor)
            while cursor < text.endIndex && text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
        }

        guard cursor < text.endIndex, text[cursor] == ")" else { return nil }
        return (destination, text.index(after: cursor))
    }

    private static let htmlImgSrcRegex = try! NSRegularExpression(
        pattern: #"\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#,
        options: [.caseInsensitive]
    )
    private static let htmlImgAltRegex = try! NSRegularExpression(
        pattern: #"\balt\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let htmlImgWidthRegex = try! NSRegularExpression(
        pattern: #"\bwidth\s*=\s*["']?(\d+(?:\.\d+)?)(?:px)?["']?"#,
        options: [.caseInsensitive]
    )

    private static func parseHTMLImageTag(
        in text: String,
        from start: String.Index,
        id: Int
    ) -> (item: MarkdownImageItem, endIndex: String.Index)? {
        // Avoid allocating slice.lowercased() for the rest of the line on every `<` (O(n^2) fix).
        var cursor = start
        guard text[cursor] == "<" else { return nil }
        let expected: [UInt8] = [0x69, 0x6D, 0x67] // "img"
        for byte in expected {
            cursor = text.index(after: cursor)
            guard cursor < text.endIndex,
                  let ascii = text[cursor].asciiValue else {
                return nil
            }
            let lower = (ascii >= 0x41 && ascii <= 0x5A) ? (ascii + 32) : ascii
            guard lower == byte else { return nil }
        }
        let afterName = text.index(after: cursor)
        guard afterName < text.endIndex,
              text[afterName].isWhitespace || text[afterName] == "/" || text[afterName] == ">" else {
            return nil
        }
        // Scan for closing `>` while respecting quoted attribute values.
        var scan = afterName
        var activeQuote: Character?
        var closeAngle: String.Index?
        while scan < text.endIndex {
            let ch = text[scan]
            if let q = activeQuote {
                if ch == q { activeQuote = nil }
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
            } else if ch == ">" {
                closeAngle = scan
                break
            }
            scan = text.index(after: scan)
        }
        guard let closeAngle else { return nil }
        let tag = String(text[start...closeAngle])
        let nsTag = tag as NSString
        let fullRange = NSRange(location: 0, length: nsTag.length)

        guard let srcMatch = htmlImgSrcRegex.firstMatch(in: tag, range: fullRange) else { return nil }
        let src: String
        if srcMatch.range(at: 1).location != NSNotFound {
            src = nsTag.substring(with: srcMatch.range(at: 1))
        } else if srcMatch.range(at: 2).location != NSNotFound {
            src = nsTag.substring(with: srcMatch.range(at: 2))
        } else if srcMatch.range(at: 3).location != NSNotFound {
            src = nsTag.substring(with: srcMatch.range(at: 3))
        } else {
            return nil
        }
        guard !src.isEmpty else { return nil }

        var alt = ""
        if let altMatch = htmlImgAltRegex.firstMatch(in: tag, range: fullRange) {
            if altMatch.range(at: 1).location != NSNotFound {
                alt = nsTag.substring(with: altMatch.range(at: 1))
            } else if altMatch.range(at: 2).location != NSNotFound {
                alt = nsTag.substring(with: altMatch.range(at: 2))
            }
        }

        var requestedWidth: CGFloat? = nil
        if let wMatch = htmlImgWidthRegex.firstMatch(in: tag, range: fullRange),
           wMatch.range(at: 1).location != NSNotFound,
           let wVal = Double(nsTag.substring(with: wMatch.range(at: 1))) {
            requestedWidth = CGFloat(wVal)
        }

        return (MarkdownImageItem(id: id, alt: alt, source: src, requestedWidth: requestedWidth), text.index(after: closeAngle))
    }

    // MARK: - Table Parsing

    private static func parseTableSeparator(_ line: String, headerLine: String) -> [MarkdownTableAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.contains("|") || headerLine.contains("|") else { return nil }
        guard trimmed.contains("-") else { return nil }
        let cells = splitTableCells(trimmed)
        guard !cells.isEmpty else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(cells.count)
        for rawCell in cells {
            let cell = rawCell.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let leftColon = cell.hasPrefix(":")
            let rightColon = cell.hasSuffix(":")
            var inner = Substring(cell)
            if leftColon { inner = inner.dropFirst() }
            if rightColon && !inner.isEmpty { inner = inner.dropLast() }
            guard !inner.isEmpty, inner.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon {
                alignments.append(.center)
            } else if rightColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func splitTableCells(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") {
            s.removeFirst()
        }
        if s.hasSuffix("|") && !isEscaped(s, index: s.index(before: s.endIndex)) {
            s.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in s {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isEscaped(_ string: String, index: String.Index) -> Bool {
        var backslashes = 0
        var cursor = index
        while cursor > string.startIndex {
            let prev = string.index(before: cursor)
            if string[prev] == "\\" {
                backslashes += 1
                cursor = prev
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    // MARK: - List Parsing

    private struct ListMarker {
        let indent: Int
        let contentIndent: Int
        let isOrdered: Bool
        let startNumber: Int
        let content: String
    }

    private static func parseListMarker(_ line: String) -> ListMarker? {
        let indent = leadingIndentWidth(line)
        let afterIndent = stripLeadingIndent(line, columns: indent)
        guard let first = afterIndent.first else { return nil }

        if first == "-" || first == "*" || first == "+" {
            let rest = afterIndent.dropFirst()
            if rest.isEmpty {
                return ListMarker(indent: indent, contentIndent: indent + 2, isOrdered: false, startNumber: 1, content: "")
            }
            guard rest.first == " " || rest.first == "\t" else { return nil }
            let trimmedContent = rest.drop(while: { $0 == " " || $0 == "\t" })
            let consumed = 1 + (rest.count - trimmedContent.count)
            return ListMarker(
                indent: indent,
                contentIndent: indent + max(2, consumed),
                isOrdered: false,
                startNumber: 1,
                content: String(trimmedContent)
            )
        }

        var idx = afterIndent.startIndex
        var digits = ""
        while idx < afterIndent.endIndex && afterIndent[idx].isASCII && afterIndent[idx].isNumber && digits.count < 9 {
            digits.append(afterIndent[idx])
            idx = afterIndent.index(after: idx)
        }
        guard !digits.isEmpty,
              let number = Int(digits),
              idx < afterIndent.endIndex,
              afterIndent[idx] == "." || afterIndent[idx] == ")" else {
            return nil
        }
        let afterDelimiter = afterIndent.index(after: idx)
        let rest = afterIndent[afterDelimiter...]
        if rest.isEmpty {
            return ListMarker(
                indent: indent,
                contentIndent: indent + digits.count + 2,
                isOrdered: true,
                startNumber: number,
                content: ""
            )
        }
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let trimmedContent = rest.drop(while: { $0 == " " || $0 == "\t" })
        let consumed = digits.count + 1 + (rest.count - trimmedContent.count)
        return ListMarker(
            indent: indent,
            contentIndent: indent + max(digits.count + 2, consumed),
            isOrdered: true,
            startNumber: number,
            content: String(trimmedContent)
        )
    }

    private static func parseTaskCheckbox(_ content: String) -> (checked: Bool?, text: String) {
        if content.hasPrefix("[ ] ") || content == "[ ]" {
            return (false, String(content.dropFirst(min(4, content.count))))
        }
        if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") || content == "[x]" || content == "[X]" {
            return (true, String(content.dropFirst(min(4, content.count))))
        }
        return (nil, content)
    }

    private static func parseList(
        _ lines: [String],
        startIndex: Int,
        firstMarker: ListMarker,
        depth: Int,
        nextID: inout Int
    ) -> (block: MarkdownBlock, nextIndex: Int) {
        let baseIndent = firstMarker.indent
        let isOrdered = firstMarker.isOrdered
        let startNumber = firstMarker.startNumber
        var items: [MarkdownListItem] = []
        var i = startIndex
        var activeMarker: ListMarker? = firstMarker

        while let marker = activeMarker {
            let (checked, initialText) = parseTaskCheckbox(marker.content)
            var textLines: [String] = initialText.isEmpty ? [] : [initialText]
            var childLines: [String] = []
            var collectingChildren = false
            i += 1

            while i < lines.count {
                let current = lines[i]
                let trimmed = current.trimmingCharacters(in: .whitespaces)

                if trimmed.isEmpty {
                    var lookahead = i
                    while lookahead < lines.count && lines[lookahead].trimmingCharacters(in: .whitespaces).isEmpty {
                        lookahead += 1
                    }
                    guard lookahead < lines.count else {
                        i = lookahead
                        break
                    }
                    let nextLine = lines[lookahead]
                    let nextIndent = leadingIndentWidth(nextLine)
                    if nextIndent >= marker.contentIndent
                        || (nextIndent == baseIndent && !isThematicBreak(nextLine) && parseListMarker(nextLine)?.isOrdered == isOrdered) {
                        if collectingChildren {
                            childLines.append("")
                        } else if nextIndent >= marker.contentIndent {
                            collectingChildren = true
                            childLines.append("")
                        }
                        i = lookahead
                        continue
                    } else {
                        i = lookahead
                        break
                    }
                }

                let indent = leadingIndentWidth(current)
                if indent > baseIndent && indent >= min(marker.contentIndent, baseIndent + 2) {
                    let stripped = stripLeadingIndent(current, columns: min(indent, marker.contentIndent))
                    if collectingChildren
                        || parseListMarker(stripped) != nil
                        || parseFenceOpen(stripped) != nil
                        || parseBlockquotePrefix(stripped) != nil
                        || parseATXHeading(stripped) != nil {
                        collectingChildren = true
                        childLines.append(stripped)
                    } else {
                        textLines.append(stripped.trimmingCharacters(in: .whitespaces))
                    }
                    i += 1
                    continue
                }

                break
            }

            let children = childLines.isEmpty
                ? []
                : parseLines(childLines, depth: depth + 1, nextID: &nextID)
            items.append(MarkdownListItem(
                id: allocateID(&nextID),
                text: joinParagraphLines(textLines),
                checked: checked,
                children: children
            ))

            if i < lines.count,
               !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
               !isThematicBreak(lines[i]),
               let nextMarker = parseListMarker(lines[i]),
               nextMarker.indent == baseIndent,
               nextMarker.isOrdered == isOrdered {
                activeMarker = nextMarker
            } else {
                activeMarker = nil
            }
        }

        let block: MarkdownBlock = isOrdered
            ? .orderedList(id: allocateID(&nextID), start: startNumber, items: items)
            : .bulletList(id: allocateID(&nextID), items: items)
        return (block, i)
    }

    private static func joinParagraphLines(_ lines: [String]) -> String {
        guard !lines.isEmpty else { return "" }
        var result = ""
        for (idx, raw) in lines.enumerated() {
            var line = raw
            var hardBreak = false
            if line.hasSuffix("\\") && line.count >= 1 {
                line.removeLast()
                hardBreak = true
            } else if idx < lines.count - 1 && line.hasSuffix("  ") {
                hardBreak = true
            }
            let cleaned = line.trimmingCharacters(in: .whitespaces)
            if idx == 0 {
                result = cleaned
            } else if !cleaned.isEmpty {
                result += hardBreak ? "\n" : " "
                result += cleaned
            }
        }
        return result
    }
}
