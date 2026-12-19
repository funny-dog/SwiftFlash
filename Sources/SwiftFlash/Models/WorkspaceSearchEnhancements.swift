import AppKit
import CryptoKit
import Foundation

// MARK: - Search Scope, Status & History

enum WorkspaceSearchScope: Equatable, Hashable, Sendable {
    case workspace
    case folder(URL)
    case openFiles

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    var folderURL: URL? {
        if case .folder(let url) = self { return url }
        return nil
    }
}

enum WorkspaceSearchStatus: Equatable, Sendable {
    case idle
    case searching
    case noResults
    case results
    case truncated
    case cancelled
    case failed(String)
}

struct WorkspaceSearchHistoryEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let query: String
    let replaceQuery: String
    let caseSensitive: Bool
    let wholeWord: Bool
    let useRegex: Bool
    let includeGlob: String
    let excludeGlob: String
    let respectGitIgnore: Bool
    let includeHidden: Bool
    let includeExcluded: Bool
    let timestamp: TimeInterval

    init(
        id: UUID = UUID(),
        query: String,
        replaceQuery: String = "",
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        useRegex: Bool = false,
        includeGlob: String = "",
        excludeGlob: String = "",
        respectGitIgnore: Bool = true,
        includeHidden: Bool = false,
        includeExcluded: Bool = false,
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.query = query
        self.replaceQuery = replaceQuery
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.useRegex = useRegex
        self.includeGlob = includeGlob
        self.excludeGlob = excludeGlob
        self.respectGitIgnore = respectGitIgnore
        self.includeHidden = includeHidden
        self.includeExcluded = includeExcluded
        self.timestamp = timestamp
    }

    func matchesSignature(of other: WorkspaceSearchHistoryEntry) -> Bool {
        query == other.query
            && replaceQuery == other.replaceQuery
            && caseSensitive == other.caseSensitive
            && wholeWord == other.wholeWord
            && useRegex == other.useRegex
            && includeGlob == other.includeGlob
            && excludeGlob == other.excludeGlob
            && respectGitIgnore == other.respectGitIgnore
            && includeHidden == other.includeHidden
            && includeExcluded == other.includeExcluded
    }
}

enum WorkspaceSearchHistoryStore {
    private static let keyPrefix = "swiftflash.searchHistory.v1."
    static let maxEntries = 25

    private static func storageKey(for projectRoot: URL) -> String {
        let digest = SHA256.hash(data: Data(projectRoot.standardized.path.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return keyPrefix + hex
    }

    static func load(for projectRoot: URL, userDefaults: UserDefaults) -> [WorkspaceSearchHistoryEntry] {
        guard let data = userDefaults.data(forKey: storageKey(for: projectRoot)),
              let decoded = try? JSONDecoder().decode([WorkspaceSearchHistoryEntry].self, from: data) else {
            return []
        }
        return decoded
    }

    @discardableResult
    static func record(
        _ entry: WorkspaceSearchHistoryEntry,
        for projectRoot: URL,
        userDefaults: UserDefaults
    ) -> [WorkspaceSearchHistoryEntry] {
        let trimmed = entry.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return load(for: projectRoot, userDefaults: userDefaults)
        }
        var existing = load(for: projectRoot, userDefaults: userDefaults)
        existing.removeAll { $0.matchesSignature(of: entry) }
        existing.insert(entry, at: 0)
        if existing.count > maxEntries {
            existing = Array(existing.prefix(maxEntries))
        }
        persist(existing, for: projectRoot, userDefaults: userDefaults)
        return existing
    }

    @discardableResult
    static func remove(
        id: UUID,
        for projectRoot: URL,
        userDefaults: UserDefaults
    ) -> [WorkspaceSearchHistoryEntry] {
        var existing = load(for: projectRoot, userDefaults: userDefaults)
        existing.removeAll { $0.id == id }
        persist(existing, for: projectRoot, userDefaults: userDefaults)
        return existing
    }

    static func clear(for projectRoot: URL, userDefaults: UserDefaults) {
        userDefaults.removeObject(forKey: storageKey(for: projectRoot))
    }

    private static func persist(
        _ entries: [WorkspaceSearchHistoryEntry],
        for projectRoot: URL,
        userDefaults: UserDefaults
    ) {
        if let data = try? JSONEncoder().encode(entries) {
            userDefaults.set(data, forKey: storageKey(for: projectRoot))
        }
    }
}

// MARK: - Replace Preview Plan & Safe Atomic Execution

struct ReplacePlanMatch: Identifiable, Equatable, Sendable {
    let id: UUID
    let utf16Range: NSRange
    let lineNumber: Int
    let column: Int
    let originalLine: String
    let replacedLine: String
    let replacementText: String
    var isSelected: Bool

    init(
        id: UUID = UUID(),
        utf16Range: NSRange,
        lineNumber: Int,
        column: Int,
        originalLine: String,
        replacedLine: String,
        replacementText: String,
        isSelected: Bool = true
    ) {
        self.id = id
        self.utf16Range = utf16Range
        self.lineNumber = lineNumber
        self.column = column
        self.originalLine = originalLine
        self.replacedLine = replacedLine
        self.replacementText = replacementText
        self.isSelected = isSelected
    }
}

struct ReplacePlanFile: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let relativePath: String
    let originalText: String
    let originalEncodingRaw: UInt
    let hadUTF8BOM: Bool
    let originalPOSIXPermissions: Int?
    let baselineSnapshot: FileDiskSnapshot?
    let baselineDiskHash: Data?
    let isDirtyOpenBuffer: Bool
    var matches: [ReplacePlanMatch]

    var originalEncoding: String.Encoding {
        String.Encoding(rawValue: originalEncodingRaw)
    }

    var selectedMatchCount: Int {
        matches.reduce(0) { $0 + ($1.isSelected ? 1 : 0) }
    }

    var isAllSelected: Bool {
        !matches.isEmpty && matches.allSatisfy(\.isSelected)
    }

    var isPartiallySelected: Bool {
        let count = selectedMatchCount
        return count > 0 && count < matches.count
    }

    func buildUpdatedText() -> (text: String, appliedCount: Int) {
        let selected = matches
            .filter(\.isSelected)
            .sorted { lhs, rhs in
                if lhs.utf16Range.location != rhs.utf16Range.location {
                    return lhs.utf16Range.location > rhs.utf16Range.location
                }
                return lhs.utf16Range.length > rhs.utf16Range.length
            }
        guard !selected.isEmpty else { return (originalText, 0) }
        let mutable = NSMutableString(string: originalText)
        var applied = 0
        for item in selected {
            let r = item.utf16Range
            guard r.location >= 0, r.length >= 0, r.location <= mutable.length - r.length else {
                continue
            }
            mutable.replaceCharacters(in: r, with: item.replacementText)
            applied += 1
        }
        return (mutable as String, applied)
    }
}

struct ReplacePreviewPlan: Identifiable, Equatable, Sendable {
    let id: UUID
    let rootURL: URL
    let query: String
    let replacement: String
    let options: WorkspaceSearchOptions
    let isTruncated: Bool
    var files: [ReplacePlanFile]

    var totalFileCount: Int { files.count }
    var selectedFileCount: Int { files.reduce(0) { $0 + ($1.selectedMatchCount > 0 ? 1 : 0) } }
    var totalMatchCount: Int { files.reduce(0) { $0 + $1.matches.count } }
    var selectedMatchCount: Int { files.reduce(0) { $0 + $1.selectedMatchCount } }

    mutating func setFileSelected(fileID: UUID, selected: Bool) {
        guard let idx = files.firstIndex(where: { $0.id == fileID }) else { return }
        for mIdx in files[idx].matches.indices {
            files[idx].matches[mIdx].isSelected = selected
        }
    }

    mutating func setMatchSelected(fileID: UUID, matchID: UUID, selected: Bool) {
        guard let fIdx = files.firstIndex(where: { $0.id == fileID }),
              let mIdx = files[fIdx].matches.firstIndex(where: { $0.id == matchID }) else { return }
        files[fIdx].matches[mIdx].isSelected = selected
    }

    mutating func selectAll() {
        for fIdx in files.indices {
            for mIdx in files[fIdx].matches.indices {
                files[fIdx].matches[mIdx].isSelected = true
            }
        }
    }

    mutating func deselectAll() {
        for fIdx in files.indices {
            for mIdx in files[fIdx].matches.indices {
                files[fIdx].matches[mIdx].isSelected = false
            }
        }
    }
}

enum ReplaceFileOutcomeKind: String, Equatable, Sendable {
    case modified
    case skippedModifiedAfterPreview
    case skippedDeleted
    case skippedDirtyElsewhere
    case skippedEncoding
    case skippedOutsideWorkspace
    case skippedBinary
    case skippedCancelled
    case failed
}

struct ReplaceFileOutcome: Identifiable, Equatable, Sendable {
    let id = UUID()
    let relativePath: String
    let kind: ReplaceFileOutcomeKind
    let replacementsApplied: Int
    let reason: String
}

struct ReplaceExecutionReport: Equatable, Sendable {
    let filesModified: Int
    let replacementsApplied: Int
    let filesSkipped: Int
    let filesFailed: Int
    let wasCancelled: Bool
    let wasTruncatedPlan: Bool
    let outcomes: [ReplaceFileOutcome]
    let modifiedURLs: [URL]
}

// MARK: - Encoding & BOM Preservation Helpers

enum SafeTextFileIO {
    static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    static func decodeStrictPreservingBOM(_ data: Data) -> (text: String, encoding: String.Encoding, hadUTF8BOM: Bool)? {
        if data.isEmpty {
            return ("", .utf8, false)
        }
        if data.starts(with: utf8BOM) {
            let body = data.dropFirst(3)
            guard !WorkspaceState.isLikelyBinaryData(Data(body)),
                  let str = String(data: body, encoding: .utf8) else {
                return nil
            }
            return (str, .utf8, true)
        }
        guard let decoded = WorkspaceState.decodeTextFileStrict(data) else {
            return nil
        }
        return (decoded.text, decoded.encoding, false)
    }

    static func encodePreservingBOM(_ text: String, encoding: String.Encoding, hadUTF8BOM: Bool) -> Data? {
        guard let encoded = WorkspaceState.encodeText(text, encoding: encoding) else {
            return nil
        }
        if encoding == .utf8 && hadUTF8BOM {
            var out = utf8BOM
            out.append(encoded)
            return out
        }
        return encoded
    }

    static func writeDocument(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        try writeAtomicallyPreservingPermissions(data: data, to: target,
                                                 posixPermissions: readPOSIXPermissions(at: target))
    }

    static func writeAtomicallyPreservingPermissions(
        data: Data,
        to url: URL,
        posixPermissions: Int?
    ) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let current = readPOSIXPermissions(at: url.resolvingSymlinksInPath())
            guard FileManager.default.isWritableFile(atPath: url.path),
                  current.map({ $0 & 0o222 != 0 }) ?? false else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let target = url.resolvingSymlinksInPath()
        try data.write(to: target, options: .atomic)
        if let perms = posixPermissions {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: perms & 0o777)],
                ofItemAtPath: target.path
            )
        }
    }

    static func readPOSIXPermissions(at url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              let num = attrs[.posixPermissions] as? NSNumber else {
            return nil
        }
        return num.intValue
    }

    static func isInsideWorkspace(_ url: URL, rootURL: URL) -> Bool {
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = resolvedRoot == "/" ? "/" : resolvedRoot + "/"
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL.path
        return resolvedURL.hasPrefix(prefix)
    }
}

// MARK: - Replace Plan Builder

enum ReplacePlanBuilder {
    static func buildMatches(
        in content: String,
        query: String,
        replacement: String,
        options: WorkspaceSearchOptions
    ) throws -> [ReplacePlanMatch] {
        let regex = try WorkspaceSearchEngine.buildRegex(query: query, options: options)
        let ns = content as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let rawMatches = regex.matches(in: content, range: fullRange)
        guard !rawMatches.isEmpty else { return [] }

        let template = options.useRegex
            ? replacement
            : NSRegularExpression.escapedTemplate(for: replacement)

        // Precompute line start UTF-16 offsets for O(log N) line/col lookup.
        var lineStarts: [Int] = [0]
        var idx = 0
        while idx < ns.length {
            let ch = ns.character(at: idx)
            if ch == 0x000A {
                lineStarts.append(idx + 1)
            } else if ch == 0x000D {
                if idx + 1 < ns.length && ns.character(at: idx + 1) == 0x000A {
                    lineStarts.append(idx + 2)
                    idx += 1
                } else {
                    lineStarts.append(idx + 1)
                }
            }
            idx += 1
        }

        func lineIndex(for location: Int) -> Int {
            var lo = 0
            var hi = lineStarts.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if lineStarts[mid] <= location {
                    lo = mid
                } else {
                    hi = mid - 1
                }
            }
            return lo
        }

        func lineBounds(for lineIdx: Int) -> NSRange {
            let start = lineStarts[lineIdx]
            let rawEnd = lineIdx + 1 < lineStarts.count ? lineStarts[lineIdx + 1] : ns.length
            var end = rawEnd
            while end > start {
                let ch = ns.character(at: end - 1)
                if ch == 0x000A || ch == 0x000D {
                    end -= 1
                } else {
                    break
                }
            }
            return NSRange(location: start, length: end - start)
        }

        var result: [ReplacePlanMatch] = []
        result.reserveCapacity(rawMatches.count)

        for match in rawMatches {
            let range = match.range
            let lIdx = lineIndex(for: range.location)
            let lStart = lineStarts[lIdx]
            let lineRange = lineBounds(for: lIdx)
            let originalLine = ns.substring(with: lineRange)
            let replacementText = regex.replacementString(
                for: match,
                in: content,
                offset: 0,
                template: template
            )

            let replacedLine: String
            let relStart = range.location - lineRange.location
            if relStart >= 0 && relStart + range.length <= lineRange.length {
                let mutableLine = NSMutableString(string: originalLine)
                mutableLine.replaceCharacters(
                    in: NSRange(location: relStart, length: range.length),
                    with: replacementText
                )
                replacedLine = mutableLine as String
            } else {
                replacedLine = replacementText
            }

            result.append(ReplacePlanMatch(
                utf16Range: range,
                lineNumber: lIdx + 1,
                column: (range.location - lStart) + 1,
                originalLine: originalLine,
                replacedLine: replacedLine,
                replacementText: replacementText,
                isSelected: true
            ))
        }
        return result
    }
}

// MARK: - WorkspaceState Integration Helpers

extension WorkspaceState {
    func buildReplacePreviewPlan(
        from matches: [SearchMatch]? = nil,
        query: String? = nil,
        replacement: String? = nil
    ) -> ReplacePreviewPlan? {
        let q = query ?? searchQuery
        let rep = replacement ?? globalReplaceQuery
        guard !q.isEmpty else { return nil }
        let options = currentSearchOptions
        let targetMatches = matches ?? searchResults
        guard !targetMatches.isEmpty else { return nil }

        let root = rootURL.standardized
        let rootPath = root.path
        var seenPaths = Set<String>()
        var planFiles: [ReplacePlanFile] = []

        for match in targetMatches {
            let url = match.url.standardized
            guard SafeTextFileIO.isInsideWorkspace(url, rootURL: root) else { continue }
            guard Self.isWithinEditableFileSizeLimit(url),
                  seenPaths.insert(url.resolvingSymlinksInPath().standardized.path).inserted else { continue }

            let openIdx = editableTabIndex(for: url)
            let sourceText: String
            let encoding: String.Encoding
            let hadUTF8BOM: Bool
            let perms = SafeTextFileIO.readPOSIXPermissions(at: url)
            let snapshot: FileDiskSnapshot?
            let diskHash: Data?
            let isDirtyBuffer: Bool

            if let openIdx {
                sourceText = openTabs[openIdx].content
                encoding = openTabs[openIdx].encoding
                if let diskData = try? Data(contentsOf: url) {
                    hadUTF8BOM = diskData.starts(with: SafeTextFileIO.utf8BOM)
                    snapshot = openTabs[openIdx].savedDiskSnapshot ?? FileDiskSnapshot.capture(at: url)
                    diskHash = openTabs[openIdx].savedDiskContentHash ?? Self.sha256Digest(of: diskData)
                } else {
                    hadUTF8BOM = false
                    snapshot = openTabs[openIdx].savedDiskSnapshot
                    diskHash = openTabs[openIdx].savedDiskContentHash
                }
                isDirtyBuffer = openTabs[openIdx].isDirty
            } else {
                guard let data = try? Data(contentsOf: url),
                      let decoded = SafeTextFileIO.decodeStrictPreservingBOM(data) else {
                    continue
                }
                sourceText = decoded.text
                encoding = decoded.encoding
                hadUTF8BOM = decoded.hadUTF8BOM
                snapshot = FileDiskSnapshot.capture(at: url)
                diskHash = Self.sha256Digest(of: data)
                isDirtyBuffer = false
            }

            guard let builtMatches = try? ReplacePlanBuilder.buildMatches(
                in: sourceText,
                query: q,
                replacement: rep,
                options: options
            ), !builtMatches.isEmpty else {
                continue
            }

            let relPath = url.path.hasPrefix(rootPath + "/")
                ? String(url.path.dropFirst(rootPath.count + 1))
                : url.lastPathComponent

            planFiles.append(ReplacePlanFile(
                id: UUID(),
                url: url,
                relativePath: relPath,
                originalText: sourceText,
                originalEncodingRaw: encoding.rawValue,
                hadUTF8BOM: hadUTF8BOM,
                originalPOSIXPermissions: perms,
                baselineSnapshot: snapshot,
                baselineDiskHash: diskHash,
                isDirtyOpenBuffer: isDirtyBuffer,
                matches: builtMatches
            ))
        }

        guard !planFiles.isEmpty else { return nil }
        return ReplacePreviewPlan(
            id: UUID(),
            rootURL: root,
            query: q,
            replacement: rep,
            options: options,
            isTruncated: searchState.isResultTruncated,
            files: planFiles
        )
    }

    func executeReplacePlan(
        _ plan: ReplacePreviewPlan,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> ReplaceExecutionReport {
        var filesModified = 0
        var totalReplacements = 0
        var filesSkipped = 0
        var filesFailed = 0
        var outcomes: [ReplaceFileOutcome] = []
        var modifiedURLs: [URL] = []
        var cancelled = false

        for file in plan.files {
            if rootURL.standardized != plan.rootURL.standardized || isCancelled() {
                cancelled = true
                if file.selectedMatchCount > 0 {
                    filesSkipped += 1
                    outcomes.append(ReplaceFileOutcome(
                        relativePath: file.relativePath,
                        kind: .skippedCancelled,
                        replacementsApplied: 0,
                        reason: L10n("search.replace.reason.cancelled")
                    ))
                }
                continue
            }

            let (updatedText, appliedCount) = file.buildUpdatedText()
            guard appliedCount > 0 else { continue }

            let url = file.url.standardized
            guard SafeTextFileIO.isInsideWorkspace(url, rootURL: plan.rootURL) else {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedOutsideWorkspace,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.outsideWorkspace")
                ))
                continue
            }

            // Never overwrite unsaved edits in other live windows or background cached project sessions.
            if hasUnsavedEditElsewhere(for: url) {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedDirtyElsewhere,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.dirtyElsewhere")
                ))
                continue
            }

            let openIdx = editableTabIndex(for: url)

            // Never promote a preview of a discarded buffer to a disk write.
            if file.isDirtyOpenBuffer && openIdx.map({ openTabs[$0].isDirty }) != true {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(relativePath: file.relativePath,
                    kind: .skippedModifiedAfterPreview, replacementsApplied: 0,
                    reason: L10n("search.replace.reason.modifiedAfterPreview")))
                continue
            }

            // If this file is open and dirty in the current workspace, verify buffer still matches preview baseline.
            if let openIdx, openTabs[openIdx].isDirty {
                if openTabs[openIdx].hasExternalConflict || openTabs[openIdx].isDeletedOnDisk
                    || !DocumentPolicy.identical(openTabs[openIdx].content, file.originalText) {
                    filesSkipped += 1
                    outcomes.append(ReplaceFileOutcome(
                        relativePath: file.relativePath,
                        kind: .skippedModifiedAfterPreview,
                        replacementsApplied: 0,
                        reason: L10n("search.replace.reason.modifiedAfterPreview")
                    ))
                    continue
                }
                let targetID = openTabs[openIdx].id
                if targetID == focusedTabID, let replaceAll = onReplaceAllTextInActiveEditor {
                    replaceAll(updatedText)
                } else {
                    _ = openTabs[openIdx].updateBufferContent(updatedText)
                    openTabs[openIdx].externalReloadRevision += 1
                    for pane in [EditorPane.primary, .secondary] {
                        handlers(for: pane)?.syncBufferExternally?(targetID, updatedText)
                    }
                    if isProductionDefaults {
                        LSPManager.shared.notifyDocumentChanged(
                            url: url,
                            language: openTabs[openIdx].language,
                            content: updatedText,
                            workspaceRoot: rootURL
                        )
                    }
                }
                syncMarkdownPreviewIfOpen(forSourceURL: url, content: updatedText)
                filesModified += 1
                totalReplacements += appliedCount
                modifiedURLs.append(url)
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .modified,
                    replacementsApplied: appliedCount,
                    reason: L10n("search.replace.reason.modifiedBuffer")
                ))
                continue
            }

            // Disk file path: verify existence and content hash match preview baseline before writing.
            guard FileManager.default.fileExists(atPath: url.path) else {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedDeleted,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.deleted")
                ))
                continue
            }

            guard Self.isWithinEditableFileSizeLimit(url), let currentData = try? Data(contentsOf: url) else {
                filesFailed += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .failed,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.unreadable")
                ))
                continue
            }

            guard let decoded = SafeTextFileIO.decodeStrictPreservingBOM(currentData) else {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedBinary,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.encodingOrBinary")
                ))
                continue
            }

            let currentHash = Self.sha256Digest(of: currentData)
            let baselineMatches: Bool
            if let expectedHash = file.baselineDiskHash {
                baselineMatches = (currentHash == expectedHash)
            } else {
                baselineMatches = (DocumentPolicy.identical(decoded.text, file.originalText))
            }

            guard baselineMatches else {
                if let openIdx {
                    openTabs[openIdx].hasExternalConflict = true
                    cancelAutoSave(for: openTabs[openIdx].id)
                }
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedModifiedAfterPreview,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.modifiedAfterPreview")
                ))
                continue
            }

            guard let encoded = SafeTextFileIO.encodePreservingBOM(
                updatedText,
                encoding: file.originalEncoding,
                hadUTF8BOM: file.hadUTF8BOM
            ) else {
                filesSkipped += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .skippedEncoding,
                    replacementsApplied: 0,
                    reason: L10n("search.replace.reason.encodingOrBinary")
                ))
                continue
            }

            do {
                let perms = SafeTextFileIO.readPOSIXPermissions(at: url)
                try SafeTextFileIO.writeAtomicallyPreservingPermissions(
                    data: encoded,
                    to: url,
                    posixPermissions: perms
                )
                let savedMeta = FileDiskSnapshot.capture(at: url)
                let savedHash = Self.sha256Digest(of: encoded)
                filesModified += 1
                totalReplacements += appliedCount
                modifiedURLs.append(url)
                if let openIdx {
                    openTabs[openIdx].replaceBufferAndMarkSaved(
                        updatedText,
                        diskSnapshot: savedMeta,
                        diskContentHash: savedHash
                    )
                    openTabs[openIdx].externalReloadRevision += 1
                    for pane in [EditorPane.primary, .secondary] {
                        handlers(for: pane)?.syncBufferExternally?(openTabs[openIdx].id, updatedText)
                    }
                    syncMarkdownPreviewIfOpen(forSourceURL: url, content: updatedText)
                    if isProductionDefaults {
                        LSPManager.shared.notifyDocumentSaved(
                            url: url,
                            language: openTabs[openIdx].language,
                            content: updatedText,
                            workspaceRoot: rootURL
                        )
                    }
                }
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .modified,
                    replacementsApplied: appliedCount,
                    reason: L10n("search.replace.reason.saved")
                ))
            } catch {
                filesFailed += 1
                outcomes.append(ReplaceFileOutcome(
                    relativePath: file.relativePath,
                    kind: .failed,
                    replacementsApplied: 0,
                    reason: error.localizedDescription
                ))
            }
        }

        if filesModified > 0 {
            refreshGitMetadata()
            performGlobalSearch(debounceMs: 0)
            syncFindStateAfterTabOrFocusChange()
        }

        let report = ReplaceExecutionReport(
            filesModified: filesModified,
            replacementsApplied: totalReplacements,
            filesSkipped: filesSkipped,
            filesFailed: filesFailed,
            wasCancelled: cancelled,
            wasTruncatedPlan: plan.isTruncated,
            outcomes: outcomes,
            modifiedURLs: modifiedURLs
        )
        if plan.isTruncated {
            statusMessage = L10n(
                "search.replace.summaryTruncatedFormat",
                totalReplacements,
                filesModified,
                filesSkipped,
                filesFailed
            )
        } else if filesSkipped > 0 || filesFailed > 0 || cancelled {
            statusMessage = L10n(
                "search.replacedSummaryWithIssuesFormat",
                totalReplacements,
                filesModified,
                filesSkipped + filesFailed
            )
        } else if filesModified > 0 {
            statusMessage = L10n("search.replacedSummaryFormat", totalReplacements, filesModified)
        }
        return report
    }

    func editableTabIndex(for url: URL) -> Int? {
        let path = url.standardized.path
        if let direct = openTabs.firstIndex(where: { $0.virtualKey == nil && $0.url?.standardized.path == path }) {
            return direct
        }
        let resolved = url.resolvingSymlinksInPath().standardized.path
        return openTabs.firstIndex {
            $0.virtualKey == nil && $0.url?.resolvingSymlinksInPath().standardized.path == resolved
        }
    }

    func hasUnsavedEditElsewhere(for url: URL) -> Bool {
        let resolvedPath = url.resolvingSymlinksInPath().standardized.path
        let stdPath = url.standardized.path
        let currentRootPath = rootURL.standardized.path

        for ws in liveWorkspaces {
            if ws !== self {
                if ws.openTabs.contains(where: { tab in
                    guard tab.isDirty, let tURL = tab.url else { return false }
                    return tURL.standardized.path == stdPath
                        || tURL.resolvingSymlinksInPath().standardized.path == resolvedPath
                }) {
                    return true
                }
            }
            for (projKey, snapshot) in ws.projectSessions where !(ws === self && projKey == currentRootPath) {
                if snapshot.openTabs.contains(where: { tab in
                    guard tab.isDirty, let tURL = tab.url else { return false }
                    return tURL.standardized.path == stdPath
                        || tURL.resolvingSymlinksInPath().standardized.path == resolvedPath
                }) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Search History & Navigation Helpers

    func loadSearchHistoryForCurrentProject() {
        guard hasWorkspaceOpen else {
            searchState.historyEntries = []
            return
        }
        searchState.historyEntries = WorkspaceSearchHistoryStore.load(
            for: rootURL,
            userDefaults: userDefaults
        )
    }

    func recordCurrentSearchInHistory() {
        guard hasWorkspaceOpen else { return }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = WorkspaceSearchHistoryEntry(
            query: searchQuery,
            replaceQuery: globalReplaceQuery,
            caseSensitive: searchCaseSensitive,
            wholeWord: searchWholeWord,
            useRegex: searchUseRegex,
            includeGlob: searchIncludeGlob,
            excludeGlob: searchExcludeGlob,
            respectGitIgnore: searchState.respectGitIgnore,
            includeHidden: searchState.includeHidden,
            includeExcluded: searchState.includeExcluded
        )
        searchState.historyEntries = WorkspaceSearchHistoryStore.record(
            entry,
            for: rootURL,
            userDefaults: userDefaults
        )
    }

    func applySearchHistoryEntry(_ entry: WorkspaceSearchHistoryEntry) {
        searchQuery = entry.query
        globalReplaceQuery = entry.replaceQuery
        searchCaseSensitive = entry.caseSensitive
        searchWholeWord = entry.wholeWord
        searchUseRegex = entry.useRegex
        searchIncludeGlob = entry.includeGlob
        searchExcludeGlob = entry.excludeGlob
        searchState.respectGitIgnore = entry.respectGitIgnore
        searchState.includeHidden = entry.includeHidden
        searchState.includeExcluded = entry.includeExcluded
        if !entry.replaceQuery.isEmpty {
            isGlobalReplaceExpanded = true
        }
        performGlobalSearch(debounceMs: 0)
    }

    func deleteSearchHistoryEntry(id: UUID) {
        guard hasWorkspaceOpen else { return }
        searchState.historyEntries = WorkspaceSearchHistoryStore.remove(
            id: id,
            for: rootURL,
            userDefaults: userDefaults
        )
    }

    func clearSearchHistory() {
        guard hasWorkspaceOpen else { return }
        WorkspaceSearchHistoryStore.clear(for: rootURL, userDefaults: userDefaults)
        searchState.historyEntries = []
    }

    func searchInFolder(_ folderURL: URL) {
        let std = folderURL.standardized
        searchState.searchScope = .folder(std)
        if let onEnsureSidebarModeAction {
            onEnsureSidebarModeAction(.search)
        } else {
            sidebarMode = .search
            isSidebarVisible = true
        }
        searchFocusNonce &+= 1
        if !searchQuery.isEmpty {
            performGlobalSearch(debounceMs: 0)
        }
    }

    func selectNextSearchResult() {
        guard !searchResults.isEmpty else { return }
        if let currentID = searchState.selectedMatchID,
           let idx = searchResults.firstIndex(where: { $0.id == currentID }) {
            let nextIdx = (idx + 1) % searchResults.count
            let target = searchResults[nextIdx]
            searchState.selectedMatchID = target.id
            openSearchMatch(target, inSideSplit: false)
        } else {
            let target = searchResults[0]
            searchState.selectedMatchID = target.id
            openSearchMatch(target, inSideSplit: false)
        }
    }

    func selectPreviousSearchResult() {
        guard !searchResults.isEmpty else { return }
        if let currentID = searchState.selectedMatchID,
           let idx = searchResults.firstIndex(where: { $0.id == currentID }) {
            let prevIdx = (idx - 1 + searchResults.count) % searchResults.count
            let target = searchResults[prevIdx]
            searchState.selectedMatchID = target.id
            openSearchMatch(target, inSideSplit: false)
        } else {
            let target = searchResults[searchResults.count - 1]
            searchState.selectedMatchID = target.id
            openSearchMatch(target, inSideSplit: false)
        }
    }

    func openSearchMatch(_ match: SearchMatch, inSideSplit: Bool) {
        searchState.selectedMatchID = match.id
        openFile(
            url: match.url,
            atLine: match.lineNumber,
            atColumn: match.column,
            recordHistory: true,
            targetPane: inSideSplit ? .secondary : nil
        )
    }

    func cancelGlobalSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        isSearching = false
        searchState.status = .cancelled
    }

    func openReplacePreview() {
        guard !searchState.isSearching,
              let completed = searchState.lastCompletedSearch,
              completed.rootPath == rootURL.standardized.path,
              completed.query == searchQuery,
              completed.options == currentSearchOptions else {
            statusMessage = L10n("search.replaceAll.staleResults")
            return
        }
        if let plan = buildReplacePreviewPlan(from: searchResults) {
            searchState.activeReplacePlan = plan
            searchState.isReplacePreviewVisible = true
        }
    }
}
