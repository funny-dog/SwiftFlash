import AppKit
import Foundation
import Observation

// MARK: - B6: Error Classification & Sensitive Token Redaction

enum GitErrorCategory: Equatable, Sendable {
    case authFailed
    case networkFailed
    case nonFastForward
    case workspaceConflict
    case noUpstream
    case unmergedBranch
    case checkedOutInWorktree
    case timeout
    case other
}

enum GitErrorDiagnostics {
    private static let secretPatterns: [NSRegularExpression] = [
        // Basic auth credentials inside URLs: https://user:pass@host
        try! NSRegularExpression(pattern: #"(https?://)([^/\s:@]+):([^/\s@]+)@"#, options: [.caseInsensitive]),
        // GitHub / GitLab / common bearer tokens
        try! NSRegularExpression(pattern: #"\b(gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9\-_]{16,}|sk-[A-Za-z0-9\-_]{16,})\b"#),
        // Authorization headers
        try! NSRegularExpression(pattern: #"(Authorization:\s*(?:Bearer|Basic|token)\s+)\S+"#, options: [.caseInsensitive]),
        // Generic password/token key=value
        try! NSRegularExpression(pattern: #"((?:password|token|secret|api_key)\s*[=:]\s*)[^\s,;\"']+"#, options: [.caseInsensitive])
    ]

    static func redactSensitiveTokens(_ text: String) -> String {
        var output = text
        for (idx, regex) in secretPatterns.enumerated() {
            let ns = output as NSString
            let range = NSRange(location: 0, length: ns.length)
            switch idx {
            case 0:
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "$1***:***@")
            case 1:
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "[REDACTED]")
            case 2, 3:
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "$1[REDACTED]")
            default:
                break
            }
        }
        return output
    }

    static func classify(_ stderr: String, timedOut: Bool = false) -> (category: GitErrorCategory, message: String) {
        let sanitized = redactSensitiveTokens(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        let lower = sanitized.lowercased()
        if timedOut {
            return (.timeout, sanitized)
        }
        if lower.contains("authentication failed")
            || lower.contains("could not read username")
            || lower.contains("invalid username or password")
            || lower.contains("permission denied (publickey")
            || lower.contains("terminal prompts disabled") {
            return (.authFailed, sanitized)
        }
        if lower.contains("could not resolve host")
            || lower.contains("failed to connect")
            || lower.contains("network is unreachable")
            || lower.contains("connection refused")
            || lower.contains("unable to access") {
            return (.networkFailed, sanitized)
        }
        if lower.contains("non-fast-forward")
            || lower.contains("fetch first")
            || lower.contains("updates were rejected") {
            return (.nonFastForward, sanitized)
        }
        if lower.contains("no upstream branch")
            || lower.contains("has no upstream")
            || lower.contains("no tracking information") {
            return (.noUpstream, sanitized)
        }
        if lower.contains("not fully merged") {
            return (.unmergedBranch, sanitized)
        }
        if lower.contains("checked out at") || lower.contains("used by worktree") {
            return (.checkedOutInWorktree, sanitized)
        }
        if lower.contains("would be overwritten")
            || lower.contains("merge conflict")
            || lower.contains("conflict (content)")
            || lower.contains("your local changes") {
            return (.workspaceConflict, sanitized)
        }
        return (.other, sanitized)
    }

    @MainActor
    static func friendlyMessage(category: GitErrorCategory, detail: String, fallbackKey: String) -> String {
        switch category {
        case .authFailed:
            return L10n("git.error.authFailed") + (detail.isEmpty ? "" : " — \(detail)")
        case .networkFailed:
            return L10n("git.error.networkFailed") + (detail.isEmpty ? "" : " — \(detail)")
        case .nonFastForward:
            return L10n("git.error.nonFastForward")
        case .workspaceConflict:
            return L10n("git.error.workspaceConflict") + (detail.isEmpty ? "" : " — \(detail)")
        case .noUpstream:
            return L10n("git.error.noUpstream")
        case .unmergedBranch:
            return L10n("git.error.unmergedBranch")
        case .checkedOutInWorktree:
            return L10n("git.error.checkedOutInWorktree") + (detail.isEmpty ? "" : " — \(detail)")
        case .timeout:
            return L10n("status.gitTimedOutFormat", "git")
        case .other:
            return detail.isEmpty ? L10n(fallbackKey) : detail
        }
    }

    @MainActor
    static func friendlyMessage(for result: ProcessRunResult, fallbackKey: String) -> String {
        let raw = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let classified = classify(raw.isEmpty ? result.stdout : raw, timedOut: result.timedOut)
        return friendlyMessage(category: classified.category, detail: classified.message, fallbackKey: fallbackKey)
    }
}

// MARK: - B2: Git Stash Model

struct GitStashItem: Identifiable, Equatable, Sendable {
    var id: String { hash }
    let refName: String // e.g. "stash@{0}"
    let hash: String    // full commit OID for identity verification
    let subject: String
    let relativeDate: String
}

// MARK: - B3: Commit File Change Model

struct GitCommitFileChange: Identifiable, Equatable, Sendable {
    var id: String { "\(status):\(path)" }
    let status: String // A, M, D, R, C
    let path: String
    let oldPath: String?
}

// MARK: - B4: Side-by-Side Diff View Models

enum GitDiffDisplayMode: String, CaseIterable, Sendable {
    case unified
    case sideBySide
}

enum GitDiffLineKind: Equatable, Sendable {
    case context
    case added
    case deleted
    case empty
    case header
}

enum GitDiffLoadState: Equatable, Sendable {
    case loading
    case ready
    case timedOut(message: String)
    case failed(message: String, detail: String?, category: GitErrorCategory)
}

enum GitDiffFetchOutcome: Equatable, Sendable {
    case diff(String, isTruncated: Bool)
    case noDiff
    case timedOut(detail: String)
    case error(exitCode: Int32, category: GitErrorCategory, sanitizedDetail: String)

    var diffText: String {
        if case .diff(let text, _) = self { return text }
        return ""
    }

    var isTruncated: Bool {
        if case .diff(_, let truncated) = self { return truncated }
        return false
    }

    @MainActor
    func localizedErrorMessage(fallbackKey: String = "git.diff.failed") -> String {
        switch self {
        case .diff, .noDiff:
            return ""
        case .timedOut(let detail):
            return GitErrorDiagnostics.friendlyMessage(category: .timeout, detail: detail, fallbackKey: fallbackKey)
        case .error(_, let category, let detail):
            return GitErrorDiagnostics.friendlyMessage(category: category, detail: detail, fallbackKey: fallbackKey)
        }
    }
}

struct GitDiffFileSection: Identifiable, Equatable, Sendable {
    let id: Int
    let oldPath: String?
    let newPath: String?
    let isBinary: Bool
    let isNewFile: Bool
    let isDeleted: Bool
    let isRenamed: Bool
    let startRowIndex: Int
    let endRowIndex: Int
    let hunkRowIndices: [Int]

    var displayPath: String? {
        if let newPath, !newPath.isEmpty { return newPath }
        if let oldPath, !oldPath.isEmpty { return oldPath }
        return nil
    }

    /// Relative path safe to open in the current working tree (nil when deleted).
    var navigablePath: String? {
        guard !isDeleted else { return nil }
        guard let newPath, !newPath.isEmpty else { return nil }
        return newPath
    }
}

struct GitSideBySideRow: Identifiable, Equatable, Sendable {
    let id: Int
    let oldLineNumber: Int?
    let oldText: String
    let oldKind: GitDiffLineKind
    let newLineNumber: Int?
    let newText: String
    let newKind: GitDiffLineKind
    var fileSectionIndex: Int? = nil
    var filePath: String? = nil
}

struct GitParsedDiffDocument: Equatable, Sendable {
    let rawUnifiedDiff: String
    let rows: [GitSideBySideRow]
    let hunkRowIndices: [Int]
    let isBinary: Bool
    let isRenamed: Bool
    let isTruncatedForPerformance: Bool
    let relativePath: String?
    var fileSections: [GitDiffFileSection] = []

    var hasBinaryFiles: Bool {
        isBinary || fileSections.contains(where: \.isBinary)
    }

    var binaryFileSections: [GitDiffFileSection] {
        fileSections.filter(\.isBinary)
    }

    func fileSection(for row: GitSideBySideRow) -> GitDiffFileSection? {
        if let idx = row.fileSectionIndex, fileSections.indices.contains(idx) {
            return fileSections[idx]
        }
        if let path = row.filePath {
            return fileSections.first { $0.newPath == path || $0.oldPath == path }
        }
        return fileSections.count == 1 ? fileSections[0] : nil
    }

    func fileSection(forHunkIndex hunkIndex: Int) -> GitDiffFileSection? {
        guard hunkRowIndices.indices.contains(hunkIndex) else { return nil }
        let rowIndex = hunkRowIndices[hunkIndex]
        guard rows.indices.contains(rowIndex) else { return nil }
        return fileSection(for: rows[rowIndex])
    }
}

struct ExternalConflictDiffContext: Equatable, Sendable {
    let tabID: UUID
    let fileURL: URL
    let diskLabel: String
    let localLabel: String
    let diskSnapshot: FileDiskSnapshot?
    let diskContentHash: Data?
    let diskEncodingRaw: UInt?
    let diskEncodingName: String?
    let diskHadUTF8BOM: Bool?
    let diskLineEndingLabel: String?
    let localContentVersion: UInt64
    let localContentHash: Data
    let localEncodingRaw: UInt
    let localEncodingName: String
    let localHadUTF8BOM: Bool
    let localLineEndingLabel: String
    let diskIssueMessage: String?
    let returnLine: Int
    let returnColumn: Int
    var isStale: Bool = false
    var staleReason: String? = nil
    var isResolved: Bool = false
    var resolvedMessage: String? = nil

    var metadataDiffers: Bool {
        guard diskIssueMessage == nil else { return false }
        return diskEncodingRaw != localEncodingRaw
            || diskHadUTF8BOM != localHadUTF8BOM
            || diskLineEndingLabel != localLineEndingLabel
    }
}

struct GitDiffSessionContext: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case uncommittedAll
        case uncommittedFile(relativePath: String, isUntracked: Bool)
        case commit(hash: String, shortHash: String, filePath: String?)
        case stash(refName: String, hash: String)
    }

    let key: String
    let title: String
    enum Origin: Equatable, Sendable {
        case git(Source)
        case files(URL, URL)
        case externalConflict(ExternalConflictDiffContext)
    }

    var origin: Origin
    var displayMode: GitDiffDisplayMode = .unified
    var ignoreWhitespace: Bool = false
    var parsed: GitParsedDiffDocument
    var currentHunkIndex: Int = 0
    var loadState: GitDiffLoadState = .ready
    var mappableHistoricalPaths: Set<String>? = nil
}

// MARK: - B5: Merge Conflict Models & Parser

enum MergeConflictResolution: String, Sendable {
    case keepCurrent
    case keepIncoming
    case keepBoth
}

struct GitMergeConflictBlock: Identifiable, Equatable, Sendable {
    var id: String { "\(startLine)-\(separatorLine)-\(endLine)" }
    let startLine: Int       // 0-based index of <<<<<<<
    let baseLine: Int?       // 0-based index of ||||||| (diff3)
    let separatorLine: Int   // 0-based index of =======
    let endLine: Int         // 0-based index of >>>>>>>
    let currentLabel: String
    let incomingLabel: String
    let currentLines: [String]
    let baseLines: [String]
    let incomingLines: [String]
    let rawBlockText: String
}

struct GitMergeConflictParseResult: Equatable, Sendable {
    let blocks: [GitMergeConflictBlock]
    let hasMalformedMarkers: Bool
}

enum MergeConflictResolveOutcome: Equatable, Sendable {
    case resolved(String)
    case stale
    case malformed
}

enum GitMergeConflictParser {
    private struct ParsedLine {
        let text: String
        let ending: String // "\r\n", "\n", or ""
        var raw: String { text + ending }
    }

    private static func splitLines(_ content: String) -> [ParsedLine] {
        guard !content.isEmpty else { return [] }
        let utf8 = content.utf8
        var lines: [ParsedLine] = []
        var lineStart = utf8.startIndex
        var idx = lineStart

        while idx < utf8.endIndex {
            let byte = utf8[idx]
            if byte == 0x0A { // \n
                let text = String(content[lineStart..<idx])
                let next = utf8.index(after: idx)
                lines.append(ParsedLine(text: text, ending: "\n"))
                lineStart = next
                idx = next
            } else if byte == 0x0D { // \r
                let next = utf8.index(after: idx)
                if next < utf8.endIndex && utf8[next] == 0x0A { // \r\n
                    let text = String(content[lineStart..<idx])
                    let after = utf8.index(after: next)
                    lines.append(ParsedLine(text: text, ending: "\r\n"))
                    lineStart = after
                    idx = after
                } else {
                    idx = next
                }
            } else {
                idx = utf8.index(after: idx)
            }
        }

        if lineStart < utf8.endIndex {
            let text = String(content[lineStart..<utf8.endIndex])
            lines.append(ParsedLine(text: text, ending: ""))
        }
        return lines
    }

    private static func isSeparatorLine(_ text: String) -> Bool {
        text.hasPrefix("=======") && text.trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == "=" })
    }

    private static func linesIdentical(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where !DocumentPolicy.identical(a, b) {
            return false
        }
        return true
    }

    static func parse(in content: String) -> GitMergeConflictParseResult {
        guard content.contains("<<<<<<<") || content.contains(">>>>>>>") else {
            return GitMergeConflictParseResult(blocks: [], hasMalformedMarkers: false)
        }
        let lines = splitLines(content)
        var blocks: [GitMergeConflictBlock] = []
        var malformed = false
        var i = 0

        while i < lines.count {
            let line = lines[i].text
            if line.hasPrefix("<<<<<<<") {
                let start = i
                let currentLabel = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                var baseIdx: Int? = nil
                var sepIdx: Int? = nil
                var endIdx: Int? = nil
                var j = i + 1
                while j < lines.count {
                    let inner = lines[j].text
                    if inner.hasPrefix("<<<<<<<") {
                        // Nested or unclosed start marker
                        malformed = true
                        break
                    } else if inner.hasPrefix("|||||||") {
                        if sepIdx != nil || baseIdx != nil {
                            malformed = true
                            break
                        }
                        baseIdx = j
                    } else if isSeparatorLine(inner) {
                        if sepIdx != nil {
                            malformed = true
                            break
                        }
                        sepIdx = j
                    } else if inner.hasPrefix(">>>>>>>") {
                        if sepIdx != nil {
                            endIdx = j
                        } else {
                            malformed = true
                        }
                        break
                    }
                    j += 1
                }
                if let sep = sepIdx, let end = endIdx {
                    let curEnd = baseIdx ?? sep
                    let currentLines = start + 1 <= curEnd ? lines[(start + 1)..<curEnd].map(\.text) : []
                    let baseLines: [String]
                    if let base = baseIdx, base + 1 <= sep {
                        baseLines = lines[(base + 1)..<sep].map(\.text)
                    } else {
                        baseLines = []
                    }
                    let incomingLines = sep + 1 <= end ? lines[(sep + 1)..<end].map(\.text) : []
                    let incomingLabel = String(lines[end].text.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                    let rawBlockText = lines[start...end].map(\.raw).joined()
                    blocks.append(GitMergeConflictBlock(
                        startLine: start,
                        baseLine: baseIdx,
                        separatorLine: sep,
                        endLine: end,
                        currentLabel: currentLabel,
                        incomingLabel: incomingLabel,
                        currentLines: currentLines,
                        baseLines: baseLines,
                        incomingLines: incomingLines,
                        rawBlockText: rawBlockText
                    ))
                    i = end + 1
                    continue
                } else {
                    malformed = true
                    i = j + 1
                    continue
                }
            } else if line.hasPrefix(">>>>>>>") || (line.hasPrefix("|||||||") && line.contains(" ")) {
                malformed = true
            }
            i += 1
        }

        return GitMergeConflictParseResult(blocks: blocks, hasMalformedMarkers: malformed)
    }

    static func hasUnresolvedConflicts(in content: String) -> Bool {
        let parsed = parse(in: content)
        return !parsed.blocks.isEmpty || parsed.hasMalformedMarkers
    }

    /// Verifies the target block's exact original bytes and structure before resolving,
    /// preserving surrounding lines and original LF/CRLF line endings (including EOF without trailing newline).
    static func resolveDetailed(
        block: GitMergeConflictBlock,
        strategy: MergeConflictResolution,
        in content: String
    ) -> MergeConflictResolveOutcome {
        guard block.startLine >= 0,
              block.startLine < block.separatorLine,
              block.separatorLine < block.endLine else {
            return .malformed
        }
        if let baseLine = block.baseLine {
            guard block.startLine < baseLine, baseLine < block.separatorLine else {
                return .malformed
            }
        }

        var lines = splitLines(content)
        guard block.endLine < lines.count else {
            return .stale
        }

        let currentBlockSlice = lines[block.startLine...block.endLine].map(\.raw).joined()
        guard DocumentPolicy.identical(currentBlockSlice, block.rawBlockText) else {
            return .stale
        }

        guard lines[block.startLine].text.hasPrefix("<<<<<<<"),
              isSeparatorLine(lines[block.separatorLine].text),
              lines[block.endLine].text.hasPrefix(">>>>>>>") else {
            return .malformed
        }
        if let baseLine = block.baseLine {
            guard lines[baseLine].text.hasPrefix("|||||||") else {
                return .malformed
            }
        }

        // Verify no nested conflict markers exist inside the block body.
        for idx in (block.startLine + 1)..<block.endLine {
            if idx == block.baseLine || idx == block.separatorLine { continue }
            let inner = lines[idx].text
            if inner.hasPrefix("<<<<<<<") || inner.hasPrefix("|||||||") || isSeparatorLine(inner) || inner.hasPrefix(">>>>>>>") {
                return .malformed
            }
        }

        let curEnd = block.baseLine ?? block.separatorLine
        let liveCurrent = block.startLine + 1 <= curEnd ? Array(lines[(block.startLine + 1)..<curEnd]) : []
        let liveBase: [ParsedLine]
        if let baseLine = block.baseLine, baseLine + 1 <= block.separatorLine {
            liveBase = Array(lines[(baseLine + 1)..<block.separatorLine])
        } else {
            liveBase = []
        }
        let liveIncoming = block.separatorLine + 1 <= block.endLine ? Array(lines[(block.separatorLine + 1)..<block.endLine]) : []

        guard linesIdentical(liveCurrent.map(\.text), block.currentLines),
              linesIdentical(liveBase.map(\.text), block.baseLines),
              linesIdentical(liveIncoming.map(\.text), block.incomingLines) else {
            return .stale
        }

        var replacementLines: [ParsedLine]
        switch strategy {
        case .keepCurrent:
            replacementLines = liveCurrent
        case .keepIncoming:
            replacementLines = liveIncoming
        case .keepBoth:
            replacementLines = liveCurrent + liveIncoming
        }

        let endLineEnding = lines[block.endLine].ending
        if endLineEnding.isEmpty {
            if !replacementLines.isEmpty {
                let lastIdx = replacementLines.count - 1
                replacementLines[lastIdx] = ParsedLine(text: replacementLines[lastIdx].text, ending: "")
            } else if block.startLine > 0 {
                let prevIdx = block.startLine - 1
                lines[prevIdx] = ParsedLine(text: lines[prevIdx].text, ending: "")
            }
        }

        lines.replaceSubrange(block.startLine...block.endLine, with: replacementLines)
        return .resolved(lines.map(\.raw).joined())
    }

    /// Resolves a single conflict block only if the block matches exact original content in `content`.
    static func resolve(
        block: GitMergeConflictBlock,
        strategy: MergeConflictResolution,
        in content: String
    ) -> String? {
        if case .resolved(let updated) = resolveDetailed(block: block, strategy: strategy, in: content) {
            return updated
        }
        return nil
    }
}

// MARK: - Isolated Git Workflow State (Avoids Bloating WorkspaceState)

@MainActor
@Observable
final class GitWorkflowState {
    var stashes: [GitStashItem] = []
    var isLoadingStashes: Bool = false
    var stashError: String? = nil

    var historySearchQuery: String = ""
    var historyFileFilterPath: String? = nil
    var historyFollowRenames: Bool = true
    var historyHasMore: Bool = false
    var isLoadingHistory: Bool = false
    var expandedCommitHash: String? = nil
    var commitFilesByHash: [String: [GitCommitFileChange]] = [:]

    @ObservationIgnored var comparisonTask: Task<Void, Never>?
    @ObservationIgnored var comparisonKey: String? = nil
    @ObservationIgnored var diffLoadTasksByKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var diffRequestTokensByKey: [String: UInt64] = [:]
    @ObservationIgnored var nextDiffRequestToken: UInt64 = 0
    @ObservationIgnored var diffFetcherOverride: (@Sendable (
        _ source: GitDiffSessionContext.Source,
        _ ignoreWhitespace: Bool,
        _ hasHead: Bool,
        _ repoDir: URL
    ) async -> GitDiffFetchOutcome)? = nil
    var diffSessionsByKey: [String: GitDiffSessionContext] = [:]
    var lastGitError: String? = nil
    var lastGitErrorDetail: String? = nil
    var lastGitErrorCategory: GitErrorCategory? = nil
    var lastGitSuccess: String? = nil
    var activeRemoteOperationMessage: String? = nil
    var mergeConflictRefreshRevision: UInt64 = 0

    func cancelAndInvalidateDiffLoad(forKey key: String) {
        nextDiffRequestToken &+= 1
        diffRequestTokensByKey[key] = nil
        diffLoadTasksByKey.removeValue(forKey: key)?.cancel()
        if comparisonKey == key {
            comparisonTask?.cancel()
            comparisonTask = nil
            comparisonKey = nil
        }
    }

    func reset() {
        stashes = []
        isLoadingStashes = false
        stashError = nil
        historySearchQuery = ""
        historyFileFilterPath = nil
        historyHasMore = false
        isLoadingHistory = false
        expandedCommitHash = nil
        commitFilesByHash = [:]
        comparisonTask?.cancel()
        comparisonTask = nil
        comparisonKey = nil
        for task in diffLoadTasksByKey.values {
            task.cancel()
        }
        diffLoadTasksByKey.removeAll()
        nextDiffRequestToken &+= 1
        diffRequestTokensByKey.removeAll()
        diffSessionsByKey = [:]
        lastGitError = nil
        lastGitErrorDetail = nil
        lastGitErrorCategory = nil
        lastGitSuccess = nil
        activeRemoteOperationMessage = nil
        mergeConflictRefreshRevision = 0
    }
}

// MARK: - GitService Phase 3 Extensions

extension GitService {
    static let maxStructuredDiffLines = 4000
    static let historyPageSize = 40

    static func parseBranchTrackCounts(_ track: String) -> (ahead: Int, behind: Int) {
        let trimmed = track.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return (0, 0) }
        let inner = String(trimmed.dropFirst().dropLast())
        var ahead = 0
        var behind = 0
        for part in inner.split(separator: ",") {
            let token = part.trimmingCharacters(in: .whitespaces)
            if token.hasPrefix("ahead "), let n = Int(token.dropFirst(6)) {
                ahead = n
            } else if token.hasPrefix("behind "), let n = Int(token.dropFirst(7)) {
                behind = n
            }
        }
        return (ahead, behind)
    }

    static func parseBranchesDetailed(_ output: String) -> [GitBranchItem] {
        var branches: [GitBranchItem] = []
        var seen = Set<String>()
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { continue }
            let fullRef = parts[0]
            let shortName = parts[1]
            let headFlag = parts[2]
            let commitShort = parts[3]
            let upstream = parts.count >= 5 ? parts[4] : ""
            let track = parts.count >= 6 ? parts[5] : ""

            if fullRef.hasSuffix("/HEAD") || shortName == "origin" { continue }
            let isRemote = fullRef.hasPrefix("refs/remotes/")
            let key = "\(isRemote ? "R" : "L"):\(shortName)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let (ahead, behind) = parseBranchTrackCounts(track)
            branches.append(
                GitBranchItem(
                    id: key,
                    name: shortName,
                    isCurrent: headFlag == "*",
                    isCheckedOutElsewhere: headFlag == "+",
                    isRemote: isRemote,
                    commitShort: commitShort,
                    upstream: upstream,
                    ahead: ahead,
                    behind: behind
                )
            )
        }
        return branches
    }

    static func parseStashList(_ output: String) -> [GitStashItem] {
        var items: [GitStashItem] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = String(rawLine).components(separatedBy: "\u{1F}")
            guard parts.count >= 4 else { continue }
            items.append(GitStashItem(
                refName: parts[0],
                hash: parts[1],
                subject: parts[2],
                relativeDate: parts[3]
            ))
        }
        return items
    }

    static func fetchStashList(in repoDir: URL) -> [GitStashItem] {
        let res = runGit(
            ["--no-optional-locks", "stash", "list", "--pretty=format:%gd%x1f%H%x1f%s%x1f%ar"],
            in: repoDir,
            timeoutSeconds: 10
        )
        guard res.exitCode == 0 else { return [] }
        return parseStashList(res.stdout)
    }

    static func verifyStashIdentity(_ item: GitStashItem, in repoDir: URL) -> Bool {
        let res = runGit(
            ["--no-optional-locks", "rev-parse", "--verify", item.refName],
            in: repoDir,
            timeoutSeconds: 6
        )
        guard res.exitCode == 0 else { return false }
        let liveHash = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return liveHash == item.hash
    }

    static func fetchCommitHistoryPage(
        in repoDir: URL,
        skip: Int = 0,
        limit: Int = historyPageSize,
        query: String = "",
        filePath: String? = nil,
        followRenames: Bool = true
    ) -> (items: [GitCommitLogItem], hasMore: Bool) {
        var args = [
            "--no-optional-locks",
            "log",
            "--skip=\(max(0, skip))",
            "-n", "\(max(1, limit) + 1)",
            "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar"
        ]
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            let isHexHash = trimmedQuery.count >= 4
                && trimmedQuery.count <= 40
                && trimmedQuery.allSatisfy { $0.isHexDigit }
            if isHexHash {
                let direct = runGit(
                    ["--no-optional-locks", "log", "-n", "1", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar", trimmedQuery],
                    in: repoDir,
                    timeoutSeconds: 8
                )
                if direct.exitCode == 0 {
                    let directItems = parseCommitHistory(direct.stdout)
                    if !directItems.isEmpty && skip == 0 {
                        return (directItems, false)
                    }
                }
            }
            args = [
                "--no-optional-locks",
                "log",
                "--skip=\(max(0, skip))",
                "-n", "\(max(1, limit) + 1)",
                "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                "--fixed-strings",
                "-i",
                "--grep=\(trimmedQuery)"
            ]
        }
        if let filePath, !filePath.isEmpty {
            if followRenames {
                args.append("--follow")
            }
            args.append(contentsOf: ["--", filePath])
        }
        let res = runGit(args, in: repoDir, timeoutSeconds: 12)
        var items = res.exitCode == 0 ? parseCommitHistory(res.stdout) : []

        if !trimmedQuery.isEmpty && skip == 0 {
            // Also include author matches so searching by author always works reliably.
            var authorArgs = [
                "--no-optional-locks",
                "log",
                "-n", "\(max(1, limit) + 1)",
                "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                "--fixed-strings",
                "-i",
                "--author=\(trimmedQuery)"
            ]
            if let filePath, !filePath.isEmpty {
                if followRenames { authorArgs.append("--follow") }
                authorArgs.append(contentsOf: ["--", filePath])
            }
            let authorRes = runGit(authorArgs, in: repoDir, timeoutSeconds: 10)
            if authorRes.exitCode == 0 {
                let existing = Set(items.map(\.hash))
                for extra in parseCommitHistory(authorRes.stdout) where !existing.contains(extra.hash) {
                    items.append(extra)
                }
            }
        }

        let hasMore = items.count > limit
        if hasMore {
            items = Array(items.prefix(limit))
        }
        return (items, hasMore)
    }

    static func parseCommitFiles(_ output: String) -> [GitCommitFileChange] {
        var result: [GitCommitFileChange] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let cols = String(rawLine).components(separatedBy: "\t")
            guard cols.count >= 2 else { continue }
            let rawStatus = cols[0]
            let code = String(rawStatus.prefix(1))
            if (code == "R" || code == "C") && cols.count >= 3 {
                result.append(GitCommitFileChange(
                    status: code,
                    path: unquoteGitPath(cols[2]),
                    oldPath: unquoteGitPath(cols[1])
                ))
            } else {
                result.append(GitCommitFileChange(
                    status: code,
                    path: unquoteGitPath(cols[1]),
                    oldPath: nil
                ))
            }
        }
        return result
    }

    static func fetchCommitFiles(commitHash: String, in repoDir: URL) -> [GitCommitFileChange] {
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff-tree", "--no-commit-id", "--name-status", "-r", "-M", commitHash],
            in: repoDir,
            timeoutSeconds: 10
        )
        guard res.exitCode == 0 else { return [] }
        return parseCommitFiles(res.stdout)
    }

    private static let diffHunkHeaderRegex = try! NSRegularExpression(pattern: #"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#)
    private static let truncationMarkerRegex = try! NSRegularExpression(pattern: #"\n\.\.\. \[Output truncated at \d+ MB limit\]\n?$"#)

    /// Decodes a Git C-quoted path (including UTF-8 `\NNN` octal escapes) or returns an unquoted path as-is.
    static func decodeGitDiffPath(_ raw: String) -> String {
        guard raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 else { return raw }
        let inner = raw.dropFirst().dropLast()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(inner.utf8.count)
        let scalars = Array(inner.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next.value >= 48 && next.value <= 55 { // '0'...'7'
                    var val = Int(next.value - 48)
                    var consumed = 2
                    for extra in 1...2 where i + 1 + extra < scalars.count {
                        let d = scalars[i + 1 + extra]
                        if d.value >= 48 && d.value <= 55 {
                            val = val * 8 + Int(d.value - 48)
                            consumed += 1
                        } else {
                            break
                        }
                    }
                    bytes.append(UInt8(truncatingIfNeeded: val))
                    i += consumed
                    continue
                }
                switch next {
                case "\"": bytes.append(0x22)
                case "\\": bytes.append(0x5C)
                case "t": bytes.append(0x09)
                case "n": bytes.append(0x0A)
                case "r": bytes.append(0x0D)
                case "a": bytes.append(0x07)
                case "b": bytes.append(0x08)
                case "f": bytes.append(0x0C)
                case "v": bytes.append(0x0B)
                default:
                    bytes.append(0x5C)
                    bytes.append(contentsOf: String(next).utf8)
                }
                i += 2
            } else {
                bytes.append(contentsOf: String(s).utf8)
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func stripUnquotedTrailingTabAnnotation(_ raw: String) -> String {
        var inQuotes = false
        var escaped = false
        var idx = raw.startIndex
        while idx < raw.endIndex {
            let ch = raw[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inQuotes {
                escaped = true
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "\t" && !inQuotes {
                return String(raw[..<idx])
            }
            idx = raw.index(after: idx)
        }
        return raw
    }

    private static func normalizeGitPrefixedPath(_ token: String, expectedPrefix: String) -> (path: String?, isDevNull: Bool, isGitPrefixed: Bool) {
        let stripped = stripUnquotedTrailingTabAnnotation(token)
        let decoded = decodeGitDiffPath(stripped)
        if decoded == "/dev/null" {
            return (nil, true, true)
        }
        if decoded.hasPrefix(expectedPrefix) {
            return (String(decoded.dropFirst(expectedPrefix.count)), false, true)
        }
        return (decoded, false, false)
    }

    private static func parseDiffGitHeaderPaths(_ line: String) -> (oldPath: String?, newPath: String?) {
        guard line.hasPrefix("diff --git ") else { return (nil, nil) }
        let rest = String(line.dropFirst("diff --git ".count))
        guard !rest.isEmpty else { return (nil, nil) }

        func readToken(from s: Substring) -> (token: String, remainder: Substring)? {
            let trimmed = s.drop(while: { $0 == " " })
            guard let first = trimmed.first else { return nil }
            if first == "\"" {
                var escaped = false
                var idx = trimmed.index(after: trimmed.startIndex)
                while idx < trimmed.endIndex {
                    let ch = trimmed[idx]
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        let end = trimmed.index(after: idx)
                        return (String(trimmed[..<end]), trimmed[end...])
                    }
                    idx = trimmed.index(after: idx)
                }
                return (String(trimmed), trimmed[trimmed.endIndex...])
            }
            return nil
        }

        // Handle quoted first or second tokens cleanly.
        if rest.hasPrefix("\"") {
            if let (leftToken, afterLeft) = readToken(from: rest[...]) {
                let rightSub = afterLeft.drop(while: { $0 == " " })
                let rightToken: String
                if rightSub.hasPrefix("\""), let (quotedRight, _) = readToken(from: rightSub) {
                    rightToken = quotedRight
                } else {
                    rightToken = String(rightSub)
                }
                let l = normalizeGitPrefixedPath(leftToken, expectedPrefix: "a/")
                let r = normalizeGitPrefixedPath(rightToken, expectedPrefix: "b/")
                return (l.isGitPrefixed ? l.path : nil, r.isGitPrefixed ? r.path : nil)
            }
        }

        // Handle unquoted left token followed by quoted right token (`diff --git a/old "b/new"`).
        if let quoteRange = rest.range(of: " \"b/") {
            let leftToken = String(rest[..<quoteRange.lowerBound])
            let rightToken = String(rest[rest.index(after: quoteRange.lowerBound)...])
            let l = normalizeGitPrefixedPath(leftToken, expectedPrefix: "a/")
            let r = normalizeGitPrefixedPath(rightToken, expectedPrefix: "b/")
            return (l.isGitPrefixed ? l.path : nil, r.isGitPrefixed ? r.path : nil)
        }

        // Unquoted tokens: look for `" b/"` delimiter (prefer equal-path midpoint when filename itself contains `" b/"`).
        if rest.hasPrefix("a/") {
            var splitRanges: [Range<String.Index>] = []
            var searchStart = rest.startIndex
            while let range = rest.range(of: " b/", range: searchStart..<rest.endIndex) {
                splitRanges.append(range)
                searchStart = range.upperBound
            }
            if splitRanges.count == 1 {
                let r = splitRanges[0]
                let oldP = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<r.lowerBound])
                let newP = String(rest[r.upperBound...])
                return (oldP, newP)
            }
            for r in splitRanges {
                let oldP = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<r.lowerBound])
                let newP = String(rest[r.upperBound...])
                if oldP == newP {
                    return (oldP, newP)
                }
            }
            if let first = splitRanges.first {
                let oldP = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<first.lowerBound])
                let newP = String(rest[first.upperBound...])
                return (oldP, newP)
            }
        }

        // `git diff --no-index -- /dev/null <path>` can emit `diff --git a/dev/null b/<path>` or `diff --git /dev/null b/<path>`.
        if rest.hasPrefix("/dev/null b/") {
            let newP = String(rest.dropFirst("/dev/null b/".count))
            return (nil, decodeGitDiffPath(newP))
        }
        return (nil, nil)
    }

    private static func parseBinaryFilesLine(_ line: String) -> (oldPath: String?, newPath: String?, isNewFile: Bool, isDeleted: Bool)? {
        guard line.hasPrefix("Binary files "), line.hasSuffix(" differ") else { return nil }
        let inner = String(line.dropFirst("Binary files ".count).dropLast(" differ".count))
        guard let split = inner.range(of: " and ") else { return nil }
        let leftRaw = String(inner[..<split.lowerBound])
        let rightRaw = String(inner[split.upperBound...])
        let left = normalizeGitPrefixedPath(leftRaw, expectedPrefix: "a/")
        let right = normalizeGitPrefixedPath(rightRaw, expectedPrefix: "b/")
        return (
            oldPath: left.isDevNull ? nil : left.path,
            newPath: right.isDevNull ? nil : right.path,
            isNewFile: left.isDevNull,
            isDeleted: right.isDevNull
        )
    }

    static func parseSideBySideDiff(
        _ unifiedDiff: String,
        relativePath: String? = nil,
        isOutputTruncated: Bool = false
    ) -> GitParsedDiffDocument {
        let lines = unifiedDiff.components(separatedBy: "\n")
        var isTruncated = isOutputTruncated || lines.count > maxStructuredDiffLines || unifiedDiff.utf8.count > maxDiffOutputBytes
        let cappedLines = lines.prefix(maxStructuredDiffLines)
        let headerRegex = Self.diffHunkHeaderRegex

        struct SectionBuilder {
            let id: Int
            var oldPath: String?
            var newPath: String?
            var isBinary: Bool = false
            var isNewFile: Bool = false
            var isDeleted: Bool = false
            var isRenamed: Bool = false
            var startRowIndex: Int
            var hunkRowIndices: [Int] = []

            var preferredPath: String? {
                if !isDeleted, let newPath, !newPath.isEmpty { return newPath }
                if let newPath, !newPath.isEmpty { return newPath }
                if let oldPath, !oldPath.isEmpty { return oldPath }
                return nil
            }
        }

        var sections: [GitDiffFileSection] = []
        var activeSection: SectionBuilder? = nil
        var rows: [GitSideBySideRow] = []
        var hunkIndices: [Int] = []
        var oldNum = 0
        var newNum = 0
        var pendingDeletes: [(Int, String)] = []
        var pendingAdds: [(Int, String)] = []
        var rowID = 0
        var sawBinaryMarker = false
        var sawRenameMarker = false

        func flushPending() {
            let maxCount = max(pendingDeletes.count, pendingAdds.count)
            let secIdx = activeSection?.id
            let secPath = activeSection?.preferredPath
            for idx in 0..<maxCount {
                let d = idx < pendingDeletes.count ? pendingDeletes[idx] : nil
                let a = idx < pendingAdds.count ? pendingAdds[idx] : nil
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: d?.0,
                    oldText: d?.1 ?? "",
                    oldKind: d != nil ? .deleted : .empty,
                    newLineNumber: a?.0,
                    newText: a?.1 ?? "",
                    newKind: a != nil ? .added : .empty,
                    fileSectionIndex: secIdx,
                    filePath: secPath
                ))
                rowID += 1
            }
            pendingDeletes.removeAll(keepingCapacity: true)
            pendingAdds.removeAll(keepingCapacity: true)
        }

        func finalizeActiveSection() {
            flushPending()
            guard let builder = activeSection else { return }
            let endIdx = rows.count
            let finalized = GitDiffFileSection(
                id: builder.id,
                oldPath: builder.oldPath,
                newPath: builder.newPath,
                isBinary: builder.isBinary,
                isNewFile: builder.isNewFile,
                isDeleted: builder.isDeleted,
                isRenamed: builder.isRenamed,
                startRowIndex: builder.startRowIndex,
                endRowIndex: endIdx,
                hunkRowIndices: builder.hunkRowIndices
            )
            let resolvedPath = finalized.navigablePath ?? finalized.displayPath
            if builder.startRowIndex < endIdx {
                for rIdx in builder.startRowIndex..<endIdx {
                    if rows[rIdx].fileSectionIndex == builder.id {
                        rows[rIdx].filePath = resolvedPath
                    }
                }
            }
            sections.append(finalized)
            activeSection = nil
        }

        func ensureImplicitSection() {
            if activeSection == nil {
                activeSection = SectionBuilder(
                    id: sections.count,
                    oldPath: nil,
                    newPath: nil,
                    startRowIndex: rows.count
                )
            }
        }

        var inHunk = false
        var inBinaryPayload = false
        for raw in cappedLines {
            let line: String
            if raw.utf8.count > 4096 {
                line = String(decoding: raw.utf8.prefix(4096), as: UTF8.self) + "…"
                isTruncated = true
            } else {
                line = raw
            }

            if line.hasPrefix("diff --git ") {
                finalizeActiveSection()
                inHunk = false
                inBinaryPayload = false
                let parsedPaths = parseDiffGitHeaderPaths(line)
                let newID = sections.count
                activeSection = SectionBuilder(
                    id: newID,
                    oldPath: parsedPaths.oldPath,
                    newPath: parsedPaths.newPath,
                    startRowIndex: rows.count
                )
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: nil,
                    oldText: line,
                    oldKind: .header,
                    newLineNumber: nil,
                    newText: "",
                    newKind: .header,
                    fileSectionIndex: newID,
                    filePath: activeSection?.preferredPath
                ))
                rowID += 1
                continue
            }

            if inBinaryPayload {
                continue
            }

            if !inHunk {
                if line == "GIT binary patch" || (line.hasPrefix("Binary files ") && line.hasSuffix(" differ")) {
                    flushPending()
                    sawBinaryMarker = true
                    ensureImplicitSection()
                    activeSection?.isBinary = true
                    if let parsedBin = parseBinaryFilesLine(line) {
                        if let oldP = parsedBin.oldPath { activeSection?.oldPath = oldP }
                        if let newP = parsedBin.newPath { activeSection?.newPath = newP }
                        if parsedBin.isNewFile {
                            activeSection?.isNewFile = true
                            activeSection?.oldPath = nil
                        }
                        if parsedBin.isDeleted {
                            activeSection?.isDeleted = true
                            activeSection?.newPath = nil
                        }
                    }
                    if line == "GIT binary patch" {
                        inBinaryPayload = true
                    }
                    rows.append(GitSideBySideRow(
                        id: rowID,
                        oldLineNumber: nil,
                        oldText: line,
                        oldKind: .header,
                        newLineNumber: nil,
                        newText: line,
                        newKind: .header,
                        fileSectionIndex: activeSection?.id,
                        filePath: activeSection?.preferredPath
                    ))
                    rowID += 1
                    continue
                }

                if line.hasPrefix("new file mode ") {
                    flushPending()
                    ensureImplicitSection()
                    activeSection?.isNewFile = true
                    activeSection?.oldPath = nil
                    continue
                }

                if line.hasPrefix("deleted file mode ") {
                    flushPending()
                    ensureImplicitSection()
                    activeSection?.isDeleted = true
                    activeSection?.newPath = nil
                    continue
                }

                if line.hasPrefix("rename from ") {
                    flushPending()
                    sawRenameMarker = true
                    ensureImplicitSection()
                    activeSection?.isRenamed = true
                    activeSection?.oldPath = decodeGitDiffPath(String(line.dropFirst("rename from ".count)))
                    continue
                }

                if line.hasPrefix("rename to ") {
                    flushPending()
                    sawRenameMarker = true
                    ensureImplicitSection()
                    activeSection?.isRenamed = true
                    activeSection?.newPath = decodeGitDiffPath(String(line.dropFirst("rename to ".count)))
                    continue
                }

                if line.hasPrefix("copy from ") {
                    flushPending()
                    ensureImplicitSection()
                    activeSection?.oldPath = decodeGitDiffPath(String(line.dropFirst("copy from ".count)))
                    continue
                }

                if line.hasPrefix("copy to ") {
                    flushPending()
                    ensureImplicitSection()
                    activeSection?.newPath = decodeGitDiffPath(String(line.dropFirst("copy to ".count)))
                    continue
                }

                if line.hasPrefix("--- ") {
                    flushPending()
                    let parsed = normalizeGitPrefixedPath(String(line.dropFirst(4)), expectedPrefix: "a/")
                    if parsed.isGitPrefixed {
                        ensureImplicitSection()
                        if parsed.isDevNull {
                            activeSection?.isNewFile = true
                            activeSection?.oldPath = nil
                        } else {
                            activeSection?.oldPath = parsed.path
                        }
                    }
                    continue
                }

                if line.hasPrefix("+++ ") {
                    flushPending()
                    let parsed = normalizeGitPrefixedPath(String(line.dropFirst(4)), expectedPrefix: "b/")
                    if parsed.isGitPrefixed {
                        ensureImplicitSection()
                        if parsed.isDevNull {
                            activeSection?.isDeleted = true
                            activeSection?.newPath = nil
                        } else {
                            activeSection?.newPath = parsed.path
                        }
                    }
                    continue
                }

                if line.hasPrefix("index ") || line.hasPrefix("old mode ") || line.hasPrefix("new mode ")
                    || line.hasPrefix("similarity index ") || line.hasPrefix("dissimilarity index ") {
                    flushPending()
                    continue
                }
            }

            if line.hasPrefix("@@ ") {
                inHunk = true
                flushPending()
                let ns = line as NSString
                if let m = headerRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                    oldNum = Int(ns.substring(with: m.range(at: 1))) ?? 1
                    newNum = Int(ns.substring(with: m.range(at: 2))) ?? 1
                }
                let hunkRowIdx = rows.count
                hunkIndices.append(hunkRowIdx)
                activeSection?.hunkRowIndices.append(hunkRowIdx)
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: nil,
                    oldText: line,
                    oldKind: .header,
                    newLineNumber: nil,
                    newText: line,
                    newKind: .header,
                    fileSectionIndex: activeSection?.id,
                    filePath: activeSection?.preferredPath
                ))
                rowID += 1
            } else if inHunk && line.hasPrefix("-") {
                pendingDeletes.append((oldNum, String(line.dropFirst())))
                oldNum += 1
            } else if inHunk && line.hasPrefix("+") {
                pendingAdds.append((newNum, String(line.dropFirst())))
                newNum += 1
            } else if inHunk && line.hasPrefix(" ") {
                flushPending()
                let body = String(line.dropFirst())
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: oldNum,
                    oldText: body,
                    oldKind: .context,
                    newLineNumber: newNum,
                    newText: body,
                    newKind: .context,
                    fileSectionIndex: activeSection?.id,
                    filePath: activeSection?.preferredPath
                ))
                oldNum += 1
                newNum += 1
                rowID += 1
            }
        }
        finalizeActiveSection()

        let hasAnyBinarySection = sawBinaryMarker || sections.contains(where: \.isBinary)
        let isPureBinary = hasAnyBinarySection && hunkIndices.isEmpty && (sections.isEmpty || sections.allSatisfy(\.isBinary))
        let isRenamed = sawRenameMarker || sections.contains(where: \.isRenamed)

        let resolvedRelativePath: String?
        if sections.count == 1 {
            if sections[0].isDeleted {
                resolvedRelativePath = nil
            } else {
                resolvedRelativePath = sections[0].navigablePath ?? relativePath
            }
        } else if sections.count > 1 {
            resolvedRelativePath = relativePath
        } else {
            resolvedRelativePath = relativePath
        }

        return GitParsedDiffDocument(
            rawUnifiedDiff: unifiedDiff,
            rows: isPureBinary ? [] : rows,
            hunkRowIndices: isPureBinary ? [] : hunkIndices,
            isBinary: isPureBinary,
            isRenamed: isRenamed,
            isTruncatedForPerformance: isTruncated,
            relativePath: resolvedRelativePath,
            fileSections: sections
        )
    }

    private static func stripTruncationMarkerIfNeeded(_ raw: String, wasTruncated: Bool) -> String {
        guard wasTruncated else { return raw }
        let ns = raw as NSString
        let range = NSRange(location: 0, length: ns.length)
        return truncationMarkerRegex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
    }

    private static func evaluateGitDiffProcessResult(
        _ result: ProcessRunResult,
        maxOutputBytes: Int,
        allowExitCodeOne: Bool = false
    ) -> GitDiffFetchOutcome {
        if result.timedOut {
            let detail = GitErrorDiagnostics.redactSensitiveTokens(
                result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            return .timedOut(detail: detail)
        }
        let stderrTrimmed = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNoIndexMissingOrError = allowExitCodeOne && result.exitCode == 1 && result.stdoutData.isEmpty && !stderrTrimmed.isEmpty
        let ok = (result.exitCode == 0 || (allowExitCodeOne && result.exitCode == 1)) && !isNoIndexMissingOrError
        guard ok else {
            let classified = GitErrorDiagnostics.classify(stderrTrimmed.isEmpty ? result.stdout : stderrTrimmed, timedOut: false)
            return .error(
                exitCode: result.exitCode,
                category: classified.category,
                sanitizedDetail: classified.message
            )
        }
        let wasTruncated = maxOutputBytes > 0 && result.stdoutData.count > maxOutputBytes
        let output = stripTruncationMarkerIfNeeded(result.stdout, wasTruncated: wasTruncated)
        if output.isEmpty && !wasTruncated {
            return .noDiff
        }
        return .diff(output, isTruncated: wasTruncated)
    }

    private static func combineTwoDiffOutcomes(
        _ first: GitDiffFetchOutcome,
        _ second: GitDiffFetchOutcome,
        maxOutputBytes: Int
    ) -> GitDiffFetchOutcome {
        switch first {
        case .timedOut, .error:
            return first
        default:
            break
        }
        switch second {
        case .timedOut, .error:
            return second
        default:
            break
        }
        let firstText = first.diffText
        let secondText = second.diffText
        var truncated = first.isTruncated || second.isTruncated
        let parts = [firstText, secondText].filter { !$0.isEmpty }
        if parts.isEmpty && !truncated {
            return .noDiff
        }
        var combined = parts.joined(separator: "\n")
        if maxOutputBytes > 0 && combined.utf8.count > maxOutputBytes {
            combined = String(decoding: combined.utf8.prefix(maxOutputBytes), as: UTF8.self)
            truncated = true
        }
        return .diff(combined, isTruncated: truncated)
    }

    static func fetchDiffResult(
        source: GitDiffSessionContext.Source,
        ignoreWhitespace: Bool,
        hasHead: Bool,
        in repoDir: URL,
        maxOutputBytes: Int = maxDiffOutputBytes,
        timeoutSeconds: TimeInterval = 20
    ) -> GitDiffFetchOutcome {
        let basePrefix = ["--no-optional-locks", "-c", "core.quotepath=false"]
        let wsFlags = ignoreWhitespace ? ["-w"] : []
        switch source {
        case .uncommittedAll:
            if hasHead {
                let res = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags + ["HEAD"],
                    in: repoDir,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                return evaluateGitDiffProcessResult(res, maxOutputBytes: maxOutputBytes)
            } else {
                let staged = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags + ["--cached"],
                    in: repoDir,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                let stagedOutcome = evaluateGitDiffProcessResult(staged, maxOutputBytes: maxOutputBytes)
                switch stagedOutcome {
                case .timedOut, .error:
                    return stagedOutcome
                default:
                    break
                }
                let unstaged = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags,
                    in: repoDir,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                let unstagedOutcome = evaluateGitDiffProcessResult(unstaged, maxOutputBytes: maxOutputBytes)
                return combineTwoDiffOutcomes(stagedOutcome, unstagedOutcome, maxOutputBytes: maxOutputBytes)
            }

        case .uncommittedFile(let relPath, let isUntracked):
            if isUntracked {
                let res = runGit(
                    basePrefix + ["diff", "--no-index"] + wsFlags + ["--", "/dev/null", relPath],
                    in: repoDir,
                    literalPathspecs: true,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                return evaluateGitDiffProcessResult(res, maxOutputBytes: maxOutputBytes, allowExitCodeOne: true)
            } else if hasHead {
                let res = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags + ["HEAD", "--", relPath],
                    in: repoDir,
                    literalPathspecs: true,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                return evaluateGitDiffProcessResult(res, maxOutputBytes: maxOutputBytes)
            } else {
                let staged = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags + ["--cached", "--", relPath],
                    in: repoDir,
                    literalPathspecs: true,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                let stagedOutcome = evaluateGitDiffProcessResult(staged, maxOutputBytes: maxOutputBytes)
                switch stagedOutcome {
                case .timedOut, .error:
                    return stagedOutcome
                default:
                    break
                }
                let unstaged = runGit(
                    basePrefix + ["diff", "-M"] + wsFlags + ["--", relPath],
                    in: repoDir,
                    literalPathspecs: true,
                    maxStdoutBytes: maxOutputBytes,
                    timeoutSeconds: timeoutSeconds
                )
                let unstagedOutcome = evaluateGitDiffProcessResult(unstaged, maxOutputBytes: maxOutputBytes)
                return combineTwoDiffOutcomes(stagedOutcome, unstagedOutcome, maxOutputBytes: maxOutputBytes)
            }

        case .commit(let hash, _, let filePath):
            var args = basePrefix + ["show", "--stat", "--patch", "-M"] + wsFlags + [hash]
            let isSingleFile: Bool
            if let filePath, !filePath.isEmpty {
                args.append(contentsOf: ["--", filePath])
                isSingleFile = true
            } else {
                isSingleFile = false
            }
            let res = runGit(
                args,
                in: repoDir,
                literalPathspecs: isSingleFile,
                maxStdoutBytes: maxOutputBytes,
                timeoutSeconds: timeoutSeconds
            )
            return evaluateGitDiffProcessResult(res, maxOutputBytes: maxOutputBytes)

        case .stash(let refName, _):
            let res = runGit(
                basePrefix + ["stash", "show", "-p", "--include-untracked", "-M"] + wsFlags + [refName],
                in: repoDir,
                maxStdoutBytes: maxOutputBytes,
                timeoutSeconds: timeoutSeconds
            )
            return evaluateGitDiffProcessResult(res, maxOutputBytes: maxOutputBytes)
        }
    }

    static func fetchDiffOutput(
        source: GitDiffSessionContext.Source,
        ignoreWhitespace: Bool,
        hasHead: Bool,
        in repoDir: URL
    ) -> String {
        fetchDiffResult(
            source: source,
            ignoreWhitespace: ignoreWhitespace,
            hasHead: hasHead,
            in: repoDir
        ).diffText
    }

    /// Returns the set of repo-relative paths whose current working tree content differs from `ref`,
    /// or `nil` if git could not evaluate the comparison (callers fail closed).
    static func fetchDifferingWorktreePaths(
        againstRef ref: String,
        in repoDir: URL,
        timeoutSeconds: TimeInterval = 10
    ) -> Set<String>? {
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff", "--name-only", ref],
            in: repoDir,
            timeoutSeconds: timeoutSeconds
        )
        guard !res.timedOut, res.exitCode == 0 else { return nil }
        var paths = Set<String>()
        for line in res.stdout.split(whereSeparator: \.isNewline) {
            let decoded = decodeGitDiffPath(String(line))
            if !decoded.isEmpty {
                paths.insert(decoded)
            }
        }
        return paths
    }
}
