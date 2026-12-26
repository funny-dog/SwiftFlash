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

    // Regex matches are ordered and non-overlapping. Append once instead of shifting the tail for every edit.
    func buildUpdatedText() async -> (text: String, appliedCount: Int) {
        let source = originalText as NSString
        let output = NSMutableString(capacity: source.length)
        var offset = 0, applied = 0
        for item in matches where item.isSelected {
            let range = item.utf16Range
            guard !Task.isCancelled, range.location >= offset, range.length >= 0,
                  range.location <= source.length - range.length else { return (originalText, 0) }
            output.append(source.substring(with: NSRange(location: offset, length: range.location - offset)))
            output.append(item.replacementText)
            offset = NSMaxRange(range)
            applied += 1
        }
        output.append(source.substring(from: offset))
        return (output as String, applied)
    }

    enum DiskWrite {
        case ready(data: Data, hash: Data)
        case changed, unreadable, unsupported
    }

    func prepareWrite(_ text: String, to target: URL) async -> DiskWrite {
        guard WorkspaceState.isWithinEditableFileSizeLimit(target), let data = try? Data(contentsOf: target) else {
            return .unreadable
        }
        if let baselineDiskHash, WorkspaceState.sha256Digest(of: data) != baselineDiskHash { return .changed }
        guard !WorkspaceState.isLikelyBinaryData(data) else { return .unsupported }
        guard SafeTextFileIO.encodePreservingBOM(originalText, encoding: originalEncoding,
                                                  hadUTF8BOM: hadUTF8BOM) == data else { return .changed }
        guard let encoded = SafeTextFileIO.encodePreservingBOM(text, encoding: originalEncoding, hadUTF8BOM: hadUTF8BOM)
        else { return .unsupported }
        return .ready(data: encoded, hash: WorkspaceState.sha256Digest(of: encoded))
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
    let issues: [ReplaceFileOutcome]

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
    case skippedModifiedSinceSearch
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

    enum TextDecodeMode: Equatable, Sendable {
        /// Interactive / manual open: allows ISO-Latin-1 fallback after UTF-16 BOM and UTF-8.
        case allowLatin1Fallback
        /// Automated batch processing (search, replace, refactor): UTF-16 BOM or valid UTF-8 only.
        case strict
    }

    struct DecodedTextFile: Equatable, Sendable {
        let text: String
        let encoding: String.Encoding
        let hadUTF8BOM: Bool
    }

    /// Detects valid UTF-16 with BOM only when byte count is even, decodes cleanly, and lacks
    /// excessive NUL/control scalars (preventing binary/MP3 false negatives).
    static func detectValidUTF16WithBOM(_ data: Data) -> (text: String, encoding: String.Encoding)? {
        guard data.count >= 2, data.count % 2 == 0 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.index(after: data.startIndex)]
        let encoding: String.Encoding
        if b0 == 0xFF && b1 == 0xFE {
            encoding = .utf16LittleEndian
        } else if b0 == 0xFE && b1 == 0xFF {
            encoding = .utf16BigEndian
        } else {
            return nil
        }
        let payload = data.dropFirst(2)
        guard let decoded = String(data: payload, encoding: encoding) else { return nil }
        let sampleScalars = decoded.unicodeScalars.prefix(4096)
        var total = 0
        var suspicious = 0
        for scalar in sampleScalars {
            total += 1
            let v = scalar.value
            if v == 0 {
                return nil
            }
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D && v != 0x0C {
                suspicious += 1
            }
        }
        if total >= 8 && Double(suspicious) / Double(total) > 0.15 {
            return nil
        }
        return (decoded, encoding)
    }

    static func isLikelyBinaryData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if detectValidUTF16WithBOM(data) != nil {
            return false
        }
        return hasBinaryByteSignature(data)
    }

    private static func hasBinaryByteSignature<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8 {
        var sampleLen = 0
        var suspiciousControlCount = 0
        for byte in bytes.prefix(8192) {
            sampleLen += 1
            if byte == 0x00 {
                return true
            }
            if byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C && byte != 0x1B {
                suspiciousControlCount += 1
            }
        }
        return sampleLen >= 16 && Double(suspiciousControlCount) / Double(sampleLen) > 0.30
    }

    /// Unified text decoder handling UTF-16 BOM, UTF-8 BOM, binary probing, and explicit mode
    /// distinguishing interactive Latin-1 fallback from strict automated batch decoding.
    static func decode(_ data: Data, mode: TextDecodeMode) -> DecodedTextFile? {
        if data.isEmpty {
            return DecodedTextFile(text: "", encoding: .utf8, hadUTF8BOM: false)
        }
        if let utf16 = detectValidUTF16WithBOM(data) {
            return DecodedTextFile(text: utf16.text, encoding: utf16.encoding, hadUTF8BOM: false)
        }
        if data.starts(with: utf8BOM) {
            let body = data.dropFirst(utf8BOM.count)
            if !hasBinaryByteSignature(body), let utf8 = String(data: body, encoding: .utf8) {
                return DecodedTextFile(text: utf8, encoding: .utf8, hadUTF8BOM: true)
            }
            if mode == .strict {
                return nil
            }
        }
        guard !hasBinaryByteSignature(data) else { return nil }
        if let utf8 = String(data: data, encoding: .utf8) {
            return DecodedTextFile(text: utf8, encoding: .utf8, hadUTF8BOM: false)
        }
        if mode == .allowLatin1Fallback, let latin1 = String(data: data, encoding: .isoLatin1) {
            return DecodedTextFile(text: latin1, encoding: .isoLatin1, hadUTF8BOM: false)
        }
        return nil
    }

    static func decodeStrictPreservingBOM(_ data: Data) -> (text: String, encoding: String.Encoding, hadUTF8BOM: Bool)? {
        guard let decoded = decode(data, mode: .strict) else { return nil }
        return (decoded.text, decoded.encoding, decoded.hadUTF8BOM)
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
    enum BuildMatchesResult: Equatable, Sendable {
        case matched([ReplacePlanMatch])
        case diverged
    }

    private static func makePlanMatch(
        match: NSTextCheckingResult,
        in span: WorkspaceSearchEngine.LineUTF16Span,
        nsLine: NSString,
        regex: NSRegularExpression,
        template: String,
        preview: Bool
    ) -> ReplacePlanMatch {
        let lineRange = match.range
        let docRange = NSRange(location: span.lineStart + lineRange.location, length: lineRange.length)
        let replacementText = regex.replacementString(
            for: match,
            in: span.text,
            offset: 0,
            template: template
        )

        let originalLine: String
        let replacedLine: String
        if preview {
            // Bound per-match preview copies on minified lines. Edits use the full UTF-16 range.
            let sliceStart = max(0, lineRange.location - 160)
            let sliceEnd = min(nsLine.length, NSMaxRange(lineRange) + 160, sliceStart + 640)
            let previewSliceRange = NSRange(location: sliceStart, length: max(0, sliceEnd - sliceStart))
            originalLine = nsLine.substring(with: previewSliceRange)
            let relStart = lineRange.location - previewSliceRange.location
            if relStart >= 0 && relStart + lineRange.length <= previewSliceRange.length {
                let mutableLine = NSMutableString(string: originalLine)
                mutableLine.replaceCharacters(
                    in: NSRange(location: relStart, length: lineRange.length),
                    with: replacementText
                )
                replacedLine = mutableLine as String
            } else {
                replacedLine = replacementText
            }
        } else {
            originalLine = ""
            replacedLine = ""
        }

        return ReplacePlanMatch(
            utf16Range: docRange,
            lineNumber: span.lineNumber,
            column: lineRange.location + 1,
            originalLine: originalLine,
            replacedLine: replacedLine,
            replacementText: replacementText,
            isSelected: true
        )
    }

    /// Line-by-line match builder sharing exact line semantics with `WorkspaceSearchEngine.searchInText`.
    static func buildMatches(
        in content: String,
        query: String,
        replacement: String,
        options: WorkspaceSearchOptions,
        preview: Bool = true
    ) throws -> [ReplacePlanMatch] {
        let regex = try WorkspaceSearchEngine.buildRegex(query: query, options: options)
        let template = options.useRegex
            ? replacement
            : NSRegularExpression.escapedTemplate(for: replacement)

        var result: [ReplacePlanMatch] = []
        WorkspaceSearchEngine.enumerateLinesUTF16(in: content) { span, stop in
            if Task.isCancelled { stop = true; return }
            let nsLine = span.text as NSString
            let lineMatches = regex.matches(in: span.text, range: NSRange(location: 0, length: nsLine.length))
            guard !lineMatches.isEmpty else { return }
            for match in lineMatches {
                result.append(
                    makePlanMatch(
                        match: match,
                        in: span,
                        nsLine: nsLine,
                        regex: regex,
                        template: template,
                        preview: preview
                    )
                )
            }
        }
        return result
    }

    /// Recomputes line-by-line matches and strictly verifies them against the search results
    /// listed for this file. Returns `.diverged` whenever file content or match ranges have
    /// changed since search, instead of silently replacing unlisted or newly inserted matches.
    static func buildVerifiedMatches(
        in content: String,
        query: String,
        replacement: String,
        options: WorkspaceSearchOptions,
        listedMatches: [SearchMatch],
        isTruncated: Bool,
        requireExactSearchQueryMatch: Bool = true,
        preview: Bool = true
    ) throws -> BuildMatchesResult {
        guard !listedMatches.isEmpty else { return .diverged }
        var expectedByLine: [Int: SearchMatch] = [:]
        expectedByLine.reserveCapacity(listedMatches.count)
        for item in listedMatches {
            guard item.lineNumber > 0, expectedByLine[item.lineNumber] == nil else {
                return .diverged
            }
            expectedByLine[item.lineNumber] = item
        }

        let regex = try WorkspaceSearchEngine.buildRegex(query: query, options: options)
        let template = options.useRegex
            ? replacement
            : NSRegularExpression.escapedTemplate(for: replacement)

        var matchedExpectedLines = Set<Int>()
        matchedExpectedLines.reserveCapacity(expectedByLine.count)
        var result: [ReplacePlanMatch] = []
        var diverged = false

        WorkspaceSearchEngine.enumerateLinesUTF16(in: content) { span, stop in
            if Task.isCancelled {
                stop = true
                return
            }

            let expected = expectedByLine[span.lineNumber]
            if isTruncated && expected == nil {
                return
            }

            let nsLine = span.text as NSString
            let lineMatches = regex.matches(in: span.text, range: NSRange(location: 0, length: nsLine.length))

            guard let expectedMatch = expected else {
                if !lineMatches.isEmpty {
                    diverged = true
                    stop = true
                }
                return
            }

            matchedExpectedLines.insert(span.lineNumber)

            if let verification = expectedMatch.verification {
                let sameSearchSemantics = verification.matchesSearchSemantics(query: query, options: options)
                if requireExactSearchQueryMatch && !sameSearchSemantics {
                    diverged = true
                    stop = true
                    return
                }
                guard DocumentPolicy.identical(span.text, verification.rawLineText) else {
                    diverged = true
                    stop = true
                    return
                }
                if let expectedLineStart = verification.documentLineStart,
                   expectedLineStart != span.lineStart {
                    diverged = true
                    stop = true
                    return
                }
                if sameSearchSemantics {
                    let currentRanges = lineMatches.map(\.range)
                    guard currentRanges == verification.lineMatchRanges else {
                        diverged = true
                        stop = true
                        return
                    }
                } else {
                    guard !lineMatches.isEmpty else {
                        diverged = true
                        stop = true
                        return
                    }
                }
            } else {
                guard lineMatches.count == expectedMatch.matchCount, !lineMatches.isEmpty else {
                    diverged = true
                    stop = true
                    return
                }
            }

            for match in lineMatches {
                result.append(
                    makePlanMatch(
                        match: match,
                        in: span,
                        nsLine: nsLine,
                        regex: regex,
                        template: template,
                        preview: preview
                    )
                )
            }

            if isTruncated && matchedExpectedLines.count == expectedByLine.count {
                stop = true
            }
        }

        if Task.isCancelled {
            return .matched([])
        }
        if diverged || matchedExpectedLines.count != expectedByLine.count {
            return .diverged
        }
        return .matched(result)
    }
}

// MARK: - WorkspaceState Integration Helpers

extension WorkspaceState {
    func buildReplacePreviewPlan(
        from matches: [SearchMatch],
        query: String,
        replacement: String,
        preview: Bool = true,
        requireExactSearchQueryMatch: Bool = false
    ) async -> ReplacePreviewPlan? {
        guard !query.isEmpty, !matches.isEmpty else { return nil }
        let root = rootURL.standardized
        let options = currentSearchOptions
        let truncated = searchState.isResultTruncated
        var groups = Dictionary(grouping: matches, by: { $0.url.standardized })
        let totalFiles = groups.count
        var seen = Set<URL>()
        var files: [ReplacePlanFile] = []
        var issues: [ReplaceFileOutcome] = []
        var processed = 0
        enum WorkerPlanOutcome: Sendable {
            case ready(ReplacePlanFile)
            case diverged
            case unsupportedEncodingOrBinary
        }
        for match in matches {
            let url = match.url.standardized
            guard let group = groups.removeValue(forKey: url) else { continue }
            guard !Task.isCancelled, !isTornDown, rootURL.standardized == root else { return nil }
            defer {
                processed += 1
                searchState.replaceProgress = Double(processed) / Double(totalFiles)
            }
            func skip(_ kind: ReplaceFileOutcomeKind, _ key: String) {
                issues.append(ReplaceFileOutcome(relativePath: match.relativePath, kind: kind,
                                                 replacementsApplied: 0, reason: L10n(key)))
            }
            guard SafeTextFileIO.isInsideWorkspace(url, rootURL: root) else {
                skip(.skippedOutsideWorkspace, "search.replace.reason.outsideWorkspace")
                continue
            }
            guard seen.insert(url.resolvingSymlinksInPath()).inserted else { continue }
            let tab = editableTabIndex(for: url).map { openTabs[$0] }
            let buffer = tab?.content
            let encoding = tab?.encoding
            let bom = tab?.hadUTF8BOM
            let hash = tab?.savedDiskContentHash
            let dirty = tab?.isDirty == true
            let worker = Task.detached(priority: .userInitiated) { () throws -> WorkerPlanOutcome in
                guard Self.isWithinEditableFileSizeLimit(url) else { throw CocoaError(.fileReadUnknown) }
                let source: String
                let originalEncoding: String.Encoding
                let hadBOM: Bool
                let baseline: Data?
                if let buffer, let encoding, let bom {
                    source = buffer
                    originalEncoding = encoding
                    hadBOM = bom
                    baseline = hash
                } else {
                    let data = try Data(contentsOf: url)
                    guard let decoded = SafeTextFileIO.decodeStrictPreservingBOM(data) else {
                        return .unsupportedEncodingOrBinary
                    }
                    source = decoded.text
                    originalEncoding = decoded.encoding
                    hadBOM = decoded.hadUTF8BOM
                    baseline = Self.sha256Digest(of: data)
                }
                let verified = try ReplacePlanBuilder.buildVerifiedMatches(
                    in: source,
                    query: query,
                    replacement: replacement,
                    options: options,
                    listedMatches: group,
                    isTruncated: truncated,
                    requireExactSearchQueryMatch: requireExactSearchQueryMatch,
                    preview: preview
                )
                switch verified {
                case .diverged:
                    return .diverged
                case .matched(let edits):
                    return .ready(ReplacePlanFile(
                        id: UUID(),
                        url: url,
                        relativePath: match.relativePath,
                        originalText: source,
                        originalEncodingRaw: originalEncoding.rawValue,
                        hadUTF8BOM: hadBOM,
                        baselineDiskHash: baseline,
                        isDirtyOpenBuffer: dirty,
                        matches: edits
                    ))
                }
            }
            do {
                let outcome = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                switch outcome {
                case .ready(let file):
                    if !file.matches.isEmpty { files.append(file) }
                case .diverged:
                    skip(.skippedModifiedSinceSearch, "search.replace.reason.modifiedSinceSearch")
                case .unsupportedEncodingOrBinary:
                    skip(.skippedBinary, "search.replace.reason.encodingOrBinary")
                }
            } catch {
                skip(.failed, "search.replace.reason.unreadable")
            }
        }
        guard !Task.isCancelled, !isTornDown, rootURL.standardized == root else { return nil }
        return ReplacePreviewPlan(id: UUID(), rootURL: root, query: query, replacement: replacement,
                                  options: options, isTruncated: truncated, files: files, issues: issues)
    }

    private func applyReplacement(_ file: ReplacePlanFile, root: URL) async -> ReplaceFileOutcome {
        let url = file.url
        func outcome(_ kind: ReplaceFileOutcomeKind, _ key: String, _ count: Int = 0) -> ReplaceFileOutcome {
            ReplaceFileOutcome(relativePath: file.relativePath, kind: kind, replacementsApplied: count, reason: L10n(key))
        }
        let (text, count) = await file.buildUpdatedText()
        guard !Task.isCancelled, !isTornDown, rootURL.standardized == root else {
            return outcome(.skippedCancelled, "search.replace.reason.cancelled")
        }
        guard count > 0 else { return outcome(.failed, "search.replace.reason.modifiedAfterPreview") }
        guard SafeTextFileIO.isInsideWorkspace(url, rootURL: root) else {
            return outcome(.skippedOutsideWorkspace, "search.replace.reason.outsideWorkspace")
        }
        let target = url.resolvingSymlinksInPath()
        let before = FileDiskSnapshot.capture(at: target)
        guard before != nil else { return outcome(.skippedDeleted, "search.replace.reason.deleted") }
        let write = file.isDirtyOpenBuffer ? nil : await file.prepareWrite(text, to: target)

        // Recheck the live buffer and disk immediately before the non-suspending commit.
        guard !Task.isCancelled, !isTornDown, rootURL.standardized == root else {
            return outcome(.skippedCancelled, "search.replace.reason.cancelled")
        }
        guard target == url.resolvingSymlinksInPath(), SafeTextFileIO.isInsideWorkspace(url, rootURL: root) else {
            return outcome(.skippedOutsideWorkspace, "search.replace.reason.outsideWorkspace")
        }
        guard !hasUnsavedEditElsewhere(for: url) else {
            return outcome(.skippedDirtyElsewhere, "search.replace.reason.dirtyElsewhere")
        }
        let index = editableTabIndex(for: url)
        let tab = index.map { openTabs[$0] }
        guard (tab?.isDirty == true) == file.isDirtyOpenBuffer, tab?.hasExternalConflict != true,
              tab?.isDeletedOnDisk != true,
              tab.map({ DocumentPolicy.identical($0.content, file.originalText) && $0.encoding == file.originalEncoding
                  && $0.hadUTF8BOM == file.hadUTF8BOM }) ?? true else {
            return outcome(.skippedModifiedAfterPreview, "search.replace.reason.modifiedAfterPreview")
        }
        if file.isDirtyOpenBuffer, let index, let tab {
            if !DocumentPolicy.identical(file.originalText, text) { fileHistory?.capture(file.originalText, for: url) }
            if tab.id == focusedTabID, let replaceAll = onReplaceAllTextInActiveEditor {
                replaceAll(text)
            } else {
                _ = openTabs[index].updateBufferContent(text)
                openTabs[index].externalReloadRevision += 1
                for pane in [EditorPane.primary, .secondary] { handlers(for: pane)?.syncBufferExternally?(tab.id, text) }
                if isProductionDefaults {
                    LSPManager.shared.recordOwnerBufferContent(url: url, ownerID: tab.id, content: text)
                    LSPManager.shared.notifyDocumentChanged(url: url, language: tab.language, content: text, workspaceRoot: root)
                }
            }
            syncMarkdownPreviewIfOpen(forSourceURL: url, content: text)
            return outcome(.modified, "search.replace.reason.modifiedBuffer", count)
        }
        if case .unreadable = write { return outcome(.failed, "search.replace.reason.unreadable") }
        if case .unsupported = write { return outcome(.skippedEncoding, "search.replace.reason.encodingOrBinary") }
        guard case let .ready(data, hash) = write, FileDiskSnapshot.capture(at: target) == before else {
            if let index {
                openTabs[index].hasExternalConflict = true
                cancelAutoSave(for: openTabs[index].id)
            }
            return outcome(.skippedModifiedAfterPreview, "search.replace.reason.modifiedAfterPreview")
        }
        do {
            try SafeTextFileIO.writeDocument(data, to: target)
            if hash != file.baselineDiskHash { fileHistory?.capture(file.originalText, for: url) }
        } catch {
            return ReplaceFileOutcome(relativePath: file.relativePath, kind: .failed,
                                      replacementsApplied: 0, reason: error.localizedDescription)
        }
        if let index, let tab {
            openTabs[index].replaceBufferAndMarkSaved(text, diskSnapshot: FileDiskSnapshot.capture(at: url), diskContentHash: hash)
            openTabs[index].externalReloadRevision += 1
            for pane in [EditorPane.primary, .secondary] { handlers(for: pane)?.syncBufferExternally?(tab.id, text) }
            if isProductionDefaults {
                LSPManager.shared.recordOwnerBufferContent(url: url, ownerID: tab.id, content: text)
                LSPManager.shared.notifyDocumentSaved(url: url, language: tab.language, content: text, workspaceRoot: root)
            }
        }
        syncMarkdownPreviewIfOpen(forSourceURL: url, content: text)
        return outcome(.modified, "search.replace.reason.saved", count)
    }

    func executeReplacePlan(_ plan: ReplacePreviewPlan) async -> ReplaceExecutionReport {
        var outcomes = plan.issues
        var modifiedURLs: [URL] = []
        let files = plan.files.filter { $0.selectedMatchCount > 0 }
        searchState.replaceProgress = 0
        for (index, file) in files.enumerated() {
            if Task.isCancelled || isTornDown || rootURL.standardized != plan.rootURL {
                outcomes.append(ReplaceFileOutcome(relativePath: file.relativePath, kind: .skippedCancelled,
                                                    replacementsApplied: 0, reason: L10n("search.replace.reason.cancelled")))
                continue
            }
            let result = await applyReplacement(file, root: plan.rootURL)
            outcomes.append(result)
            if result.kind == .modified { modifiedURLs.append(file.url) }
            searchState.replaceProgress = Double(index + 1) / Double(files.count)
        }
        let filesModified = modifiedURLs.count
        let filesFailed = outcomes.filter { $0.kind == .failed }.count
        let filesSkipped = outcomes.count - filesModified - filesFailed
        let totalReplacements = outcomes.reduce(0) { $0 + $1.replacementsApplied }
        let cancelled = outcomes.contains { $0.kind == .skippedCancelled }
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
        guard !isTornDown, rootURL.standardized == plan.rootURL else { return report }
        if filesModified > 0 {
            refreshGitMetadata()
            performGlobalSearch(debounceMs: 0)
            syncFindStateAfterTabOrFocusChange()
        }
        if cancelled {
            statusMessage = L10n("search.replace.reason.cancelled") + " · " +
                L10n("search.replacedSummaryWithIssuesFormat", totalReplacements, filesModified, filesSkipped + filesFailed)
        } else if plan.isTruncated {
            statusMessage = L10n(
                "search.replace.summaryTruncatedFormat",
                totalReplacements,
                filesModified,
                filesSkipped,
                filesFailed
            )
        } else if filesSkipped > 0 || filesFailed > 0 {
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
        let matchLen = (match.previewMatchRange?.length ?? 0) > 0 ? match.previewMatchRange?.length : nil
        openFile(
            url: match.url,
            atLine: match.lineNumber,
            atColumn: match.column,
            matchLength: matchLen,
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

    enum ReplaceAction: Equatable {
        case preview, all, file(URL)
    }

    func startReplace(_ action: ReplaceAction) {
        guard searchState.replaceTask == nil, !searchState.isReplacePreviewVisible else { return }
        guard !isSearching, let completed = searchState.lastCompletedSearch,
              completed.rootPath == rootURL.standardized.path,
              DocumentPolicy.identical(completed.query, searchQuery),
              completed.options == currentSearchOptions else {
            statusMessage = L10n("search.replaceAll.staleResults")
            return
        }
        let generation = searchGeneration
        let replacement = globalReplaceQuery
        let matches: [SearchMatch]
        if case .file(let url) = action {
            matches = searchResults.filter { $0.url.standardized == url.standardized }
        } else {
            matches = searchResults
        }
        searchState.replaceProgress = 0
        searchState.replaceTask = Task {
            defer { searchState.replaceTask = nil }
            guard let plan = await buildReplacePreviewPlan(
                from: matches,
                query: completed.query,
                replacement: replacement,
                preview: action == .preview,
                requireExactSearchQueryMatch: true
            ) else { return }
            guard generation == searchGeneration, completed.options == currentSearchOptions,
                  DocumentPolicy.identical(completed.query, searchQuery),
                  DocumentPolicy.identical(replacement, globalReplaceQuery) else {
                statusMessage = L10n("search.replaceAll.staleResults")
                return
            }
            guard !plan.files.isEmpty else {
                statusMessage = plan.issues.first?.reason ?? L10n("search.replaceAll.staleResults")
                if action != .preview, !plan.issues.isEmpty, plan.rootURL == rootURL.standardized {
                    let filesFailed = plan.issues.filter { $0.kind == .failed }.count
                    let filesSkipped = plan.issues.count - filesFailed
                    searchState.lastReplaceReport = ReplaceExecutionReport(
                        filesModified: 0,
                        replacementsApplied: 0,
                        filesSkipped: filesSkipped,
                        filesFailed: filesFailed,
                        wasCancelled: false,
                        wasTruncatedPlan: plan.isTruncated,
                        outcomes: plan.issues,
                        modifiedURLs: []
                    )
                }
                return
            }
            switch action {
            case .preview:
                searchState.activeReplacePlan = plan
                searchState.isReplacePreviewVisible = true
                return
            case .all:
                let alert = NSAlert()
                alert.messageText = L10n("search.replaceAll.confirmTitleFormat", plan.totalMatchCount, plan.totalFileCount)
                let message = L10n("search.replaceAll.confirmMessageFormat", plan.query, plan.replacement)
                alert.informativeText = plan.isTruncated ? message + "\n\n" + L10n("search.replaceAll.confirmTruncatedNote") : message
                alert.alertStyle = .warning
                alert.addButton(withTitle: L10n("find.replaceAllButton"))
                alert.addButton(withTitle: L10n("common.cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            case .file: break
            }
            let report = await executeReplacePlan(plan)
            if plan.rootURL == rootURL.standardized { searchState.lastReplaceReport = report }
        }
    }
}

// MARK: - Pinned Search Results & Copy All Matching Lines

struct PinnedSearchResultSession: Identifiable, Equatable, Sendable {
    let id: UUID
    let key: String
    let title: String
    let rootPath: String
    let query: String
    let options: WorkspaceSearchOptions
    let scopeDisplayName: String
    let isTruncated: Bool
    let matches: [SearchMatch]
    let groupedResults: [SearchResultFileGroup]
    let totalOccurrenceCount: Int
    let createdAt: Date
    var lastValidationWarning: String? = nil
    var lastValidationMatchID: UUID? = nil
}

enum PinnedSearchValidationResult: Equatable, Sendable {
    case valid(column: Int, matchLength: Int?)
    case movedOrModified(reason: String, fallbackLine: Int)
    case fileMissing(reason: String)
    case unreadable(reason: String)
}

enum WorkspaceSearchCopyHelper {
    /// Extracts the exact raw full line at `lineNumber` (1-based) from `text` without trimming or truncation.
    static func lineText(at lineNumber: Int, in text: String) -> String? {
        guard lineNumber > 0 else { return nil }
        var found: String?
        WorkspaceSearchEngine.enumerateLinesUTF16(in: text) { span, stop in
            if span.lineNumber == lineNumber {
                found = span.text
                stop = true
            }
        }
        return found
    }

    /// Resolves the full unmodified line text for a `SearchMatch`.
    /// Prefers `verification.rawLineText`, then live open buffer / disk file, never using cropped UI preview text.
    static func resolveFullLineText(
        for match: SearchMatch,
        openBuffers: [String: String]
    ) -> String? {
        if let raw = match.verification?.rawLineText {
            return raw
        }
        let stdPath = match.url.standardized.path
        if let buffer = openBuffers[stdPath] {
            return lineText(at: match.lineNumber, in: buffer)
        }
        let target = match.url.resolvingSymlinksInPath()
        if FileManager.default.fileExists(atPath: target.path),
           WorkspaceState.isWithinEditableFileSizeLimit(target),
           let data = try? Data(contentsOf: target),
           let decoded = SafeTextFileIO.decode(data, mode: .allowLatin1Fallback) {
            return lineText(at: match.lineNumber, in: decoded.text)
        }
        return nil
    }

    /// Returns unique full matching lines ordered by file path and line number.
    /// Multiple hits on the same `(file, lineNumber)` are deduplicated to one line.
    static func orderedUniqueFullLines(
        from matches: [SearchMatch],
        openBuffers: [String: String] = [:]
    ) -> [String] {
        guard !matches.isEmpty else { return [] }
        let sorted = matches.sorted { lhs, rhs in
            if lhs.relativePath != rhs.relativePath {
                return lhs.relativePath < rhs.relativePath
            }
            let lhsPath = lhs.url.standardized.path
            let rhsPath = rhs.url.standardized.path
            if lhsPath != rhsPath {
                return lhsPath < rhsPath
            }
            if lhs.lineNumber != rhs.lineNumber {
                return lhs.lineNumber < rhs.lineNumber
            }
            return lhs.column < rhs.column
        }
        var seen = Set<String>()
        var lines: [String] = []
        lines.reserveCapacity(sorted.count)
        for match in sorted {
            let dedupeKey = "\(match.url.standardized.path)#\(match.lineNumber)"
            guard seen.insert(dedupeKey).inserted else { continue }
            if let full = resolveFullLineText(for: match, openBuffers: openBuffers) {
                lines.append(full)
            }
        }
        return lines
    }

    static func formattedMatchingLines(
        from matches: [SearchMatch],
        openBuffers: [String: String] = [:]
    ) -> String {
        orderedUniqueFullLines(from: matches, openBuffers: openBuffers).joined(separator: "\n")
    }
}

enum PinnedSearchValidator {
    @MainActor
    static func validate(
        match: SearchMatch,
        in currentContent: String,
        query: String,
        options: WorkspaceSearchOptions
    ) -> PinnedSearchValidationResult {
        var targetLineText: String? = nil
        var lineCount = 0
        WorkspaceSearchEngine.enumerateLinesUTF16(in: currentContent) { span, stop in
            lineCount = span.lineNumber
            if span.lineNumber == match.lineNumber {
                targetLineText = span.text
                stop = true
            }
        }
        guard let currentLine = targetLineText else {
            return .movedOrModified(
                reason: L10n("search.pinned.lineMissing", match.lineNumber),
                fallbackLine: max(1, lineCount)
            )
        }
        let regex = try? WorkspaceSearchEngine.buildRegex(query: query, options: options)
        let currentRanges: [NSRange] = regex.map {
            $0.matches(in: currentLine, range: NSRange(location: 0, length: (currentLine as NSString).length)).map(\.range)
        } ?? []

        if let verification = match.verification {
            guard DocumentPolicy.identical(currentLine, verification.rawLineText) else {
                return .movedOrModified(
                    reason: L10n("search.pinned.fileChanged", match.url.lastPathComponent),
                    fallbackLine: match.lineNumber
                )
            }
            if regex != nil {
                if !currentRanges.isEmpty {
                    let first = currentRanges[0]
                    return .valid(column: first.location + 1, matchLength: first.length > 0 ? first.length : nil)
                }
                return .movedOrModified(
                    reason: L10n("search.pinned.fileChanged", match.url.lastPathComponent),
                    fallbackLine: match.lineNumber
                )
            }
            let len = (match.previewMatchRange?.length ?? 0) > 0 ? match.previewMatchRange?.length : nil
            return .valid(column: match.column, matchLength: len)
        }

        if let first = currentRanges.first {
            return .valid(column: first.location + 1, matchLength: first.length > 0 ? first.length : nil)
        }
        return .movedOrModified(
            reason: L10n("search.pinned.fileChanged", match.url.lastPathComponent),
            fallbackLine: match.lineNumber
        )
    }
}

extension WorkspaceState {
    private func searchScopeDisplayName(for scope: WorkspaceSearchScope) -> String {
        switch scope {
        case .workspace:
            return L10n("search.scope.workspace")
        case .openFiles:
            return L10n("search.scope.openFiles")
        case .folder(let url):
            return url.lastPathComponent
        }
    }

    @discardableResult
    func pinCurrentSearchResults() -> PinnedSearchResultSession? {
        guard !isSearching, !searchResults.isEmpty else { return nil }
        let completed = searchState.lastCompletedSearch
        let query = completed?.query ?? searchQuery
        guard !query.isEmpty else { return nil }
        let options = completed?.options ?? currentSearchOptions
        let isTruncated = completed?.isTruncated ?? searchState.isResultTruncated
        let rootPath = completed?.rootPath ?? rootURL.standardized.path
        let matchesSnapshot = searchResults
        let groupsSnapshot = searchState.groupedResults
        let totalOccurrences = searchState.totalOccurrenceCount
        let id = UUID()
        let key = EditorTab.pinnedSearchKeyPrefix + id.uuidString
        let shortQuery = query.count > 24 ? String(query.prefix(24)) + "…" : query
        let title = L10n("search.pinned.tabTitleFormat", shortQuery)
        let session = PinnedSearchResultSession(
            id: id,
            key: key,
            title: title,
            rootPath: rootPath,
            query: query,
            options: options,
            scopeDisplayName: searchScopeDisplayName(for: options.scope),
            isTruncated: isTruncated,
            matches: matchesSnapshot,
            groupedResults: groupsSnapshot,
            totalOccurrenceCount: totalOccurrences,
            createdAt: Date()
        )
        searchState.pinnedSessionsByKey[key] = session

        let targetPane: EditorPane = (isSplitEditorActive && focusedEditorPane == .secondary) ? .secondary : .primary
        let leavingTabID = focusedTabID
        let tab = EditorTab(
            id: UUID(),
            url: nil,
            virtualKey: key,
            title: title,
            content: "",
            savedContent: "",
            language: .plainText
        )
        autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: tab.id)
        openTabs.append(tab)
        if targetPane == .secondary {
            secondaryTabID = tab.id
            focusedEditorPane = .secondary
        } else {
            activeTabID = tab.id
            focusedEditorPane = .primary
        }
        syncFindStateAfterTabOrFocusChange()
        statusMessage = L10n("search.pinned.createdFormat", matchesSnapshot.count)
        return session
    }

    private func openBuffersMap() -> [String: String] {
        var map: [String: String] = [:]
        for tab in openTabs where tab.virtualKey == nil {
            if let path = tab.url?.standardized.path {
                map[path] = tab.content
            }
        }
        return map
    }

    @discardableResult
    func copyAllMatchingLines(from matches: [SearchMatch]) -> Int {
        let lines = WorkspaceSearchCopyHelper.orderedUniqueFullLines(
            from: matches,
            openBuffers: openBuffersMap()
        )
        guard !lines.isEmpty else {
            statusMessage = L10n("search.copyAllLines.empty")
            return 0
        }
        let payload = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
        statusMessage = L10n("search.copyAllLines.copiedFormat", lines.count)
        return lines.count
    }

    @discardableResult
    func copyAllMatchingLinesFromCurrentSearch() -> Int {
        copyAllMatchingLines(from: searchResults)
    }

    @discardableResult
    func copyAllMatchingLinesFromPinnedSession(key: String) -> Int {
        guard let session = searchState.pinnedSessionsByKey[key] else { return 0 }
        return copyAllMatchingLines(from: session.matches)
    }

    func copyFullSearchMatchLine(_ match: SearchMatch) {
        guard let line = WorkspaceSearchCopyHelper.resolveFullLineText(
            for: match,
            openBuffers: openBuffersMap()
        ) else {
            statusMessage = L10n("search.copyAllLines.empty")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(line, forType: .string)
        statusMessage = L10n("search.copyAllLines.copiedFormat", 1)
    }

    @discardableResult
    func openPinnedSearchMatch(
        _ match: SearchMatch,
        inSessionKey key: String,
        inSideSplit: Bool
    ) -> PinnedSearchValidationResult {
        guard var session = searchState.pinnedSessionsByKey[key] else {
            return .fileMissing(reason: L10n("search.pinned.fileDeleted"))
        }

        let currentContent: String
        if let tabIdx = editableTabIndex(for: match.url) {
            currentContent = openTabs[tabIdx].content
        } else {
            let target = match.url.resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: match.url.standardized.path)
                    || FileManager.default.fileExists(atPath: target.path) else {
                let reason = L10n("search.pinned.fileDeleted")
                session.lastValidationWarning = reason
                session.lastValidationMatchID = match.id
                searchState.pinnedSessionsByKey[key] = session
                statusMessage = reason
                return .fileMissing(reason: reason)
            }
            guard Self.isWithinEditableFileSizeLimit(target),
                  let data = try? Data(contentsOf: target),
                  let decoded = SafeTextFileIO.decode(data, mode: .allowLatin1Fallback) else {
                let reason = L10n("search.pinned.fileUnreadable")
                session.lastValidationWarning = reason
                session.lastValidationMatchID = match.id
                searchState.pinnedSessionsByKey[key] = session
                statusMessage = reason
                return .unreadable(reason: reason)
            }
            currentContent = decoded.text
        }

        let validation = PinnedSearchValidator.validate(
            match: match,
            in: currentContent,
            query: session.query,
            options: session.options
        )
        switch validation {
        case .valid(let column, let matchLength):
            session.lastValidationWarning = nil
            session.lastValidationMatchID = nil
            searchState.pinnedSessionsByKey[key] = session
            openFile(
                url: match.url,
                atLine: match.lineNumber,
                atColumn: column,
                matchLength: matchLength,
                recordHistory: true,
                targetPane: inSideSplit ? .secondary : nil
            )
        case .movedOrModified(let reason, let fallbackLine):
            session.lastValidationWarning = reason
            session.lastValidationMatchID = match.id
            searchState.pinnedSessionsByKey[key] = session
            statusMessage = reason
            openFile(
                url: match.url,
                atLine: fallbackLine,
                atColumn: 1,
                matchLength: nil,
                recordHistory: true,
                targetPane: inSideSplit ? .secondary : nil
            )
        case .fileMissing(let reason), .unreadable(let reason):
            session.lastValidationWarning = reason
            session.lastValidationMatchID = match.id
            searchState.pinnedSessionsByKey[key] = session
            statusMessage = reason
        }
        return validation
    }

    func rerunPinnedSearchInSidebar(key: String) {
        guard let session = searchState.pinnedSessionsByKey[key] else { return }
        searchState.searchQuery = session.query
        searchState.searchCaseSensitive = session.options.caseSensitive
        searchState.searchWholeWord = session.options.wholeWord
        searchState.searchUseRegex = session.options.useRegex
        searchState.searchIncludeGlob = session.options.includeGlob
        searchState.searchExcludeGlob = session.options.excludeGlob
        searchState.respectGitIgnore = session.options.respectGitIgnore
        searchState.includeHidden = session.options.includeHidden
        searchState.includeExcluded = session.options.includeExcluded
        searchState.searchScope = session.options.scope
        onEnsureSidebarModeAction?(.search)
        performGlobalSearch(debounceMs: 0)
    }
}
