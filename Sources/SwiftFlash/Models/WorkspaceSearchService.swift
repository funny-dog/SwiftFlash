import AppKit
import Foundation

// MARK: - Workspace Search Options & Pure Engine

struct WorkspaceSearchOptions: Equatable, Sendable {
    var caseSensitive: Bool = false
    var wholeWord: Bool = false
    var useRegex: Bool = false
    var includeGlob: String = ""
    var excludeGlob: String = ""
    var respectGitIgnore: Bool = true
    var includeHidden: Bool = false
    var includeExcluded: Bool = false
    var scope: WorkspaceSearchScope = .workspace
    var projectExcludedGlob: String = ""

    var effectiveExcludeGlob: String {
        if includeExcluded {
            return excludeGlob
        }
        let parts = [excludeGlob, projectExcludedGlob]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: ",")
    }
}

struct WorkspaceSearchResultBatch: Sendable {
    let matches: [SearchMatch]
    let isTruncated: Bool
}

enum WorkspaceSearchEngine {
    static func buildRegex(query: String, options: WorkspaceSearchOptions) throws -> NSRegularExpression {
        let basePattern = options.useRegex ? query : NSRegularExpression.escapedPattern(for: query)
        let pattern = options.wholeWord ? "\\b(?:\(basePattern))\\b" : basePattern
        let regexOptions: NSRegularExpression.Options = options.caseSensitive
            ? [.anchorsMatchLines]
            : [.caseInsensitive, .anchorsMatchLines]
        return try NSRegularExpression(pattern: pattern, options: regexOptions)
    }

    static let defaultMaxMatches = 1500

    static let defaultExcludedNames: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", ".DS_Store",
        "DerivedData", "__pycache__", ".pytest_cache", "target"
    ]

    static func canonicalPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardized.path
    }

    static func relativePath(of candidatePath: String, under basePath: String) -> String? {
        if basePath == "/" {
            guard candidatePath.hasPrefix("/"), candidatePath.count > 1 else { return nil }
            return String(candidatePath.dropFirst())
        }
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard candidatePath.hasPrefix(prefix) else { return nil }
        return String(candidatePath.dropFirst(prefix.count))
    }

    struct CompiledGlobMatcher: Sendable {
        private struct Entry: @unchecked Sendable {
            let regex: NSRegularExpression
            let matchFullPathOnly: Bool
        }

        private let entries: [Entry]
        var isEmpty: Bool { entries.isEmpty }

        init(rawGlobs: String, stripLeadingBang: Bool = false) {
            let patterns = rawGlobs
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .map { pattern -> String in
                    if stripLeadingBang && pattern.hasPrefix("!") {
                        return String(pattern.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return pattern
                }
                .filter { !$0.isEmpty }
            var compiled: [Entry] = []
            compiled.reserveCapacity(patterns.count)
            for glob in patterns {
                let regexPattern = WorkspaceSearchEngine.globToRegexPattern(glob)
                if let regex = try? NSRegularExpression(pattern: regexPattern, options: [.caseInsensitive]) {
                    compiled.append(Entry(regex: regex, matchFullPathOnly: glob.contains("/")))
                }
            }
            self.entries = compiled
        }

        func matches(relativePath: String) -> Bool {
            guard !entries.isEmpty else { return true }
            let fileName = (relativePath as NSString).lastPathComponent
            let relNS = relativePath as NSString
            let relRange = NSRange(location: 0, length: relNS.length)
            let nameNS = fileName as NSString
            let nameRange = NSRange(location: 0, length: nameNS.length)

            for entry in entries {
                if !entry.matchFullPathOnly,
                   entry.regex.firstMatch(in: fileName, range: nameRange) != nil {
                    return true
                }
                if entry.regex.firstMatch(in: relativePath, range: relRange) != nil {
                    return true
                }
            }
            return false
        }

        /// Evaluates exclusion globs against the full relative path as well as every directory prefix,
        /// matching ripgrep's `--glob !<dir>` semantics for both directory names (e.g. `Generated`)
        /// and glob patterns (e.g. `Generated/**`, `*.log`).
        func matchesExcluded(relativePath: String) -> Bool {
            guard !entries.isEmpty else { return false }
            if matches(relativePath: relativePath) { return true }
            let parts = relativePath.split(separator: "/")
            guard parts.count > 1 else { return false }
            var prefix = ""
            for idx in 0..<(parts.count - 1) {
                prefix += (prefix.isEmpty ? "" : "/") + parts[idx]
                if matches(relativePath: prefix) || matches(relativePath: prefix + "/") {
                    return true
                }
            }
            return false
        }
    }

    /// Unified candidate path filter shared between disk search, fallback search, and dirty buffer merges.
    ///
    /// Explicit scope rules:
    /// - `.workspace`: candidate must resolve strictly inside `rootURL` (rejecting external files and
    ///   symlinks escaping `rootURL`); hidden, excluded-dir, include, and exclude filters apply to the
    ///   workspace-relative path.
    /// - `.folder(folderURL)`: candidate must resolve strictly inside `folderURL`; hidden, excluded-dir,
    ///   and include filters apply to the folder-relative path (matching ripgrep's `currentDirectoryURL`),
    ///   while exclude globs match against both folder-relative and workspace-relative paths.
    /// - `.openFiles`: candidates come from currently open editable tabs (external open files are
    ///   permitted); hidden, excluded-dir, include, and exclude filters still apply consistently.
    struct CandidateFilter: Sendable {
        struct AcceptedCandidate: Sendable {
            let url: URL
            let canonicalPath: String
            let displayRelativePath: String
            let filterRelativePath: String
        }

        let rootStdPath: String
        let rootCanonicalPath: String
        let scope: WorkspaceSearchScope
        let folderStdPath: String?
        let folderCanonicalPath: String?
        let includeHidden: Bool
        let includeExcluded: Bool
        let includeMatcher: CompiledGlobMatcher
        let excludeMatcher: CompiledGlobMatcher

        init(rootURL: URL, options: WorkspaceSearchOptions) {
            let stdRoot = rootURL.standardized
            self.rootStdPath = stdRoot.path
            self.rootCanonicalPath = WorkspaceSearchEngine.canonicalPath(for: stdRoot)
            self.scope = options.scope
            if case .folder(let folderURL) = options.scope {
                let stdFolder = folderURL.standardized
                self.folderStdPath = stdFolder.path
                self.folderCanonicalPath = WorkspaceSearchEngine.canonicalPath(for: stdFolder)
            } else {
                self.folderStdPath = nil
                self.folderCanonicalPath = nil
            }
            self.includeHidden = options.includeHidden
            self.includeExcluded = options.includeExcluded
            self.includeMatcher = CompiledGlobMatcher(rawGlobs: options.includeGlob)
            self.excludeMatcher = CompiledGlobMatcher(rawGlobs: options.effectiveExcludeGlob, stripLeadingBang: true)
        }

        private func isPathExcludedByNames(_ path: String) -> Bool {
            let parts = path.split(separator: "/")
            for part in parts {
                if part == ".git" {
                    return true
                }
                if !includeExcluded && WorkspaceSearchEngine.defaultExcludedNames.contains(String(part)) {
                    return true
                }
            }
            return false
        }

        private func isPathHidden(_ relativePath: String) -> Bool {
            !includeHidden && relativePath.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        }

        private func matchesExcludeGlob(filterRel: String, displayRel: String) -> Bool {
            guard !excludeMatcher.isEmpty else { return false }
            if excludeMatcher.matchesExcluded(relativePath: filterRel) {
                return true
            }
            if displayRel != filterRel && excludeMatcher.matchesExcluded(relativePath: displayRel) {
                return true
            }
            return false
        }

        func evaluate(fileURL: URL) -> AcceptedCandidate? {
            let stdURL = fileURL.standardized
            let stdPath = stdURL.path
            let canonPath = WorkspaceSearchEngine.canonicalPath(for: stdURL)

            let displayRel: String
            let filterRel: String
            let excludedCheckPath: String

            switch scope {
            case .workspace:
                guard let canonRel = WorkspaceSearchEngine.relativePath(of: canonPath, under: rootCanonicalPath) else {
                    return nil
                }
                let rel = WorkspaceSearchEngine.relativePath(of: stdPath, under: rootStdPath) ?? canonRel
                displayRel = rel
                filterRel = rel
                excludedCheckPath = rel

            case .folder:
                guard let folderStd = folderStdPath,
                      let folderCanon = folderCanonicalPath,
                      let canonFolderRel = WorkspaceSearchEngine.relativePath(of: canonPath, under: folderCanon) else {
                    return nil
                }
                let folderRel = WorkspaceSearchEngine.relativePath(of: stdPath, under: folderStd) ?? canonFolderRel
                let rootRel = WorkspaceSearchEngine.relativePath(of: stdPath, under: rootStdPath)
                    ?? WorkspaceSearchEngine.relativePath(of: canonPath, under: rootCanonicalPath)
                filterRel = folderRel
                displayRel = rootRel ?? folderRel
                excludedCheckPath = folderRel

            case .openFiles:
                if let canonRootRel = WorkspaceSearchEngine.relativePath(of: canonPath, under: rootCanonicalPath) {
                    let rel = WorkspaceSearchEngine.relativePath(of: stdPath, under: rootStdPath) ?? canonRootRel
                    displayRel = rel
                    filterRel = rel
                    excludedCheckPath = rel
                } else {
                    let name = stdURL.lastPathComponent
                    displayRel = name
                    filterRel = name
                    excludedCheckPath = canonPath
                }
            }

            if isPathExcludedByNames(excludedCheckPath) { return nil }
            if isPathHidden(filterRel) { return nil }
            if !includeMatcher.isEmpty && !includeMatcher.matches(relativePath: filterRel) { return nil }
            if matchesExcludeGlob(filterRel: filterRel, displayRel: displayRel) { return nil }

            return AcceptedCandidate(
                url: stdURL,
                canonicalPath: canonPath,
                displayRelativePath: displayRel,
                filterRelativePath: filterRel
            )
        }

        func shouldDescend(directoryURL: URL) -> Bool {
            let stdURL = directoryURL.standardized
            let stdPath = stdURL.path
            let canonPath = WorkspaceSearchEngine.canonicalPath(for: stdURL)

            let filterRel: String
            let displayRel: String

            switch scope {
            case .workspace:
                guard let canonRel = WorkspaceSearchEngine.relativePath(of: canonPath, under: rootCanonicalPath) else {
                    return false
                }
                let rel = WorkspaceSearchEngine.relativePath(of: stdPath, under: rootStdPath) ?? canonRel
                filterRel = rel
                displayRel = rel

            case .folder:
                guard let folderStd = folderStdPath,
                      let folderCanon = folderCanonicalPath,
                      let canonFolderRel = WorkspaceSearchEngine.relativePath(of: canonPath, under: folderCanon) else {
                    return false
                }
                let folderRel = WorkspaceSearchEngine.relativePath(of: stdPath, under: folderStd) ?? canonFolderRel
                let rootRel = WorkspaceSearchEngine.relativePath(of: stdPath, under: rootStdPath)
                    ?? WorkspaceSearchEngine.relativePath(of: canonPath, under: rootCanonicalPath)
                filterRel = folderRel
                displayRel = rootRel ?? folderRel

            case .openFiles:
                return false
            }

            if isPathExcludedByNames(filterRel) { return false }
            if isPathHidden(filterRel) { return false }
            if matchesExcludeGlob(filterRel: filterRel, displayRel: displayRel) { return false }
            if !excludeMatcher.isEmpty {
                if excludeMatcher.matches(relativePath: filterRel + "/") { return false }
                if displayRel != filterRel && excludeMatcher.matches(relativePath: displayRel + "/") { return false }
            }
            return true
        }
    }

    /// Enumerates candidate disk files under `searchBaseURL` using the same `CandidateFilter`
    /// applied to fallback search and dirty buffer merges.
    static func enumerateCandidateDiskFiles(
        under searchBaseURL: URL,
        rootURL: URL,
        options: WorkspaceSearchOptions,
        limit: Int = 8000
    ) -> [URL] {
        let filter = CandidateFilter(rootURL: rootURL, options: options)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: searchBaseURL.standardized,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else {
            return []
        }

        var results: [URL] = []
        results.reserveCapacity(min(limit, 1024))
        for case let entryURL as URL in enumerator {
            if Task.isCancelled || results.count >= limit { break }
            let values = try? entryURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if !filter.shouldDescend(directoryURL: entryURL) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values?.isRegularFile == true, let accepted = filter.evaluate(fileURL: entryURL) {
                results.append(accepted.url)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    /// Matches a relative path against comma-separated glob patterns (e.g. `*.swift, Sources/**`).
    static func matchesGlobs(relativePath: String, rawGlobs: String) -> Bool {
        let matcher = CompiledGlobMatcher(rawGlobs: rawGlobs)
        return matcher.matches(relativePath: relativePath)
    }

    static func globToRegexPattern(_ pattern: String) -> String {
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let ch = pattern[i]
            if ch == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    i = pattern.index(after: next)
                    if i < pattern.endIndex && pattern[i] == "/" {
                        regex += "(?:.*/)?"
                        i = pattern.index(after: i)
                    } else {
                        regex += ".*"
                    }
                    continue
                } else {
                    regex += "[^/]*"
                }
            } else if ch == "?" {
                regex += "[^/]"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return regex
    }

    struct LineUTF16Range: Sendable {
        let lineNumber: Int
        let lineStart: Int
        let contentsEnd: Int
        let lineEnd: Int
    }

    struct LineUTF16Span: Sendable {
        let lineNumber: Int
        let lineStart: Int
        let contentsEnd: Int
        let lineEnd: Int
        let text: String
    }

    /// Zero-copy line range enumeration in UTF-16 coordinates (no per-line `String` allocations).
    /// Splits on LF, CRLF, CR, and Unicode paragraph/line separators without ever splitting CRLF
    /// or surrogate pairs.
    static func enumerateLineRangesUTF16(
        in ns: NSString,
        _ body: (LineUTF16Range, inout Bool) -> Void
    ) {
        let length = ns.length
        var offset = 0
        var lineNumber = 1
        var stop = false
        while offset < length && !stop {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(
                &lineStart,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: offset, length: 0)
            )
            body(
                LineUTF16Range(
                    lineNumber: lineNumber,
                    lineStart: lineStart,
                    contentsEnd: contentsEnd,
                    lineEnd: lineEnd
                ),
                &stop
            )
            if lineEnd <= offset { break }
            offset = lineEnd
            lineNumber += 1
        }
    }

    /// Unified line-by-line enumeration in UTF-16 coordinates shared by search and replace.
    /// Splits on LF, CRLF, CR, and Unicode paragraph/line separators without ever splitting CRLF
    /// or surrogate pairs, returning each line's text excluding its line terminator.
    static func enumerateLinesUTF16(
        in content: String,
        _ body: (LineUTF16Span, inout Bool) -> Void
    ) {
        let ns = content as NSString
        enumerateLineRangesUTF16(in: ns) { range, stop in
            let text = ns.substring(with: NSRange(location: range.lineStart, length: range.contentsEnd - range.lineStart))
            body(
                LineUTF16Span(
                    lineNumber: range.lineNumber,
                    lineStart: range.lineStart,
                    contentsEnd: range.contentsEnd,
                    lineEnd: range.lineEnd,
                    text: text
                ),
                &stop
            )
        }
    }

    static func stripTrailingLineEnding(_ text: String) -> String {
        var scalars = text.unicodeScalars
        if scalars.last == "\n" {
            scalars.removeLast()
            if scalars.last == "\r" {
                scalars.removeLast()
            }
        } else if scalars.last == "\r" {
            scalars.removeLast()
        }
        return String(scalars)
    }

    static func searchBatchWithRipgrepIfAvailable(
        query: String,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int = defaultMaxMatches,
        ripgrepExecutablePath: String? = nil,
        excludedPaths: Set<String> = [],
        onBatch: (@Sendable ([SearchMatch]) -> Void)? = nil
    ) -> WorkspaceSearchResultBatch? {
        guard case .openFiles = options.scope else {
            return runRipgrepSearch(
                query: query,
                options: options,
                rootURL: rootURL,
                maxMatches: maxMatches,
                ripgrepExecutablePath: ripgrepExecutablePath,
                excludedPaths: excludedPaths,
                onBatch: onBatch
            )
        }
        return nil
    }

    private struct RipgrepJSONEvent: Decodable {
        struct TextField: Decodable {
            let text: String?
        }
        struct Submatch: Decodable {
            let start: Int
            let end: Int
        }
        struct MatchData: Decodable {
            let path: TextField?
            let lines: TextField?
            let line_number: Int?
            let submatches: [Submatch]?
        }
        let type: String
        let data: MatchData?
    }

    static func parseRipgrepJSONLine(
        _ line: String,
        searchBaseURL: URL,
        rootPrefix: String,
        query: String? = nil,
        options: WorkspaceSearchOptions? = nil
    ) -> SearchMatch? {
        guard let data = line.data(using: .utf8),
              let event = try? JSONDecoder().decode(RipgrepJSONEvent.self, from: data),
              event.type == "match",
              let matchData = event.data,
              let rawPath = matchData.path?.text,
              let lineNum = matchData.line_number,
              lineNum > 0 else {
            return nil
        }

        var relFromBase = rawPath
        if relFromBase.hasPrefix("./") {
            relFromBase = String(relFromBase.dropFirst(2))
        }
        let fileURL = searchBaseURL.appendingPathComponent(relFromBase).standardized
        let relPath: String
        if fileURL.path.hasPrefix(rootPrefix) {
            relPath = String(fileURL.path.dropFirst(rootPrefix.count))
        } else {
            relPath = relFromBase
        }

        let hasTextLine: Bool
        var rawLineText: String
        if let text = matchData.lines?.text {
            hasTextLine = true
            rawLineText = stripTrailingLineEnding(text)
        } else {
            hasTextLine = false
            rawLineText = ""
        }

        var bomByteShift = 0
        if hasTextLine, lineNum == 1, rawLineText.unicodeScalars.first == "\u{FEFF}" {
            var scalars = rawLineText.unicodeScalars
            scalars.removeFirst()
            rawLineText = String(scalars)
            bomByteShift = 3
        }

        let submatches = matchData.submatches ?? []
        let occurrences = max(1, submatches.count)
        let utf8View = rawLineText.utf8
        let utf8Count = utf8View.count
        var lineMatchRanges: [NSRange] = []
        lineMatchRanges.reserveCapacity(submatches.count)
        var allSubmatchesValid = hasTextLine && !submatches.isEmpty
        if allSubmatchesValid {
            var lastByte = 0
            var lastUTF8Idx = utf8View.startIndex
            var lastUTF16Offset = 0
            for sub in submatches {
                let startByte = sub.start - bomByteShift
                let endByte = sub.end - bomByteShift
                guard startByte >= lastByte, endByte >= startByte, endByte <= utf8Count,
                      let startIdx = utf8View.index(lastUTF8Idx, offsetBy: startByte - lastByte, limitedBy: utf8View.endIndex),
                      let endIdx = utf8View.index(startIdx, offsetBy: endByte - startByte, limitedBy: utf8View.endIndex),
                      let start16 = (startIdx == utf8View.endIndex ? rawLineText.utf16.endIndex : startIdx.samePosition(in: rawLineText.utf16)),
                      let end16 = (endIdx == utf8View.endIndex ? rawLineText.utf16.endIndex : endIdx.samePosition(in: rawLineText.utf16)) else {
                    allSubmatchesValid = false
                    break
                }
                let base16 = (lastUTF8Idx == utf8View.endIndex)
                    ? rawLineText.utf16.endIndex
                    : (lastUTF8Idx.samePosition(in: rawLineText.utf16) ?? rawLineText.utf16.startIndex)
                let startUTF16 = lastUTF16Offset + rawLineText.utf16.distance(from: base16, to: start16)
                let lengthUTF16 = rawLineText.utf16.distance(from: start16, to: end16)
                lineMatchRanges.append(NSRange(location: startUTF16, length: lengthUTF16))
                lastByte = endByte
                lastUTF8Idx = endIdx
                lastUTF16Offset = startUTF16 + lengthUTF16
            }
        }

        let leadingTrimCount = rawLineText.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
        let preview = rawLineText.trimmingCharacters(in: .whitespaces)
        var column = 1
        var previewRange: NSRange? = nil
        if let firstRange = lineMatchRanges.first {
            column = firstRange.location + 1
            let adjStart = firstRange.location - leadingTrimCount
            let previewLen = preview.utf16.count
            if adjStart >= 0 && adjStart + firstRange.length <= previewLen {
                previewRange = NSRange(location: adjStart, length: firstRange.length)
            }
        }

        let verification: SearchLineVerification? = allSubmatchesValid
            ? SearchLineVerification(
                query: query,
                caseSensitive: options?.caseSensitive,
                wholeWord: options?.wholeWord,
                useRegex: options?.useRegex,
                rawLineText: rawLineText,
                lineMatchRanges: lineMatchRanges,
                documentLineStart: nil
            )
            : nil

        return SearchMatch(
            url: fileURL,
            relativePath: relPath,
            lineNumber: lineNum,
            column: column,
            linePreview: preview,
            matchCount: occurrences,
            previewMatchRange: previewRange,
            verification: verification
        )
    }

    private static func runRipgrepSearch(
        query: String,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int,
        ripgrepExecutablePath: String? = nil,
        excludedPaths: Set<String> = [],
        onBatch: (@Sendable ([SearchMatch]) -> Void)?
    ) -> WorkspaceSearchResultBatch? {
        guard let rgPath = ripgrepExecutablePath ?? LSPManager.findExecutableInCommonPaths("rg") else {
            return nil
        }

        let searchBaseURL: URL = {
            if case .folder(let folderURL) = options.scope {
                return folderURL.standardized
            }
            return rootURL.standardized
        }()

        var args = ["--json", "--crlf", "--max-filesize", "2M"]
        args.append(options.caseSensitive ? "--case-sensitive" : "--ignore-case")
        if options.wholeWord { args.append("--word-regexp") }
        if !options.useRegex { args.append("--fixed-strings") }
        if !options.respectGitIgnore { args.append("--no-ignore") }
        if options.includeHidden { args.append("--hidden") }
        if !options.includeExcluded {
            for ignored in [".git", ".build", ".swiftpm", "node_modules", ".DS_Store", "DerivedData", "__pycache__", ".pytest_cache", "target"] {
                args.append(contentsOf: ["--glob", "!\(ignored)"])
            }
        } else {
            args.append(contentsOf: ["--glob", "!.git"])
        }

        for glob in options.includeGlob.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !glob.isEmpty {
            args.append(contentsOf: ["--glob", glob])
        }
        for glob in options.effectiveExcludeGlob.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !glob.isEmpty {
            let neg = glob.hasPrefix("!") ? glob : "!\(glob)"
            args.append(contentsOf: ["--glob", neg])
        }
        args.append(contentsOf: ["--", query, "."])

        let process = Process()
        process.executableURL = URL(fileURLWithPath: rgPath)
        process.arguments = args
        process.currentDirectoryURL = searchBaseURL
        process.environment = ToolchainEnvironment.augmentedEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return nil
        }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let errHandle = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { try? errHandle.close() }
            _ = try? errHandle.readToEnd()
        }

        let deadline = Date().addingTimeInterval(12.0)
        var decoder = IncrementalLineDecoder()
        var matches: [SearchMatch] = []
        var pendingBatch: [SearchMatch] = []
        var lastFlush = Date()
        matches.reserveCapacity(min(256, maxMatches))
        var stoppedEarly = false
        var truncated = false
        let rootStdPath = rootURL.standardized.path
        let rootPrefix = rootStdPath.hasSuffix("/") ? rootStdPath : rootStdPath + "/"

        func handleRGJSONLine(_ line: String) {
            guard let match = parseRipgrepJSONLine(
                line,
                searchBaseURL: searchBaseURL,
                rootPrefix: rootPrefix,
                query: query,
                options: options
            ) else {
                return
            }
            if !excludedPaths.isEmpty {
                let stdPath = match.url.standardized.path
                if excludedPaths.contains(stdPath) || excludedPaths.contains(canonicalPath(for: match.url)) {
                    return
                }
            }
            if matches.count >= maxMatches {
                truncated = true
                return
            }
            matches.append(match)
            if onBatch != nil {
                pendingBatch.append(match)
                if pendingBatch.count >= 60 || Date().timeIntervalSince(lastFlush) >= 0.05 {
                    onBatch?(pendingBatch)
                    pendingBatch.removeAll(keepingCapacity: true)
                    lastFlush = Date()
                }
            }
        }

        let pid = process.processIdentifier
        let timeoutWorkItem = DispatchWorkItem {
            if process.isRunning {
                ProcessRunner.terminateProcessTree(rootPID: pid)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12.0, execute: timeoutWorkItem)
        defer { timeoutWorkItem.cancel() }

        let outHandle = outPipe.fileHandleForReading
        while true {
            if Task.isCancelled || Date() > deadline {
                stoppedEarly = true
                truncated = Date() > deadline
                ProcessRunner.terminateProcessTree(rootPID: pid)
                break
            }
            let chunk = (try? outHandle.read(upToCount: 32_768)) ?? Data()
            if chunk.isEmpty { break }
            for line in decoder.append(chunk) {
                handleRGJSONLine(line)
                if truncated {
                    stoppedEarly = true
                    ProcessRunner.terminateProcessTree(rootPID: pid)
                    break
                }
            }
            if stoppedEarly { break }
        }

        if !stoppedEarly {
            for line in decoder.flush() {
                handleRGJSONLine(line)
            }
        }
        if !pendingBatch.isEmpty {
            onBatch?(pendingBatch)
        }
        try? outHandle.close()
        process.waitUntilExit()

        if stoppedEarly {
            return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated)
        }
        guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
            return nil
        }
        return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated)
    }

    static func searchFallback(
        query: String,
        options: WorkspaceSearchOptions,
        files: [URL],
        rootPath: String,
        maxMatches: Int = 1500
    ) throws -> [SearchMatch] {
        try searchFallbackBatch(
            query: query,
            options: options,
            files: files,
            rootPath: rootPath,
            maxMatches: maxMatches
        ).matches
    }

    /// Returns true if `pattern` uses only constructs where a whole-text `firstMatch` starting at a
    /// line boundary is guaranteed to find every within-line match (no `\A`/`\Z`/`\z` or lookaround/inline-flag groups).
    private static func canUseWholeTextJumpScan(pattern: String) -> Bool {
        if pattern.contains("\\A") || pattern.contains("\\Z") || pattern.contains("\\z") {
            return false
        }
        var searchIndex = pattern.startIndex
        while let openRange = pattern[searchIndex...].range(of: "(?") {
            let after = openRange.upperBound
            if after >= pattern.endIndex || pattern[after] != ":" {
                return false
            }
            searchIndex = after
        }
        return true
    }

    private static func buildSearchMatchForLine(
        fullNS: NSString,
        fullLength: Int,
        lineNumber: Int,
        lineStart: Int,
        contentsEnd: Int,
        lineEnd: Int,
        url: URL,
        relativePath: String,
        regex: NSRegularExpression,
        query: String?,
        options: WorkspaceSearchOptions?,
        isMemoryContent: Bool
    ) -> SearchMatch? {
        let lineLength = contentsEnd - lineStart
        let lineText = fullNS.substring(with: NSRange(location: lineStart, length: lineLength))
        let lineMatches = regex.matches(in: lineText, range: NSRange(location: 0, length: lineLength))
        guard !lineMatches.isEmpty else { return nil }

        let leadingTrimCount = lineText.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
        let preview = lineText.trimmingCharacters(in: .whitespaces)
        let firstRange = lineMatches[0].range
        let col = firstRange.location + 1
        let adjStart = firstRange.location - leadingTrimCount
        let previewRange: NSRange? = (adjStart >= 0 && adjStart + firstRange.length <= preview.utf16.count)
            ? NSRange(location: adjStart, length: firstRange.length)
            : nil

        let before: [String]
        if lineStart > 0 {
            var prevStart = 0
            var prevEnd = 0
            var prevContentsEnd = 0
            fullNS.getLineStart(
                &prevStart,
                end: &prevEnd,
                contentsEnd: &prevContentsEnd,
                for: NSRange(location: lineStart - 1, length: 0)
            )
            let prevRange = NSRange(location: prevStart, length: prevContentsEnd - prevStart)
            before = [fullNS.substring(with: prevRange).trimmingCharacters(in: .whitespaces)]
        } else {
            before = []
        }

        let after: [String]
        if lineEnd < fullLength {
            var nextStart = 0
            var nextEnd = 0
            var nextContentsEnd = 0
            fullNS.getLineStart(
                &nextStart,
                end: &nextEnd,
                contentsEnd: &nextContentsEnd,
                for: NSRange(location: lineEnd, length: 0)
            )
            let nextRange = NSRange(location: nextStart, length: nextContentsEnd - nextStart)
            after = [fullNS.substring(with: nextRange).trimmingCharacters(in: .whitespaces)]
        } else {
            after = []
        }

        let verification = SearchLineVerification(
            query: query,
            caseSensitive: options?.caseSensitive,
            wholeWord: options?.wholeWord,
            useRegex: options?.useRegex,
            rawLineText: lineText,
            lineMatchRanges: lineMatches.map(\.range),
            documentLineStart: lineStart
        )
        return SearchMatch(
            url: url,
            relativePath: relativePath,
            lineNumber: lineNumber,
            column: col,
            linePreview: preview,
            matchCount: lineMatches.count,
            previewMatchRange: previewRange,
            contextBefore: before,
            contextAfter: after,
            isMemoryContent: isMemoryContent,
            verification: verification
        )
    }

    static func searchInText(
        content: String,
        url: URL,
        relativePath: String,
        regex: NSRegularExpression,
        query: String? = nil,
        options: WorkspaceSearchOptions? = nil,
        isMemoryContent: Bool = false,
        maxMatches: Int = 1500
    ) -> (matches: [SearchMatch], isTruncated: Bool) {
        let fullNS = content as NSString
        let fullLength = fullNS.length
        guard fullLength > 0 else { return ([], false) }

        var matches: [SearchMatch] = []
        var truncated = false

        if canUseWholeTextJumpScan(pattern: regex.pattern) {
            var cursorOffset = 0
            var cursorLine = 1
            var searchOffset = 0

            func advanceLineNumber(to targetOffset: Int) {
                while cursorOffset < targetOffset {
                    var stepStart = 0
                    var stepEnd = 0
                    var stepContentsEnd = 0
                    fullNS.getLineStart(
                        &stepStart,
                        end: &stepEnd,
                        contentsEnd: &stepContentsEnd,
                        for: NSRange(location: cursorOffset, length: 0)
                    )
                    if stepEnd <= cursorOffset { break }
                    cursorOffset = stepEnd
                    cursorLine += 1
                }
            }

            while searchOffset < fullLength {
                if Task.isCancelled { break }
                guard let candidate = regex.firstMatch(
                    in: content,
                    options: [],
                    range: NSRange(location: searchOffset, length: fullLength - searchOffset)
                ) else {
                    break
                }
                var lineStart = 0
                var lineEnd = 0
                var contentsEnd = 0
                fullNS.getLineStart(
                    &lineStart,
                    end: &lineEnd,
                    contentsEnd: &contentsEnd,
                    for: NSRange(location: candidate.range.location, length: 0)
                )
                advanceLineNumber(to: lineStart)

                let lineRange = NSRange(location: lineStart, length: contentsEnd - lineStart)
                // Always verify strictly within the single line so cross-line matches (e.g. `alpha\s+beta`)
                // are never accepted.
                if regex.firstMatch(in: content, options: [], range: lineRange) != nil {
                    if matches.count >= maxMatches {
                        truncated = true
                        break
                    }
                    if let match = buildSearchMatchForLine(
                        fullNS: fullNS,
                        fullLength: fullLength,
                        lineNumber: cursorLine,
                        lineStart: lineStart,
                        contentsEnd: contentsEnd,
                        lineEnd: lineEnd,
                        url: url,
                        relativePath: relativePath,
                        regex: regex,
                        query: query,
                        options: options,
                        isMemoryContent: isMemoryContent
                    ) {
                        matches.append(match)
                    }
                }

                if lineEnd <= searchOffset { break }
                advanceLineNumber(to: lineEnd)
                searchOffset = lineEnd
            }
            return (matches, truncated)
        }

        enumerateLineRangesUTF16(in: fullNS) { span, stop in
            if Task.isCancelled {
                stop = true
                return
            }
            let lineRange = NSRange(location: span.lineStart, length: span.contentsEnd - span.lineStart)
            guard regex.firstMatch(in: content, options: [], range: lineRange) != nil else {
                return
            }
            if matches.count >= maxMatches {
                truncated = true
                stop = true
                return
            }
            if let match = buildSearchMatchForLine(
                fullNS: fullNS,
                fullLength: fullLength,
                lineNumber: span.lineNumber,
                lineStart: span.lineStart,
                contentsEnd: span.contentsEnd,
                lineEnd: span.lineEnd,
                url: url,
                relativePath: relativePath,
                regex: regex,
                query: query,
                options: options,
                isMemoryContent: isMemoryContent
            ) {
                matches.append(match)
            }
        }
        return (matches, truncated)
    }

    static func searchFallbackBatch(
        query: String,
        options: WorkspaceSearchOptions,
        files: [URL],
        rootPath: String,
        maxMatches: Int = defaultMaxMatches,
        openBuffers: [String: String] = [:],
        onBatch: (@Sendable ([SearchMatch]) -> Void)? = nil
    ) throws -> WorkspaceSearchResultBatch {
        let regex = try buildRegex(query: query, options: options)
        let filter = CandidateFilter(rootURL: URL(fileURLWithPath: rootPath), options: options)

        var canonicalBuffers: [String: String] = [:]
        canonicalBuffers.reserveCapacity(openBuffers.count * 2)
        for (rawPath, text) in openBuffers {
            let u = URL(fileURLWithPath: rawPath).standardized
            canonicalBuffers[u.path] = text
            canonicalBuffers[canonicalPath(for: u)] = text
        }

        var seenCanonicalPaths = Set<String>()
        seenCanonicalPaths.reserveCapacity(files.count)
        var matches: [SearchMatch] = []
        var pendingBatch: [SearchMatch] = []
        var lastFlush = Date()
        var truncated = false
        for url in files {
            if Task.isCancelled { return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated) }
            guard let candidate = filter.evaluate(fileURL: url) else {
                continue
            }
            guard seenCanonicalPaths.insert(candidate.canonicalPath).inserted else {
                continue
            }

            let content: String
            let isMemory: Bool
            if let memText = canonicalBuffers[candidate.url.path] ?? canonicalBuffers[candidate.canonicalPath] {
                content = memText
                isMemory = true
            } else {
                if let size = (try? candidate.url.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 2_000_000 {
                    continue
                }
                guard let data = try? Data(contentsOf: candidate.url),
                      let decoded = SafeTextFileIO.decodeStrictPreservingBOM(data) else {
                    continue
                }
                content = decoded.text
                isMemory = false
            }

            let remaining = max(0, maxMatches - matches.count)
            let fileRes = searchInText(
                content: content,
                url: candidate.url,
                relativePath: candidate.displayRelativePath,
                regex: regex,
                query: query,
                options: options,
                isMemoryContent: isMemory,
                maxMatches: remaining
            )
            if !fileRes.matches.isEmpty {
                matches.append(contentsOf: fileRes.matches)
                if onBatch != nil {
                    pendingBatch.append(contentsOf: fileRes.matches)
                    if pendingBatch.count >= 60 || Date().timeIntervalSince(lastFlush) >= 0.05 {
                        onBatch?(pendingBatch)
                        pendingBatch.removeAll(keepingCapacity: true)
                        lastFlush = Date()
                    }
                }
            }
            if fileRes.isTruncated {
                truncated = true
                break
            }
        }
        if !pendingBatch.isEmpty {
            onBatch?(pendingBatch)
        }
        return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated)
    }

    /// Merges live unsaved dirty buffers into a disk search result batch (such as ripgrep output),
    /// overriding any stale disk results for the same file, enforcing the unified `CandidateFilter`,
    /// and strictly respecting `maxMatches` without ever exceeding the cap.
    static func mergeDirtyBufferMatches(
        into diskBatch: WorkspaceSearchResultBatch,
        dirtyBuffers: [String: String],
        query: String,
        regex: NSRegularExpression,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int = defaultMaxMatches
    ) -> WorkspaceSearchResultBatch {
        guard !dirtyBuffers.isEmpty else {
            if diskBatch.matches.count > maxMatches {
                return WorkspaceSearchResultBatch(
                    matches: Array(diskBatch.matches.prefix(maxMatches)),
                    isTruncated: true
                )
            }
            return diskBatch
        }

        var dirtyPathKeys = Set<String>()
        dirtyPathKeys.reserveCapacity(dirtyBuffers.count * 2)
        var orderedDirtyEntries: [(url: URL, canonicalPath: String, content: String)] = []
        orderedDirtyEntries.reserveCapacity(dirtyBuffers.count)

        for rawPath in dirtyBuffers.keys.sorted() {
            guard let content = dirtyBuffers[rawPath] else { continue }
            let u = URL(fileURLWithPath: rawPath).standardized
            let canon = canonicalPath(for: u)
            dirtyPathKeys.insert(u.path)
            dirtyPathKeys.insert(canon)
            orderedDirtyEntries.append((u, canon, content))
        }

        var merged = diskBatch.matches.filter { match in
            let stdPath = match.url.standardized.path
            return !dirtyPathKeys.contains(stdPath) && !dirtyPathKeys.contains(canonicalPath(for: match.url))
        }
        var truncated = diskBatch.isTruncated
        if merged.count > maxMatches {
            merged = Array(merged.prefix(maxMatches))
            truncated = true
        }

        if merged.count >= maxMatches && truncated {
            return WorkspaceSearchResultBatch(matches: merged, isTruncated: true)
        }

        let filter = CandidateFilter(rootURL: rootURL, options: options)
        var seenCanonicalPaths = Set<String>()
        seenCanonicalPaths.reserveCapacity(orderedDirtyEntries.count)

        for entry in orderedDirtyEntries {
            if Task.isCancelled { break }
            guard seenCanonicalPaths.insert(entry.canonicalPath).inserted else { continue }
            guard let candidate = filter.evaluate(fileURL: entry.url) else { continue }

            let remaining = max(0, maxMatches - merged.count)
            if remaining == 0 && truncated {
                break
            }
            let fileRes = searchInText(
                content: entry.content,
                url: candidate.url,
                relativePath: candidate.displayRelativePath,
                regex: regex,
                query: query,
                options: options,
                isMemoryContent: true,
                maxMatches: remaining
            )
            if !fileRes.matches.isEmpty {
                merged.append(contentsOf: fileRes.matches)
            }
            if fileRes.isTruncated {
                truncated = true
                break
            }
        }

        return WorkspaceSearchResultBatch(matches: merged, isTruncated: truncated)
    }
}

// MARK: - Debounced Global Workspace Search & Replace

extension WorkspaceState {
    var currentSearchOptions: WorkspaceSearchOptions {
        WorkspaceSearchOptions(
            caseSensitive: searchCaseSensitive,
            wholeWord: searchWholeWord,
            useRegex: searchUseRegex,
            includeGlob: searchIncludeGlob,
            excludeGlob: searchExcludeGlob,
            respectGitIgnore: searchState.respectGitIgnore,
            includeHidden: searchState.includeHidden,
            includeExcluded: searchState.includeExcluded,
            scope: searchState.searchScope,
            projectExcludedGlob: effectiveSearchExcludeGlob
        )
    }

    func performGlobalSearch(query: String? = nil, debounceMs: UInt64 = 120) {
        searchTask?.cancel()
        searchGeneration &+= 1
        let expectedGen = searchGeneration
        let activeQuery = query ?? searchQuery
        guard !activeQuery.isEmpty else {
            searchResults = []
            searchRegexError = nil
            searchState.isResultTruncated = false
            searchState.lastCompletedSearch = nil
            searchState.selectedMatchID = nil
            searchState.status = .idle
            isSearching = false
            return
        }

        let options = currentSearchOptions
        let compiledRegex: NSRegularExpression
        do {
            compiledRegex = try WorkspaceSearchEngine.buildRegex(query: activeQuery, options: options)
            searchRegexError = nil
        } catch {
            searchRegexError = error.localizedDescription
            searchResults = []
            searchState.isResultTruncated = false
            searchState.lastCompletedSearch = nil
            searchState.selectedMatchID = nil
            searchState.status = .failed(error.localizedDescription)
            isSearching = false
            return
        }

        isSearching = true
        searchState.status = .searching
        searchState.isResultTruncated = false
        searchState.lastCompletedSearch = nil
        searchState.selectedMatchID = nil
        let root = rootURL.standardized
        let rootPath = root.path

        // Capture open files and unsaved in-memory buffers so open files reflect live unsaved edits.
        var dirtyBuffers: [String: String] = [:]
        var openFileURLs: [URL] = []
        var dirtyExcludedPaths = Set<String>()
        for tab in openTabs where tab.virtualKey == nil {
            if let u = tab.url?.standardized {
                openFileURLs.append(u)
                if tab.isDirty {
                    dirtyBuffers[u.path] = tab.content
                    dirtyExcludedPaths.insert(u.path)
                    dirtyExcludedPaths.insert(WorkspaceSearchEngine.canonicalPath(for: u))
                }
            }
        }
        let capturedDirtyBuffers = dirtyBuffers
        let capturedOpenFiles = openFileURLs
        let capturedDirtyExcludedPaths = dirtyExcludedPaths
        let maxMatches = WorkspaceSearchEngine.defaultMaxMatches

        let candidateFiles: [URL] = {
            switch options.scope {
            case .openFiles:
                return capturedOpenFiles
            case .folder(let folderURL):
                let folderCanon = WorkspaceSearchEngine.canonicalPath(for: folderURL)
                return allWorkspaceFiles.filter {
                    WorkspaceSearchEngine.relativePath(
                        of: WorkspaceSearchEngine.canonicalPath(for: $0),
                        under: folderCanon
                    ) != nil
                }
            case .workspace:
                return allWorkspaceFiles
            }
        }()
        let shouldRecordHistory = (debounceMs == 0)

        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled else { return }

            let weakOwner = self
            let streamHandler: @Sendable ([SearchMatch]) -> Void = { chunk in
                Task { @MainActor in
                    guard let self = weakOwner,
                          !Task.isCancelled,
                          self.rootURL.standardized.path == rootPath,
                          self.searchGeneration == expectedGen, self.isSearching else { return }
                    if self.searchResults.count < maxMatches {
                        let remaining = maxMatches - self.searchResults.count
                        self.searchState.appendSearchResults(chunk.prefix(remaining))
                    }
                }
            }

            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == rootPath,
                      self.searchGeneration == expectedGen else { return }
                self.searchResults = []
            }

            var resultBatch: WorkspaceSearchResultBatch
            var searchFailedMessage: String? = nil

            if case .openFiles = options.scope {
                do {
                    resultBatch = try WorkspaceSearchEngine.searchFallbackBatch(
                        query: activeQuery,
                        options: options,
                        files: capturedOpenFiles,
                        rootPath: rootPath,
                        maxMatches: maxMatches,
                        openBuffers: capturedDirtyBuffers,
                        onBatch: streamHandler
                    )
                } catch {
                    resultBatch = WorkspaceSearchResultBatch(matches: [], isTruncated: false)
                    searchFailedMessage = error.localizedDescription
                }
            } else if let rgBatch = WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
                query: activeQuery,
                options: options,
                rootURL: root,
                maxMatches: maxMatches,
                excludedPaths: capturedDirtyExcludedPaths,
                onBatch: streamHandler
            ) {
                // Ripgrep searches disk only; merge live unsaved dirty buffers with the same
                // candidate scope/filter rules and strict result cap.
                resultBatch = WorkspaceSearchEngine.mergeDirtyBufferMatches(
                    into: rgBatch,
                    dirtyBuffers: capturedDirtyBuffers,
                    query: activeQuery,
                    regex: compiledRegex,
                    options: options,
                    rootURL: root,
                    maxMatches: maxMatches
                )
            } else {
                // Fallback disk scan + single-pass search: include any dirty buffer URLs not yet
                // present in the disk index, deduplicate & filter uniformly inside searchFallbackBatch,
                // and avoid re-searching dirty buffers a second time.
                let searchBaseURL: URL = {
                    if case .folder(let folderURL) = options.scope {
                        return folderURL.standardized
                    }
                    return root
                }()
                let diskFiles: [URL]
                if candidateFiles.isEmpty || options.includeHidden || options.includeExcluded || !options.respectGitIgnore {
                    diskFiles = WorkspaceSearchEngine.enumerateCandidateDiskFiles(
                        under: searchBaseURL,
                        rootURL: root,
                        options: options,
                        limit: 8000
                    )
                } else {
                    diskFiles = candidateFiles
                }
                let dirtyURLs = capturedDirtyBuffers.keys.sorted().map { URL(fileURLWithPath: $0).standardized }
                let fallbackFiles = dirtyURLs.isEmpty ? diskFiles : (diskFiles + dirtyURLs)
                do {
                    resultBatch = try WorkspaceSearchEngine.searchFallbackBatch(
                        query: activeQuery,
                        options: options,
                        files: fallbackFiles,
                        rootPath: rootPath,
                        maxMatches: maxMatches,
                        openBuffers: capturedDirtyBuffers,
                        onBatch: streamHandler
                    )
                } catch {
                    resultBatch = WorkspaceSearchResultBatch(matches: [], isTruncated: false)
                    searchFailedMessage = error.localizedDescription
                }
            }

            if Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self,
                          self.rootURL.standardized.path == rootPath,
                          self.searchGeneration == expectedGen else { return }
                    self.isSearching = false
                    self.searchState.status = .cancelled
                }
                return
            }

            let uniqueFileCount = Set(resultBatch.matches.map { $0.url.standardized.path }).count
            let totalOccurrences = resultBatch.matches.reduce(0) { $0 + max(1, $1.matchCount) }
            let signature = CompletedGlobalSearchSignature(
                rootPath: rootPath,
                query: activeQuery,
                options: options,
                isTruncated: resultBatch.isTruncated,
                totalOccurrences: totalOccurrences,
                matchingLineCount: resultBatch.matches.count,
                matchingFileCount: uniqueFileCount
            )
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.rootURL.standardized.path == rootPath,
                      self.searchGeneration == expectedGen else { return }
                self.searchResults = resultBatch.matches
                self.searchState.isResultTruncated = resultBatch.isTruncated
                self.searchState.lastCompletedSearch = signature
                self.isSearching = false
                if let errMsg = searchFailedMessage {
                    self.searchState.status = .failed(errMsg)
                } else if resultBatch.isTruncated {
                    self.searchState.status = .truncated
                } else if resultBatch.matches.isEmpty {
                    self.searchState.status = .noResults
                } else {
                    self.searchState.status = .results
                }
                if shouldRecordHistory {
                    self.recordCurrentSearchInHistory()
                }
            }
        }
    }
}
