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

struct WorkspaceReplaceSummary: Equatable, Sendable {
    let filesModified: Int
    let replacementsCount: Int
    let filesSkippedConflict: Int
    let filesSkippedEncoding: Int
    let filesFailed: Int

    init(
        filesModified: Int,
        replacementsCount: Int,
        filesSkippedConflict: Int = 0,
        filesSkippedEncoding: Int = 0,
        filesFailed: Int = 0
    ) {
        self.filesModified = filesModified
        self.replacementsCount = replacementsCount
        self.filesSkippedConflict = filesSkippedConflict
        self.filesSkippedEncoding = filesSkippedEncoding
        self.filesFailed = filesFailed
    }

    var totalIssues: Int {
        filesSkippedConflict + filesSkippedEncoding + filesFailed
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

    struct CompiledGlobMatcher: Sendable {
        private struct Entry: @unchecked Sendable {
            let regex: NSRegularExpression
            let matchFullPathOnly: Bool
        }

        private let entries: [Entry]
        var isEmpty: Bool { entries.isEmpty }

        init(rawGlobs: String) {
            let patterns = rawGlobs
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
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

    /// Streams ripgrep JSON output incrementally and terminates the `rg` child process immediately
    /// once `maxMatches` is reached or the parent `Task` is cancelled.
    /// Using `--json` preserves paths containing colons and returns exact per-line submatch counts.
    static func searchWithRipgrepIfAvailable(
        query: String,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int = 1500
    ) -> [SearchMatch]? {
        searchBatchWithRipgrepIfAvailable(
            query: query,
            options: options,
            rootURL: rootURL,
            maxMatches: maxMatches
        )?.matches
    }

    static func searchBatchWithRipgrepIfAvailable(
        query: String,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int = 1500,
        onBatch: (@Sendable ([SearchMatch]) -> Void)? = nil
    ) -> WorkspaceSearchResultBatch? {
        guard case .openFiles = options.scope else {
            return runRipgrepSearch(
                query: query,
                options: options,
                rootURL: rootURL,
                maxMatches: maxMatches,
                onBatch: onBatch
            )
        }
        return nil
    }

    private static func runRipgrepSearch(
        query: String,
        options: WorkspaceSearchOptions,
        rootURL: URL,
        maxMatches: Int,
        onBatch: (@Sendable ([SearchMatch]) -> Void)?
    ) -> WorkspaceSearchResultBatch? {
        guard let rgPath = LSPManager.findExecutableInCommonPaths("rg") else {
            return nil
        }

        let searchBaseURL: URL = {
            if case .folder(let folderURL) = options.scope {
                return folderURL.standardized
            }
            return rootURL.standardized
        }()

        var args = ["--json", "--max-filesize", "2M"]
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

        func parseRGJSONLine(_ line: String) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "match",
                  let matchData = obj["data"] as? [String: Any],
                  let pathObj = matchData["path"] as? [String: Any],
                  let rawPath = pathObj["text"] as? String,
                  let lineNum = matchData["line_number"] as? Int,
                  lineNum > 0 else {
                return
            }
            if matches.count >= maxMatches {
                truncated = true
                return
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
            let rawLineText: String
            if let linesObj = matchData["lines"] as? [String: Any],
               let text = linesObj["text"] as? String {
                rawLineText = text.trimmingCharacters(in: CharacterSet.newlines)
            } else {
                rawLineText = ""
            }
            let leadingTrimCount = rawLineText.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
            let preview = rawLineText.trimmingCharacters(in: .whitespaces)
            let submatches = matchData["submatches"] as? [[String: Any]] ?? []
            let occurrences = max(1, submatches.count)
            var column = 1
            var previewRange: NSRange? = nil
            if let first = submatches.first,
               let startByte = first["start"] as? Int,
               let endByte = first["end"] as? Int,
               let utf8Data = rawLineText.data(using: .utf8),
               startByte >= 0, endByte >= startByte, endByte <= utf8Data.count {
                let prefixStr = String(decoding: utf8Data.prefix(startByte), as: UTF8.self)
                let matchStr = String(decoding: utf8Data[utf8Data.index(utf8Data.startIndex, offsetBy: startByte)..<utf8Data.index(utf8Data.startIndex, offsetBy: endByte)], as: UTF8.self)
                let startUTF16 = prefixStr.utf16.count
                column = startUTF16 + 1
                let adjStart = startUTF16 - leadingTrimCount
                let previewLen = preview.utf16.count
                if adjStart >= 0 && adjStart + matchStr.utf16.count <= previewLen {
                    previewRange = NSRange(location: adjStart, length: matchStr.utf16.count)
                }
            }

            let match = SearchMatch(
                url: fileURL,
                relativePath: relPath,
                lineNumber: lineNum,
                column: column,
                linePreview: preview,
                matchCount: occurrences,
                previewMatchRange: previewRange
            )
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
                parseRGJSONLine(line)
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
                parseRGJSONLine(line)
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

    static func searchInText(
        content: String,
        url: URL,
        relativePath: String,
        regex: NSRegularExpression,
        isMemoryContent: Bool = false,
        maxMatches: Int = 1500
    ) -> (matches: [SearchMatch], isTruncated: Bool) {
        let fullNS = content as NSString
        guard regex.firstMatch(in: content, range: NSRange(location: 0, length: fullNS.length)) != nil else {
            return ([], false)
        }
        var lines: [String] = []
        content.enumerateLines { lineText, _ in
            lines.append(lineText)
        }
        var matches: [SearchMatch] = []
        var truncated = false
        for (idx, lineText) in lines.enumerated() {
            if Task.isCancelled { break }
            let nsLine = lineText as NSString
            let lineMatches = regex.matches(in: lineText, range: NSRange(location: 0, length: nsLine.length))
            guard !lineMatches.isEmpty else { continue }
            if matches.count >= maxMatches {
                truncated = true
                break
            }
            let leadingTrimCount = lineText.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
            let preview = lineText.trimmingCharacters(in: .whitespaces)
            let firstRange = lineMatches[0].range
            let col = firstRange.location + 1
            let adjStart = firstRange.location - leadingTrimCount
            let previewRange: NSRange? = (adjStart >= 0 && adjStart + firstRange.length <= preview.utf16.count)
                ? NSRange(location: adjStart, length: firstRange.length)
                : nil
            let before = idx > 0 ? [lines[idx - 1].trimmingCharacters(in: .whitespaces)] : []
            let after = idx + 1 < lines.count ? [lines[idx + 1].trimmingCharacters(in: .whitespaces)] : []
            matches.append(
                SearchMatch(
                    url: url,
                    relativePath: relativePath,
                    lineNumber: idx + 1,
                    column: col,
                    linePreview: preview,
                    matchCount: lineMatches.count,
                    previewMatchRange: previewRange,
                    contextBefore: before,
                    contextAfter: after,
                    isMemoryContent: isMemoryContent
                )
            )
        }
        return (matches, truncated)
    }

    static func searchFallbackBatch(
        query: String,
        options: WorkspaceSearchOptions,
        files: [URL],
        rootPath: String,
        maxMatches: Int = 1500,
        openBuffers: [String: String] = [:],
        onBatch: (@Sendable ([SearchMatch]) -> Void)? = nil
    ) throws -> WorkspaceSearchResultBatch {
        let regex = try buildRegex(query: query, options: options)
        let includeMatcher = CompiledGlobMatcher(rawGlobs: options.includeGlob)
        let excludeMatcher = CompiledGlobMatcher(rawGlobs: options.effectiveExcludeGlob)

        var matches: [SearchMatch] = []
        var pendingBatch: [SearchMatch] = []
        var lastFlush = Date()
        var truncated = false
        for url in files {
            if Task.isCancelled { return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated) }
            let stdURL = url.standardized
            let relPath = stdURL.path.hasPrefix(rootPath + "/")
                ? String(stdURL.path.dropFirst(rootPath.count + 1))
                : stdURL.lastPathComponent

            if !options.includeHidden && relPath.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                continue
            }
            if !includeMatcher.isEmpty && !includeMatcher.matches(relativePath: relPath) {
                continue
            }
            if !excludeMatcher.isEmpty && excludeMatcher.matches(relativePath: relPath) {
                continue
            }

            let content: String
            let isMemory: Bool
            if let memText = openBuffers[stdURL.path] {
                content = memText
                isMemory = true
            } else {
                if let size = (try? stdURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 2_000_000 {
                    continue
                }
                guard let data = try? Data(contentsOf: stdURL),
                      let decoded = SafeTextFileIO.decodeStrictPreservingBOM(data) else {
                    continue
                }
                content = decoded.text
                isMemory = false
            }

            let remaining = maxMatches - matches.count
            guard remaining > 0 else {
                truncated = true
                break
            }
            let fileRes = searchInText(
                content: content,
                url: stdURL,
                relativePath: relPath,
                regex: regex,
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
            if fileRes.isTruncated || matches.count >= maxMatches {
                truncated = fileRes.isTruncated || matches.count >= maxMatches
                if truncated { break }
            }
        }
        if !pendingBatch.isEmpty {
            onBatch?(pendingBatch)
        }
        return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated)
    }

    static func replaceInContent(
        _ content: String,
        query: String,
        replacement: String,
        options: WorkspaceSearchOptions
    ) throws -> (updated: String, count: Int) {
        let regex = try buildRegex(query: query, options: options)
        let ns = content as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let count = regex.numberOfMatches(in: content, range: fullRange)
        guard count > 0 else { return (content, 0) }
        let template = options.useRegex
            ? replacement
            : NSRegularExpression.escapedTemplate(for: replacement)
        let updated = regex.stringByReplacingMatches(in: content, range: fullRange, withTemplate: template)
        return (updated, count)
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

        // Capture unsaved in-memory buffers so open files reflect live unsaved edits.
        var dirtyBuffers: [String: String] = [:]
        var openFileURLs: [URL] = []
        for tab in openTabs where tab.virtualKey == nil {
            if let u = tab.url?.standardized {
                openFileURLs.append(u)
                if tab.isDirty {
                    dirtyBuffers[u.path] = tab.content
                }
            }
        }
        let capturedDirtyBuffers = dirtyBuffers
        let capturedOpenFiles = openFileURLs

        let candidateFiles: [URL] = {
            switch options.scope {
            case .openFiles:
                return capturedOpenFiles
            case .folder(let folderURL):
                let folderPrefix = folderURL.standardized.path.hasSuffix("/")
                    ? folderURL.standardized.path
                    : folderURL.standardized.path + "/"
                let filtered = allWorkspaceFiles.filter {
                    let p = $0.standardized.path
                    return p == folderURL.standardized.path || p.hasPrefix(folderPrefix)
                }
                return filtered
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
                          self.searchGeneration == expectedGen else { return }
                    if self.searchResults.count < 1500 {
                        let remaining = 1500 - self.searchResults.count
                        self.searchResults.append(contentsOf: chunk.prefix(remaining))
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
                onBatch: streamHandler
            ) {
                resultBatch = rgBatch
            } else {
                // Ensure folder/hidden searches fall back to scanning disk when cached index omits them.
                let fallbackFiles: [URL]
                if case .folder(let folderURL) = options.scope,
                   (candidateFiles.isEmpty || options.includeHidden || options.includeExcluded || !options.respectGitIgnore) {
                    fallbackFiles = WorkspaceState.scanAllFiles(
                        under: folderURL,
                        limit: 8000,
                        filter: ExplorerFilter(showHidden: options.includeHidden, excluded: options.effectiveExcludeGlob)
                    )
                } else if candidateFiles.isEmpty || options.includeHidden || options.includeExcluded || !options.respectGitIgnore {
                    fallbackFiles = WorkspaceState.scanAllFiles(
                        under: root,
                        limit: 8000,
                        filter: ExplorerFilter(showHidden: options.includeHidden, excluded: options.effectiveExcludeGlob)
                    )
                } else {
                    fallbackFiles = candidateFiles
                }
                do {
                    resultBatch = try WorkspaceSearchEngine.searchFallbackBatch(
                        query: activeQuery,
                        options: options,
                        files: fallbackFiles,
                        rootPath: rootPath,
                        openBuffers: capturedDirtyBuffers,
                        onBatch: streamHandler
                    )
                } catch {
                    resultBatch = WorkspaceSearchResultBatch(matches: [], isTruncated: false)
                    searchFailedMessage = error.localizedDescription
                }
            }

            // Merge live unsaved dirty open buffers into ripgrep results (replacing stale disk entries).
            if !capturedDirtyBuffers.isEmpty, case .workspace = options.scope {
                var merged = resultBatch.matches.filter { capturedDirtyBuffers[$0.url.standardized.path] == nil }
                var truncated = resultBatch.isTruncated
                let includeMatcher = WorkspaceSearchEngine.CompiledGlobMatcher(rawGlobs: options.includeGlob)
                let excludeMatcher = WorkspaceSearchEngine.CompiledGlobMatcher(rawGlobs: options.effectiveExcludeGlob)
                for (dirtyPath, content) in capturedDirtyBuffers {
                    let u = URL(fileURLWithPath: dirtyPath).standardized
                    let rel = dirtyPath.hasPrefix(rootPath + "/") ? String(dirtyPath.dropFirst(rootPath.count + 1)) : u.lastPathComponent
                    if !includeMatcher.isEmpty && !includeMatcher.matches(relativePath: rel) { continue }
                    if !excludeMatcher.isEmpty && excludeMatcher.matches(relativePath: rel) { continue }
                    let fileRes = WorkspaceSearchEngine.searchInText(
                        content: content,
                        url: u,
                        relativePath: rel,
                        regex: compiledRegex,
                        isMemoryContent: true,
                        maxMatches: max(1, 1500 - merged.count)
                    )
                    merged.append(contentsOf: fileRes.matches)
                    if fileRes.isTruncated { truncated = true }
                }
                resultBatch = WorkspaceSearchResultBatch(matches: merged, isTruncated: truncated)
            } else if !capturedDirtyBuffers.isEmpty, case .folder(let folderURL) = options.scope {
                let prefix = folderURL.standardized.path.hasSuffix("/") ? folderURL.standardized.path : folderURL.standardized.path + "/"
                var merged = resultBatch.matches.filter { capturedDirtyBuffers[$0.url.standardized.path] == nil }
                var truncated = resultBatch.isTruncated
                for (dirtyPath, content) in capturedDirtyBuffers where dirtyPath == folderURL.standardized.path || dirtyPath.hasPrefix(prefix) {
                    let u = URL(fileURLWithPath: dirtyPath).standardized
                    let rel = dirtyPath.hasPrefix(rootPath + "/") ? String(dirtyPath.dropFirst(rootPath.count + 1)) : u.lastPathComponent
                    let fileRes = WorkspaceSearchEngine.searchInText(
                        content: content,
                        url: u,
                        relativePath: rel,
                        regex: compiledRegex,
                        isMemoryContent: true,
                        maxMatches: max(1, 1500 - merged.count)
                    )
                    merged.append(contentsOf: fileRes.matches)
                    if fileRes.isTruncated { truncated = true }
                }
                resultBatch = WorkspaceSearchResultBatch(matches: merged, isTruncated: truncated)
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

    @discardableResult
    func replaceInWorkspaceFiles(
        urls targetURLs: [URL],
        query: String? = nil,
        replacement: String? = nil
    ) -> WorkspaceReplaceSummary {
        let q = query ?? searchQuery
        guard !q.isEmpty, !targetURLs.isEmpty else {
            return WorkspaceReplaceSummary(filesModified: 0, replacementsCount: 0)
        }
        let rep = replacement ?? globalReplaceQuery
        let options = currentSearchOptions
        let resolvedRootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRootPath == "/" ? "/" : resolvedRootPath + "/"

        var filesModified = 0
        var totalReplacements = 0
        var skippedConflict = 0
        var skippedEncoding = 0
        var failedCount = 0
        var seenPaths = Set<String>()

        for rawURL in targetURLs {
            let url = rawURL.standardized
            let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedURL.path.hasPrefix(rootPrefix) else {
                failedCount += 1
                continue
            }
            guard seenPaths.insert(resolvedURL.path).inserted else { continue }
            if hasUnsavedEditElsewhere(for: url) {
                skippedConflict += 1
                continue
            }

            let openIdx = editableTabIndex(for: url)
            if let openIdx, (openTabs[openIdx].hasExternalConflict || openTabs[openIdx].isDeletedOnDisk) {
                skippedConflict += 1
                continue
            }

            let sourceText: String
            let fileEncoding: String.Encoding
            let diskSnapshot: FileDiskSnapshot?
            let diskHash: Data?
            if let openIdx {
                sourceText = openTabs[openIdx].content
                fileEncoding = openTabs[openIdx].encoding
                diskSnapshot = openTabs[openIdx].savedDiskSnapshot
                diskHash = openTabs[openIdx].savedDiskContentHash
            } else {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    skippedConflict += 1
                    continue
                }
                guard Self.isWithinEditableFileSizeLimit(url), let data = try? Data(contentsOf: url) else {
                    failedCount += 1
                    continue
                }
                guard let decoded = Self.decodeTextFileStrict(data) else {
                    skippedEncoding += 1
                    continue
                }
                sourceText = decoded.text
                fileEncoding = decoded.encoding
                diskSnapshot = FileDiskSnapshot.capture(at: url)
                diskHash = Self.sha256Digest(of: data)
            }

            guard let result = try? WorkspaceSearchEngine.replaceInContent(
                sourceText,
                query: q,
                replacement: rep,
                options: options
            ), result.count > 0 else {
                continue
            }

            // Never silently flush unconfirmed dirty edits to disk during global replace;
            // update the open dirty buffer in memory so isDirty and Undo remain intact.
            if let openIdx, openTabs[openIdx].isDirty {
                let targetID = openTabs[openIdx].id
                if targetID == focusedTabID, let replaceAll = onReplaceAllTextInActiveEditor {
                    replaceAll(result.updated)
                } else {
                    _ = openTabs[openIdx].updateBufferContent(result.updated)
                    openTabs[openIdx].externalReloadRevision += 1
                    for pane in [EditorPane.primary, .secondary] {
                        handlers(for: pane)?.syncBufferExternally?(targetID, result.updated)
                    }
                    if isProductionDefaults {
                        LSPManager.shared.notifyDocumentChanged(
                            url: url,
                            language: openTabs[openIdx].language,
                            content: result.updated,
                            workspaceRoot: rootURL
                        )
                    }
                }
                syncMarkdownPreviewIfOpen(forSourceURL: url, content: result.updated)
                filesModified += 1
                totalReplacements += result.count
                continue
            }

            // Verify disk baseline before modifying clean files on disk.
            let diskCheck = checkDiskStateBeforeWrite(
                at: url,
                baselineSnapshot: diskSnapshot,
                baselineHash: diskHash,
                baselineText: sourceText,
                encoding: fileEncoding,
                hasExternalConflict: false,
                isDeletedOnDisk: false
            )
            switch diskCheck {
            case .ok:
                break
            case .conflict:
                if let openIdx {
                    openTabs[openIdx].hasExternalConflict = true
                    cancelAutoSave(for: openTabs[openIdx].id)
                }
                skippedConflict += 1
                continue
            case .deleted:
                if let openIdx {
                    openTabs[openIdx].isDeletedOnDisk = true
                    cancelAutoSave(for: openTabs[openIdx].id)
                }
                skippedConflict += 1
                continue
            case .unreadable:
                failedCount += 1
                continue
            }

            // Strictly preserve the original file encoding; never fall back to UTF-8 and corrupt the file.
            guard let encoded = Self.encodeText(result.updated, encoding: fileEncoding) else {
                skippedEncoding += 1
                continue
            }

            do {
                try SafeTextFileIO.writeDocument(encoded, to: url)
                let savedMeta = FileDiskSnapshot.capture(at: url)
                let savedHash = Self.sha256Digest(of: encoded)
                filesModified += 1
                totalReplacements += result.count

                if let openIdx {
                    openTabs[openIdx].replaceBufferAndMarkSaved(
                        result.updated,
                        diskSnapshot: savedMeta,
                        diskContentHash: savedHash
                    )
                    openTabs[openIdx].externalReloadRevision += 1
                    for pane in [EditorPane.primary, .secondary] {
                        handlers(for: pane)?.syncBufferExternally?(openTabs[openIdx].id, result.updated)
                    }
                    syncMarkdownPreviewIfOpen(forSourceURL: url, content: result.updated)
                    if isProductionDefaults {
                        LSPManager.shared.notifyDocumentSaved(
                            url: url,
                            language: openTabs[openIdx].language,
                            content: result.updated,
                            workspaceRoot: rootURL
                        )
                    }
                }
            } catch {
                failedCount += 1
                continue
            }
        }

        let summary = WorkspaceReplaceSummary(
            filesModified: filesModified,
            replacementsCount: totalReplacements,
            filesSkippedConflict: skippedConflict,
            filesSkippedEncoding: skippedEncoding,
            filesFailed: failedCount
        )
        if filesModified > 0 {
            refreshGitMetadata()
            performGlobalSearch(debounceMs: 0)
            syncFindStateAfterTabOrFocusChange()
        }
        if summary.totalIssues > 0 {
            statusMessage = L10n("search.replacedSummaryWithIssuesFormat", totalReplacements, filesModified, summary.totalIssues)
        } else if filesModified > 0 {
            statusMessage = L10n("search.replacedSummaryFormat", totalReplacements, filesModified)
        }
        return summary
    }

    func confirmAndReplaceAllInWorkspace() {
        guard !searchState.isSearching,
              let completed = searchState.lastCompletedSearch,
              completed.rootPath == rootURL.standardized.path,
              completed.query == searchQuery,
              completed.options == currentSearchOptions else {
            statusMessage = L10n("search.replaceAll.staleResults")
            return
        }
        let uniqueFiles = Array(Set(searchResults.map { $0.url.standardized }))
        guard !uniqueFiles.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = L10n("search.replaceAll.confirmTitleFormat", completed.totalOccurrences, uniqueFiles.count)
        let baseMessage = L10n("search.replaceAll.confirmMessageFormat", searchQuery, globalReplaceQuery)
        alert.informativeText = completed.isTruncated
            ? baseMessage + "\n\n" + L10n("search.replaceAll.confirmTruncatedNote")
            : baseMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("find.replaceAllButton"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        _ = replaceInWorkspaceFiles(urls: uniqueFiles)
    }
}
