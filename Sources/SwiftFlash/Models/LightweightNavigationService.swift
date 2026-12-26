import Foundation

// MARK: - Lightweight Local / Workspace Code Navigation (No-LSP Fallback)

enum NavigationResultSource: String, Equatable, Sendable {
    case lsp
    case localFastSearch
}

struct LightweightNavigationHit: Equatable, Sendable {
    let fileURL: URL
    let relativePath: String
    /// 1-based line number.
    let line: Int
    /// 1-based UTF-16 column number.
    let column: Int
    let preview: String
    let isDefinition: Bool
    let isLocalScope: Bool
}

enum LightweightNavigationService {
    /// Language include globs used when narrowing workspace searches via ripgrep / fallback enumeration.
    static func includeGlob(for language: CodeLanguage) -> String {
        switch language {
        case .swift: return "*.swift"
        case .rust: return "*.rs"
        case .python: return "*.py"
        case .typescript: return "*.ts,*.tsx,*.mts,*.cts"
        case .javascript: return "*.js,*.jsx,*.mjs,*.cjs"
        case .go: return "*.go"
        case .c: return "*.c,*.h,*.cc,*.cpp,*.hpp,*.m,*.mm"
        default: return ""
        }
    }

    static func languageForURL(_ url: URL, fallback: CodeLanguage) -> CodeLanguage {
        let detected = CodeLanguage.detect(from: url, content: "")
        return detected == .plainText ? fallback : detected
    }

    /// Extracts the identifier surrounding a 0-based LSP line/character position.
    static func identifierAt(line: Int, character: Int, in text: String, language: CodeLanguage) -> String? {
        guard line >= 0, !text.isEmpty else { return nil }
        let lines = splitLines(text)
        guard line < lines.count else { return nil }
        let nsLine = lines[line] as NSString
        guard nsLine.length > 0 else { return nil }

        func isIdentChar(_ c: unichar) -> Bool {
            if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x5F {
                return true
            }
            if (language == .typescript || language == .javascript) && c == 0x24 {
                return true
            }
            return false
        }

        let clamped = max(0, min(character, nsLine.length))
        var anchor = clamped
        if anchor < nsLine.length && isIdentChar(nsLine.character(at: anchor)) {
            // keep anchor
        } else if anchor > 0 && isIdentChar(nsLine.character(at: anchor - 1)) {
            anchor -= 1
        } else {
            return nil
        }

        var start = anchor
        while start > 0 && isIdentChar(nsLine.character(at: start - 1)) {
            start -= 1
        }
        var end = anchor + 1
        while end < nsLine.length && isIdentChar(nsLine.character(at: end)) {
            end += 1
        }
        let word = nsLine.substring(with: NSRange(location: start, length: end - start))
        guard !word.isEmpty,
              let first = word.unicodeScalars.first,
              !CharacterSet.decimalDigits.contains(first) else {
            return nil
        }
        let keywords = LanguageKeywords.keywordSet(for: language)
        guard !keywords.contains(word) else { return nil }
        return word
    }

    /// Replaces string literals and comments with spaces (preserving UTF-16 length & indices)
    /// so lexical checks and column offsets never match inside comments or strings.
    static func stripCommentsAndStrings(from line: String, language: CodeLanguage) -> String {
        guard !line.isEmpty else { return "" }
        let usesHash = (language == .python || language == .shell || language == .yaml || language == .toml)
        let usesSlash = (language == .swift || language == .rust || language == .typescript
            || language == .javascript || language == .go || language == .c)
        let usesSingleQuote = (language == .python || language == .typescript || language == .javascript || language == .c || language == .go)
        let usesBacktick = (language == .typescript || language == .javascript || language == .go)

        let ns = line as NSString
        let len = ns.length
        var out = [unichar]()
        out.reserveCapacity(len)

        var i = 0
        while i < len {
            let ch = ns.character(at: i)
            let next: unichar = (i + 1 < len) ? ns.character(at: i + 1) : 0

            if usesHash && ch == 0x23 {
                while i < len { out.append(0x20); i += 1 }
                break
            }
            if usesSlash && ch == 0x2F && next == 0x2F {
                while i < len { out.append(0x20); i += 1 }
                break
            }
            if usesSlash && ch == 0x2F && next == 0x2A {
                out.append(0x20); out.append(0x20); i += 2
                while i < len {
                    let c = ns.character(at: i)
                    let n: unichar = (i + 1 < len) ? ns.character(at: i + 1) : 0
                    out.append(0x20)
                    i += 1
                    if c == 0x2A && n == 0x2F {
                        out.append(0x20)
                        i += 1
                        break
                    }
                }
                continue
            }
            if ch == 0x22 || (usesSingleQuote && ch == 0x27) || (usesBacktick && ch == 0x60) {
                let delim = ch
                out.append(0x20)
                i += 1
                while i < len {
                    let c = ns.character(at: i)
                    if c == 0x5C && !(language == .go && delim == 0x60) && i + 1 < len {
                        out.append(0x20); out.append(0x20)
                        i += 2
                        continue
                    }
                    out.append(0x20)
                    i += 1
                    if c == delim { break }
                }
                continue
            }
            out.append(ch)
            i += 1
        }
        return String(utf16CodeUnits: out, count: out.count)
    }

    // MARK: - Enclosing Function Scope Heuristic

    private static let functionHeaderRegexes: [CodeLanguage: NSRegularExpression] = {
        let patterns: [(CodeLanguage, String)] = [
            (.swift, #"^\s*(?:@[\w()]+\s+)*(?:public|private|fileprivate|internal|open|static|class|override|mutating|nonmutating|nonisolated|final|required|convenience)*\s*(?:func\s+[A-Za-z_]\w*|init\??\s*\()"#),
            (.rust, #"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+|unsafe\s+|const\s+|extern\s+(?:"[^"]*"\s+)?)?fn\s+[A-Za-z_]\w*"#),
            (.python, #"^\s*(?:async\s+)?def\s+[A-Za-z_]\w*\s*\("#),
            (.typescript, #"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?(?:function\s*\*?\s*[A-Za-z_$][\w$]*|(?:const|let|var)\s+[A-Za-z_$][\w$]*\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>|(?:public|private|protected|static|async|override|get|set)\s+[A-Za-z_$][\w$]*\s*\()"#),
            (.javascript, #"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?(?:function\s*\*?\s*[A-Za-z_$][\w$]*|(?:const|let|var)\s+[A-Za-z_$][\w$]*\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>)"#),
            (.go, #"^\s*func\s+(?:\([^)]+\)\s*)?[A-Za-z_]\w*\s*\("#),
            (.c, #"^\s*(?:static\s+|inline\s+|extern\s+|virtual\s+)?[A-Za-z_][\w:*&<> ]+\s+[A-Za-z_]\w*\s*\([^;]*\)\s*(?:const\s*)?\{?"#)
        ]
        var dict: [CodeLanguage: NSRegularExpression] = [:]
        for (lang, pattern) in patterns {
            if let r = try? NSRegularExpression(pattern: pattern) {
                dict[lang] = r
            }
        }
        return dict
    }()

    static func findEnclosingScope(atLine zeroBasedLine: Int, in lines: [String], language: CodeLanguage) -> Range<Int>? {
        guard zeroBasedLine >= 0, zeroBasedLine < lines.count else { return nil }
        guard let fnRegex = functionHeaderRegexes[language] else { return nil }

        if language == .python {
            let cursorLine = lines[zeroBasedLine]
            let cursorIndent = indentationWidth(of: cursorLine)
            let cursorMatchesDef = matches(fnRegex, in: cursorLine)
            var defIdx: Int?
            var defIndent = 0
            if cursorMatchesDef {
                defIdx = zeroBasedLine
                defIndent = cursorIndent
            } else {
                for idx in stride(from: zeroBasedLine - 1, through: 0, by: -1) {
                    let line = lines[idx]
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                    let ind = indentationWidth(of: line)
                    if ind < cursorIndent && matches(fnRegex, in: line) {
                        defIdx = idx
                        defIndent = ind
                        break
                    }
                    if ind == 0 && !matches(fnRegex, in: line) {
                        // Hit top-level non-def statement before finding a def.
                        break
                    }
                }
            }
            guard let start = defIdx else { return nil }
            var end = lines.count
            if start + 1 < lines.count {
                for idx in (start + 1)..<lines.count {
                    let line = lines[idx]
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                    if indentationWidth(of: line) <= defIndent {
                        end = idx
                        break
                    }
                }
            }
            return start..<end
        }

        // Brace-based languages: walk upward tracking closing braces to find innermost function header.
        var braceBalance = 0
        var candidateStart: Int?
        for idx in stride(from: zeroBasedLine, through: 0, by: -1) {
            let cleaned = stripCommentsAndStrings(from: lines[idx], language: language)
            let opens = cleaned.filter { $0 == "{" }.count
            let closes = cleaned.filter { $0 == "}" }.count

            if idx == zeroBasedLine {
                if matches(fnRegex, in: cleaned) {
                    candidateStart = idx
                    break
                }
                braceBalance += opens
                continue
            }

            if matches(fnRegex, in: cleaned) && (braceBalance + opens - closes >= 0) {
                // Ensure the matched header opens a block enclosing `zeroBasedLine`.
                if let range = braceBlockRange(startingAt: idx, in: lines, language: language),
                   range.contains(zeroBasedLine) {
                    candidateStart = idx
                    break
                }
            }
            braceBalance += opens - closes
        }

        guard let start = candidateStart else { return nil }
        return braceBlockRange(startingAt: start, in: lines, language: language)
    }

    private static func braceBlockRange(startingAt startIdx: Int, in lines: [String], language: CodeLanguage) -> Range<Int>? {
        var sawOpen = false
        var depth = 0
        for idx in startIdx..<lines.count {
            let cleaned = stripCommentsAndStrings(from: lines[idx], language: language)
            for ch in cleaned {
                if ch == "{" {
                    sawOpen = true
                    depth += 1
                } else if ch == "}" && sawOpen {
                    depth -= 1
                    if depth == 0 {
                        return startIdx..<(idx + 1)
                    }
                }
            }
            if !sawOpen && idx - startIdx > 8 {
                return nil
            }
        }
        return sawOpen ? startIdx..<lines.count : nil
    }

    // MARK: - Declaration & Local Binding Detection

    static func isDeclarationLine(_ rawLine: String, symbol: String, language: CodeLanguage) -> Bool {
        let line = stripCommentsAndStrings(from: rawLine, language: language)
        let esc = NSRegularExpression.escapedPattern(for: symbol)

        // Reuse SymbolOutlineService for top-level/member symbols (types, funcs, extensions, etc.).
        if let topLevel = SymbolOutlineService.extractLocalSymbols(from: rawLine, language: language)
            .first(where: { $0.name == symbol }) {
            let _ = topLevel
            return true
        }

        let patterns: [String]
        switch language {
        case .swift:
            patterns = [
                #"^\s*(?:public|private|fileprivate|internal|open|static|class|final|lazy|weak|unowned|@[\w()]+\s+)*\s*(?:let|var|associatedtype|case)\s+"# + esc + #"\b"#,
                #"\b(?:guard\s+let|if\s+let|guard\s+var|if\s+var|for\s+)"# + esc + #"\b"#,
                #"^\s*(?:public|private|fileprivate|internal|open)?\s*func\s+"# + esc + #"\b"#
            ]
        case .rust:
            patterns = [
                #"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const|static|type)\s+"# + esc + #"\b"#,
                #"\blet\s+(?:mut\s+)?"# + esc + #"\b"#,
                #"\bfor\s+"# + esc + #"\s+in\b"#
            ]
        case .python:
            patterns = [
                #"^\s*"# + esc + #"\s*(?::[^=]+)?="#,
                #"\bfor\s+"# + esc + #"\s+in\b"#
            ]
        case .typescript, .javascript:
            patterns = [
                #"^\s*(?:export\s+)?(?:declare\s+)?(?:const|let|var|enum)\s+"# + esc + #"\b"#,
                #"^\s*(?:export\s+)?(?:default\s+)?(?:readonly\s+)?(?:public|private|protected|static)?\s*"# + esc + #"\s*(?::|\()"#
            ]
        case .go:
            patterns = [
                #"^\s*(?:var|const|type)\s+"# + esc + #"\b"#,
                #"\b"# + esc + #"\s*:="#,
                #"\bfor\s+(?:[A-Za-z_]\w*\s*,\s*)?"# + esc + #"\s*:="#
            ]
        case .c:
            patterns = [
                #"^\s*(?:static\s+|const\s+|extern\s+|volatile\s+)*(?:unsigned\s+|signed\s+)?[A-Za-z_][\w:*&<>]*\s+\**" + esc + #"\s*(?:=|;|\[|\()"#,
                #"^\s*#define\s+"# + esc + #"\b"#
            ]
        default:
            return false
        }

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern), matches(regex, in: line) {
                return true
            }
        }
        return false
    }

    /// Returns true if `symbol` is bound as a parameter or local variable inside `scopeRange`,
    /// and is NOT the enclosing function's own name.
    static func isLocalBindingOrParameter(
        symbol: String,
        scopeRange: Range<Int>,
        in lines: [String],
        language: CodeLanguage
    ) -> Bool {
        guard !symbol.isEmpty, scopeRange.lowerBound < lines.count else { return false }
        let headerLine = stripCommentsAndStrings(from: lines[scopeRange.lowerBound], language: language)

        // Never treat the function's own name as a local variable.
        if isFunctionHeaderName(symbol, in: headerLine, language: language) {
            return false
        }

        // Collect signature text (up to first `{` or `:` for Python).
        var sigParts: [String] = []
        let sigLimit = min(scopeRange.upperBound, scopeRange.lowerBound + 6)
        for idx in scopeRange.lowerBound..<sigLimit {
            let cleaned = stripCommentsAndStrings(from: lines[idx], language: language)
            if language == .python {
                sigParts.append(cleaned)
                if cleaned.contains("):") || cleaned.contains("->") && cleaned.contains(":") { break }
            } else {
                if let braceIdx = cleaned.firstIndex(of: "{") {
                    sigParts.append(String(cleaned[..<braceIdx]))
                    break
                }
                sigParts.append(cleaned)
            }
        }
        let signature = sigParts.joined(separator: " ")
        if isParameter(symbol, inSignature: signature, language: language) {
            return true
        }

        // Check local variable bindings inside the scope body.
        let bodyStart = scopeRange.lowerBound + 1
        guard bodyStart < scopeRange.upperBound else { return false }
        let esc = NSRegularExpression.escapedPattern(for: symbol)
        let localPatterns: [String]
        switch language {
        case .swift:
            localPatterns = [
                #"\b(?:let|var)\s+"# + esc + #"\b"#,
                #"\bfor\s+(?:let\s+|var\s+)?"# + esc + #"\s+in\b"#,
                #"\bcatch\s+(?:let\s+)?"# + esc + #"\b"#
            ]
        case .rust:
            localPatterns = [
                #"\blet\s+(?:mut\s+)?"# + esc + #"\b"#,
                #"\bfor\s+"# + esc + #"\s+in\b"#,
                #"\bif\s+let\s+[^=]*\b"# + esc + #"\b"#
            ]
        case .python:
            localPatterns = [
                #"^\s*"# + esc + #"\s*(?::[^=]+)?=(?!=)"#,
                #"\bfor\s+(?:[A-Za-z_]\w*\s*,\s*)?"# + esc + #"\s+in\b"#,
                #"\bas\s+"# + esc + #"\b"#
            ]
        case .typescript, .javascript:
            localPatterns = [
                #"\b(?:const|let|var)\s+"# + esc + #"\b"#,
                #"\b(?:const|let|var)\s*\{[^}]*\b"# + esc + #"\b"#,
                #"\bcatch\s*\(\s*"# + esc + #"\b"#
            ]
        case .go:
            localPatterns = [
                #"\b"# + esc + #"\s*(?:,\s*[A-Za-z_]\w*\s*)?:="#,
                #"\b[A-Za-z_]\w*\s*,\s*"# + esc + #"\s*:="#,
                #"\b(?:var|const)\s+"# + esc + #"\b"#
            ]
        case .c:
            localPatterns = [
                #"^\s*(?:const\s+|volatile\s+)*(?:unsigned\s+|signed\s+)?[A-Za-z_][\w:*&<>]*\s+\**" + esc + #"\s*(?:=|;|\[)"#
            ]
        default:
            return false
        }

        let compiled = localPatterns.compactMap { try? NSRegularExpression(pattern: $0) }
        for idx in bodyStart..<min(scopeRange.upperBound, lines.count) {
            let cleaned = stripCommentsAndStrings(from: lines[idx], language: language)
            for regex in compiled {
                if matches(regex, in: cleaned) {
                    return true
                }
            }
        }
        return false
    }

    private static func isFunctionHeaderName(_ symbol: String, in headerLine: String, language: CodeLanguage) -> Bool {
        let esc = NSRegularExpression.escapedPattern(for: symbol)
        let pattern: String
        switch language {
        case .swift, .go: pattern = #"\bfunc\s+(?:\([^)]+\)\s*)?"# + esc + #"\b"#
        case .rust: pattern = #"\bfn\s+"# + esc + #"\b"#
        case .python: pattern = #"\bdef\s+"# + esc + #"\b"#
        case .typescript, .javascript: pattern = #"\bfunction\s*\*?\s*"# + esc + #"\b|(?:const|let|var)\s+"# + esc + #"\s*="#
        case .c: pattern = #"\b"# + esc + #"\s*\("#
        default: return false
        }
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return matches(regex, in: headerLine)
    }

    private static func isParameter(_ symbol: String, inSignature signature: String, language: CodeLanguage) -> Bool {
        // Extract content inside the parameter list parentheses.
        var paramList: String?
        if language == .go {
            // Skip method receiver `(s *Server)` if present: match the second `(...)` when present, else first.
            let parens = extractParenthesizedGroups(from: signature)
            if parens.count >= 2 {
                // Check receiver too (e.g. `func (s *Server) Handle()`)
                let esc = NSRegularExpression.escapedPattern(for: symbol)
                if let recvRegex = try? NSRegularExpression(pattern: #"^\s*"# + esc + #"\s+"#), matches(recvRegex, in: parens[0]) {
                    return true
                }
                paramList = parens[1]
            } else {
                paramList = parens.first
            }
        } else {
            paramList = extractParenthesizedGroups(from: signature).first
        }
        guard let params = paramList, !params.trimmingCharacters(in: .whitespaces).isEmpty else { return false }

        let esc = NSRegularExpression.escapedPattern(for: symbol)
        let paramPatterns: [String]
        switch language {
        case .swift:
            // Handles `name: Type`, `label name: Type`, `_ name: Type`
            paramPatterns = [
                #"(?:^|,)\s*(?:[A-Za-z_]\w*\s+)?"# + esc + #"\s*:"#
            ]
        case .rust:
            paramPatterns = [
                #"(?:^|,)\s*(?:mut\s+)?"# + esc + #"\s*:"#
            ]
        case .python:
            paramPatterns = [
                #"(?:^|,)\s*\*?\*?"# + esc + #"\s*(?:$|:|=|,)"#
            ]
        case .typescript, .javascript:
            paramPatterns = [
                #"(?:^|,)\s*(?:public\s+|private\s+|protected\s+|readonly\s+)?\.{0,3}"# + esc + #"\s*(?:$|\?|:|=|,)"#
            ]
        case .go:
            paramPatterns = [
                #"(?:^|,)\s*"# + esc + #"\s+(?:\.{3}|[\*\[\]A-Za-z_])"#,
                #"(?:^|,)\s*"# + esc + #"\s*,"#
            ]
        case .c:
            paramPatterns = [
                #"\b"# + esc + #"\s*(?:$|,|\)|\[)"#
            ]
        default:
            return false
        }

        for pattern in paramPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern), matches(regex, in: params) {
                return true
            }
        }
        return false
    }

    private static func extractParenthesizedGroups(from text: String) -> [String] {
        var groups: [String] = []
        var depth = 0
        var current = ""
        for ch in text {
            if ch == "(" {
                if depth == 0 {
                    current = ""
                } else {
                    current.append(ch)
                }
                depth += 1
            } else if ch == ")" && depth > 0 {
                depth -= 1
                if depth == 0 {
                    groups.append(current)
                } else {
                    current.append(ch)
                }
            } else if depth > 0 {
                current.append(ch)
            }
        }
        return groups
    }

    // MARK: - Public Go-to-Definition & Find References

    static func findDefinitions(
        symbol: String,
        inFileURL fileURL: URL,
        content: String,
        cursorLine: Int,
        language: CodeLanguage,
        workspaceRoot: URL,
        openBuffersByPath: [String: String] = [:],
        maxResults: Int = 50
    ) -> [LightweightNavigationHit] {
        guard !symbol.isEmpty else { return [] }
        let lines = splitLines(content)
        let rootPath = workspaceRoot.standardized.path
        let currentRel = relativePath(of: fileURL, under: rootPath)

        // 1. Local variable / parameter isolation: only search enclosing scope in the current file.
        if let scope = findEnclosingScope(atLine: cursorLine, in: lines, language: language),
           isLocalBindingOrParameter(symbol: symbol, scopeRange: scope, in: lines, language: language) {
            let localDefs = findLocalDefinitionsInScope(
                symbol: symbol,
                scopeRange: scope,
                lines: lines,
                fileURL: fileURL,
                relativePath: currentRel,
                language: language
            )
            return Array(localDefs.prefix(maxResults))
        }

        // 2. Top-level / cross-file symbol: search current file first, then workspace.
        let candidates = gatherOccurrences(
            symbol: symbol,
            currentFileURL: fileURL,
            currentContent: content,
            language: language,
            workspaceRoot: workspaceRoot,
            openBuffersByPath: openBuffersByPath,
            maxResults: max(200, maxResults * 4)
        )
        let definitions = candidates.filter(\.isDefinition)
        let ranked = rankHits(definitions.isEmpty ? candidates : definitions, currentFileURL: fileURL)
        return Array(ranked.prefix(maxResults))
    }

    static func findReferences(
        symbol: String,
        inFileURL fileURL: URL,
        content: String,
        cursorLine: Int,
        language: CodeLanguage,
        workspaceRoot: URL,
        openBuffersByPath: [String: String] = [:],
        maxResults: Int = 400
    ) -> [LightweightNavigationHit] {
        guard !symbol.isEmpty else { return [] }
        let lines = splitLines(content)
        let rootPath = workspaceRoot.standardized.path
        let currentRel = relativePath(of: fileURL, under: rootPath)

        // 1. Local variable / parameter isolation: usages strictly inside enclosing scope.
        if let scope = findEnclosingScope(atLine: cursorLine, in: lines, language: language),
           isLocalBindingOrParameter(symbol: symbol, scopeRange: scope, in: lines, language: language) {
            let localHits = findOccurrencesInLines(
                symbol: symbol,
                lines: lines,
                lineRange: scope,
                fileURL: fileURL,
                relativePath: currentRel,
                language: language,
                isLocalScope: true
            )
            return Array(rankHits(localHits, currentFileURL: fileURL).prefix(maxResults))
        }

        // 2. Top-level / cross-file symbol: current file + workspace via ripgrep / fallback.
        let candidates = gatherOccurrences(
            symbol: symbol,
            currentFileURL: fileURL,
            currentContent: content,
            language: language,
            workspaceRoot: workspaceRoot,
            openBuffersByPath: openBuffersByPath,
            maxResults: maxResults
        )
        return Array(rankHits(candidates, currentFileURL: fileURL).prefix(maxResults))
    }

    // MARK: - Internal Search & Ranking

    private static func findLocalDefinitionsInScope(
        symbol: String,
        scopeRange: Range<Int>,
        lines: [String],
        fileURL: URL,
        relativePath: String,
        language: CodeLanguage
    ) -> [LightweightNavigationHit] {
        let headerIdx = scopeRange.lowerBound
        var hits: [LightweightNavigationHit] = []
        let esc = NSRegularExpression.escapedPattern(for: symbol)
        guard let wordRegex = try? NSRegularExpression(pattern: "\\b\(esc)\\b") else { return [] }

        // Check signature first (for parameters).
        let sigLimit = min(scopeRange.upperBound, headerIdx + 6)
        for idx in headerIdx..<sigLimit {
            let raw = lines[idx]
            let cleaned = stripCommentsAndStrings(from: raw, language: language)
            if idx == headerIdx && isFunctionHeaderName(symbol, in: cleaned, language: language) {
                continue
            }
            if let parenIdx = cleaned.firstIndex(of: "("),
               let braceIdx = cleaned.firstIndex(of: "{"),
               parenIdx < braceIdx {
                let paramSlice = String(cleaned[parenIdx..<braceIdx])
                let paramOffset = cleaned.utf16.distance(from: cleaned.startIndex, to: parenIdx)
                if let match = wordRegex.firstMatch(in: paramSlice, range: NSRange(location: 0, length: (paramSlice as NSString).length)) {
                    hits.append(LightweightNavigationHit(
                        fileURL: fileURL,
                        relativePath: relativePath,
                        line: idx + 1,
                        column: paramOffset + match.range.location + 1,
                        preview: raw.trimmingCharacters(in: .whitespaces),
                        isDefinition: true,
                        isLocalScope: true
                    ))
                    return hits
                }
            } else if cleaned.contains("(") || idx > headerIdx {
                let ns = cleaned as NSString
                if let match = wordRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
                    let isSig = (idx == headerIdx) ? match.range.location >= (cleaned.firstIndex(of: "(").map { cleaned.utf16.distance(from: cleaned.startIndex, to: $0) } ?? Int.max) : true
                    if isSig {
                        hits.append(LightweightNavigationHit(
                            fileURL: fileURL,
                            relativePath: relativePath,
                            line: idx + 1,
                            column: match.range.location + 1,
                            preview: raw.trimmingCharacters(in: .whitespaces),
                            isDefinition: true,
                            isLocalScope: true
                        ))
                        return hits
                    }
                }
            }
            if cleaned.contains("{") || (language == .python && cleaned.trimmingCharacters(in: .whitespaces).hasSuffix(":")) {
                break
            }
        }

        // Otherwise find the first local variable binding declaration in the scope body.
        let bodyStart = min(scopeRange.upperBound, headerIdx + 1)
        for idx in bodyStart..<min(scopeRange.upperBound, lines.count) {
            let raw = lines[idx]
            if isDeclarationLine(raw, symbol: symbol, language: language) {
                let cleaned = stripCommentsAndStrings(from: raw, language: language)
                let ns = cleaned as NSString
                if let match = wordRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
                    hits.append(LightweightNavigationHit(
                        fileURL: fileURL,
                        relativePath: relativePath,
                        line: idx + 1,
                        column: match.range.location + 1,
                        preview: raw.trimmingCharacters(in: .whitespaces),
                        isDefinition: true,
                        isLocalScope: true
                    ))
                    break
                }
            }
        }
        return hits
    }

    private static func findOccurrencesInLines(
        symbol: String,
        lines: [String],
        lineRange: Range<Int>,
        fileURL: URL,
        relativePath: String,
        language: CodeLanguage,
        isLocalScope: Bool
    ) -> [LightweightNavigationHit] {
        let esc = NSRegularExpression.escapedPattern(for: symbol)
        guard let regex = try? NSRegularExpression(pattern: "\\b\(esc)\\b") else { return [] }
        var hits: [LightweightNavigationHit] = []
        let upper = min(lineRange.upperBound, lines.count)
        for idx in max(0, lineRange.lowerBound)..<upper {
            let raw = lines[idx]
            let cleaned = stripCommentsAndStrings(from: raw, language: language)
            let ns = cleaned as NSString
            let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let isDef = isDeclarationLine(raw, symbol: symbol, language: language)
            let preview = raw.trimmingCharacters(in: .whitespaces)
            for match in matches {
                hits.append(LightweightNavigationHit(
                    fileURL: fileURL,
                    relativePath: relativePath,
                    line: idx + 1,
                    column: match.range.location + 1,
                    preview: preview,
                    isDefinition: isDef,
                    isLocalScope: isLocalScope
                ))
            }
        }
        return hits
    }

    private static func gatherOccurrences(
        symbol: String,
        currentFileURL: URL,
        currentContent: String,
        language: CodeLanguage,
        workspaceRoot: URL,
        openBuffersByPath: [String: String],
        maxResults: Int
    ) -> [LightweightNavigationHit] {
        let rootPath = WorkspaceSearchEngine.canonicalPath(for: workspaceRoot)
        let currentCanonPath = WorkspaceSearchEngine.canonicalPath(for: currentFileURL)
        var results: [LightweightNavigationHit] = []
        var seen = Set<String>()

        func appendHit(_ hit: LightweightNavigationHit) {
            let key = "\(WorkspaceSearchEngine.canonicalPath(for: hit.fileURL)):\(hit.line):\(hit.column)"
            if seen.insert(key).inserted {
                results.append(hit)
            }
        }

        // Always scan the active buffer first (reflects unsaved edits instantly).
        let currentLines = splitLines(currentContent)
        let currentRel = relativePath(of: currentFileURL, under: rootPath)
        for hit in findOccurrencesInLines(
            symbol: symbol,
            lines: currentLines,
            lineRange: 0..<currentLines.count,
            fileURL: currentFileURL.resolvingSymlinksInPath().standardized,
            relativePath: currentRel,
            language: language,
            isLocalScope: false
        ) {
            appendHit(hit)
        }

        // Scan any other open dirty/in-memory buffers.
        var excludedPaths: Set<String> = [
            currentFileURL.standardized.path,
            currentCanonPath
        ]
        for (path, buf) in openBuffersByPath {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized
            let canonPath = url.path
            guard canonPath != currentCanonPath else { continue }
            excludedPaths.insert(URL(fileURLWithPath: path).standardized.path)
            excludedPaths.insert(canonPath)
            let bufLang = languageForURL(url, fallback: language)
            let bufLines = splitLines(buf)
            let rel = relativePath(of: url, under: rootPath)
            for hit in findOccurrencesInLines(
                symbol: symbol,
                lines: bufLines,
                lineRange: 0..<bufLines.count,
                fileURL: url,
                relativePath: rel,
                language: bufLang,
                isLocalScope: false
            ) {
                appendHit(hit)
            }
        }

        // Query workspace using WorkspaceSearchEngine (ripgrep fast path, Swift fallback).
        let searchOptions = WorkspaceSearchOptions(
            caseSensitive: true,
            wholeWord: true,
            useRegex: false,
            includeGlob: includeGlob(for: language),
            excludeGlob: "",
            respectGitIgnore: true,
            includeHidden: false,
            includeExcluded: false,
            scope: .workspace
        )

        let rawMatches: [SearchMatch]
        if let batch = WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
            query: symbol,
            options: searchOptions,
            rootURL: workspaceRoot,
            maxMatches: maxResults,
            excludedPaths: excludedPaths
        ) {
            rawMatches = batch.matches
        } else {
            let diskFiles = WorkspaceSearchEngine.enumerateCandidateDiskFiles(
                under: workspaceRoot,
                rootURL: workspaceRoot,
                options: searchOptions,
                limit: 3000
            ).filter { !excludedPaths.contains($0.standardized.path) }
            rawMatches = (try? WorkspaceSearchEngine.searchFallback(
                query: symbol,
                options: searchOptions,
                files: diskFiles,
                rootPath: rootPath,
                maxMatches: maxResults
            )) ?? []
        }

        let esc = NSRegularExpression.escapedPattern(for: symbol)
        let wordRegex = try? NSRegularExpression(pattern: "\\b\(esc)\\b")
        for m in rawMatches {
            let matchLang = languageForURL(m.url, fallback: language)
            let rawLine = m.verification?.rawLineText ?? m.linePreview
            let cleaned = stripCommentsAndStrings(from: rawLine, language: matchLang)
            if let wordRegex {
                let ns = cleaned as NSString
                guard wordRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) != nil else {
                    // Match was inside a comment or string literal — skip.
                    continue
                }
            }
            let isDef = isDeclarationLine(rawLine, symbol: symbol, language: matchLang)
            appendHit(LightweightNavigationHit(
                fileURL: m.url.resolvingSymlinksInPath().standardized,
                relativePath: m.relativePath,
                line: m.lineNumber,
                column: m.column,
                preview: m.linePreview,
                isDefinition: isDef,
                isLocalScope: false
            ))
            if results.count >= maxResults { break }
        }

        return results
    }

    static func rankHits(_ hits: [LightweightNavigationHit], currentFileURL: URL) -> [LightweightNavigationHit] {
        let currentPath = WorkspaceSearchEngine.canonicalPath(for: currentFileURL)
        let currentDir = currentFileURL.resolvingSymlinksInPath().standardized.deletingLastPathComponent().path
        return hits.sorted { lhs, rhs in
            if lhs.isDefinition != rhs.isDefinition {
                return lhs.isDefinition
            }
            let lCanon = WorkspaceSearchEngine.canonicalPath(for: lhs.fileURL)
            let rCanon = WorkspaceSearchEngine.canonicalPath(for: rhs.fileURL)
            let lSameFile = lCanon == currentPath
            let rSameFile = rCanon == currentPath
            if lSameFile != rSameFile {
                return lSameFile
            }
            let lSameDir = lhs.fileURL.resolvingSymlinksInPath().standardized.deletingLastPathComponent().path == currentDir
            let rSameDir = rhs.fileURL.resolvingSymlinksInPath().standardized.deletingLastPathComponent().path == currentDir
            if lSameDir != rSameDir {
                return lSameDir
            }
            if lhs.relativePath != rhs.relativePath {
                if lhs.relativePath.count != rhs.relativePath.count {
                    return lhs.relativePath.count < rhs.relativePath.count
                }
                return lhs.relativePath.localizedCaseInsensitiveCompare(rhs.relativePath) == .orderedAscending
            }
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            return lhs.column < rhs.column
        }
    }

    // MARK: - Utilities

    static func splitLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }

    private static func relativePath(of url: URL, under rootPath: String) -> String {
        let path = WorkspaceSearchEngine.canonicalPath(for: url)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private static func indentationWidth(of line: String) -> Int {
        var width = 0
        for ch in line {
            if ch == " " { width += 1 }
            else if ch == "\t" { width += 4 }
            else { break }
        }
        return width
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}
