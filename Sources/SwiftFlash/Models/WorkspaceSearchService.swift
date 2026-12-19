import AppKit
import Foundation

// MARK: - Workspace Search Options & Pure Engine

struct WorkspaceSearchOptions: Equatable, Sendable {
    var caseSensitive: Bool = false
    var wholeWord: Bool = false
    var useRegex: Bool = false
    var includeGlob: String = ""
    var excludeGlob: String = ""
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
        maxMatches: Int = 1500
    ) -> WorkspaceSearchResultBatch? {
        guard let rgPath = LSPManager.findExecutableInCommonPaths("rg") else {
            return nil
        }

        var args = ["--json", "--max-filesize", "2M"]
        args.append(options.caseSensitive ? "--case-sensitive" : "--ignore-case")
        if options.wholeWord { args.append("--word-regexp") }
        if !options.useRegex { args.append("--fixed-strings") }

        for glob in options.includeGlob.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !glob.isEmpty {
            args.append(contentsOf: ["--glob", glob])
        }
        for glob in options.excludeGlob.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !glob.isEmpty {
            let neg = glob.hasPrefix("!") ? glob : "!\(glob)"
            args.append(contentsOf: ["--glob", neg])
        }
        args.append(contentsOf: ["--", query, "."])

        let process = Process()
        process.executableURL = URL(fileURLWithPath: rgPath)
        process.arguments = args
        process.currentDirectoryURL = rootURL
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
        matches.reserveCapacity(min(256, maxMatches))
        var stoppedEarly = false
        var truncated = false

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
            var relPath = rawPath
            if relPath.hasPrefix("./") {
                relPath = String(relPath.dropFirst(2))
            }
            let rawLineText: String
            if let linesObj = matchData["lines"] as? [String: Any],
               let text = linesObj["text"] as? String {
                rawLineText = text.trimmingCharacters(in: CharacterSet.newlines)
            } else {
                rawLineText = ""
            }
            let submatches = matchData["submatches"] as? [[String: Any]] ?? []
            let occurrences = max(1, submatches.count)
            let preview = rawLineText.trimmingCharacters(in: .whitespaces)
            let fileURL = rootURL.appendingPathComponent(relPath).standardized

            matches.append(
                SearchMatch(
                    url: fileURL,
                    relativePath: relPath,
                    lineNumber: lineNum,
                    linePreview: preview,
                    matchCount: occurrences
                )
            )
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
        try? outHandle.close()
        process.waitUntilExit()

        if stoppedEarly {
            return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated)
        }
        // rg exit code: 0 = matches found, 1 = no matches, 2 = error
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

    static func searchFallbackBatch(
        query: String,
        options: WorkspaceSearchOptions,
        files: [URL],
        rootPath: String,
        maxMatches: Int = 1500
    ) throws -> WorkspaceSearchResultBatch {
        let regex = try buildRegex(query: query, options: options)
        let includeMatcher = CompiledGlobMatcher(rawGlobs: options.includeGlob)
        let excludeMatcher = CompiledGlobMatcher(rawGlobs: options.excludeGlob)

        var matches: [SearchMatch] = []
        var truncated = false
        for url in files {
            if Task.isCancelled { return WorkspaceSearchResultBatch(matches: matches, isTruncated: truncated) }
            let relPath = url.path.hasPrefix(rootPath + "/")
                ? String(url.path.dropFirst(rootPath.count + 1))
                : url.lastPathComponent

            if !includeMatcher.isEmpty && !includeMatcher.matches(relativePath: relPath) {
                continue
            }
            if !excludeMatcher.isEmpty && excludeMatcher.matches(relativePath: relPath) {
                continue
            }
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 2_000_000 {
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let decoded = WorkspaceState.decodeTextFileStrict(data) else {
                continue
            }
            let content = decoded.text

            let fullNS = content as NSString
            guard regex.firstMatch(in: content, range: NSRange(location: 0, length: fullNS.length)) != nil else {
                continue
            }

            var lineNumber = 0
            content.enumerateLines { lineText, stop in
                if Task.isCancelled {
                    stop = true
                    return
                }
                lineNumber += 1
                let nsLine = lineText as NSString
                let count = regex.numberOfMatches(in: lineText, range: NSRange(location: 0, length: nsLine.length))
                if count > 0 {
                    if matches.count >= maxMatches {
                        truncated = true
                        stop = true
                        return
                    }
                    matches.append(
                        SearchMatch(
                            url: url,
                            relativePath: relPath,
                            lineNumber: lineNumber,
                            linePreview: lineText.trimmingCharacters(in: .whitespaces),
                            matchCount: count
                        )
                    )
                }
            }
            if truncated { break }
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
            excludeGlob: searchExcludeGlob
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
            isSearching = false
            return
        }

        let options = currentSearchOptions
        do {
            _ = try WorkspaceSearchEngine.buildRegex(query: activeQuery, options: options)
            searchRegexError = nil
        } catch {
            searchRegexError = error.localizedDescription
            searchResults = []
            searchState.isResultTruncated = false
            searchState.lastCompletedSearch = nil
            isSearching = false
            return
        }

        isSearching = true
        searchState.isResultTruncated = false
        searchState.lastCompletedSearch = nil
        let files = allWorkspaceFiles
        let root = rootURL.standardized
        let rootPath = root.path

        searchTask = Task.detached(priority: .userInitiated) {
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled else { return }

            let resultBatch: WorkspaceSearchResultBatch
            if let rgBatch = WorkspaceSearchEngine.searchBatchWithRipgrepIfAvailable(
                query: activeQuery,
                options: options,
                rootURL: root
            ) {
                resultBatch = rgBatch
            } else {
                resultBatch = (try? WorkspaceSearchEngine.searchFallbackBatch(
                    query: activeQuery,
                    options: options,
                    files: files,
                    rootPath: rootPath
                )) ?? WorkspaceSearchResultBatch(matches: [], isTruncated: false)
            }

            guard !Task.isCancelled else { return }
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
            guard seenPaths.insert(url.path).inserted else { continue }

            let openIdx = openTabs.firstIndex(where: { $0.url?.standardized.path == url.path })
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
                guard let data = try? Data(contentsOf: url) else {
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
                try encoded.write(to: url, options: .atomic)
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
