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
    static func friendlyMessage(for result: ProcessRunResult, fallbackKey: String) -> String {
        let raw = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let classified = classify(raw.isEmpty ? result.stdout : raw, timedOut: result.timedOut)
        let detail = classified.message
        switch classified.category {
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

struct GitSideBySideRow: Identifiable, Equatable, Sendable {
    let id: Int
    let oldLineNumber: Int?
    let oldText: String
    let oldKind: GitDiffLineKind
    let newLineNumber: Int?
    let newText: String
    let newKind: GitDiffLineKind
}

struct GitParsedDiffDocument: Equatable, Sendable {
    let rawUnifiedDiff: String
    let rows: [GitSideBySideRow]
    let hunkRowIndices: [Int]
    let isBinary: Bool
    let isRenamed: Bool
    let isTruncatedForPerformance: Bool
    let relativePath: String?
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
    }

    let origin: Origin
    var displayMode: GitDiffDisplayMode = .unified
    var ignoreWhitespace: Bool = false
    var parsed: GitParsedDiffDocument
    var currentHunkIndex: Int = 0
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
}

struct GitMergeConflictParseResult: Equatable, Sendable {
    let blocks: [GitMergeConflictBlock]
    let hasMalformedMarkers: Bool
}

enum GitMergeConflictParser {
    static func parse(in content: String) -> GitMergeConflictParseResult {
        guard content.contains("<<<<<<<") || content.contains(">>>>>>>") else {
            return GitMergeConflictParseResult(blocks: [], hasMalformedMarkers: false)
        }
        let lines = content.components(separatedBy: "\n")
        var blocks: [GitMergeConflictBlock] = []
        var malformed = false
        var i = 0

        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("<<<<<<<") {
                let start = i
                let currentLabel = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                var baseIdx: Int? = nil
                var sepIdx: Int? = nil
                var endIdx: Int? = nil
                var j = i + 1
                while j < lines.count {
                    let inner = lines[j]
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
                    } else if inner.hasPrefix("=======") && inner.trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == "=" }) {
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
                    let currentLines = start + 1 <= curEnd ? Array(lines[(start + 1)..<curEnd]) : []
                    let baseLines: [String]
                    if let base = baseIdx, base + 1 <= sep {
                        baseLines = Array(lines[(base + 1)..<sep])
                    } else {
                        baseLines = []
                    }
                    let incomingLines = sep + 1 <= end ? Array(lines[(sep + 1)..<end]) : []
                    let incomingLabel = String(lines[end].dropFirst(7)).trimmingCharacters(in: .whitespaces)
                    blocks.append(GitMergeConflictBlock(
                        startLine: start,
                        baseLine: baseIdx,
                        separatorLine: sep,
                        endLine: end,
                        currentLabel: currentLabel,
                        incomingLabel: incomingLabel,
                        currentLines: currentLines,
                        baseLines: baseLines,
                        incomingLines: incomingLines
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

    /// Resolves a single conflict block only if the block matches exact lines in `content`.
    static func resolve(
        block: GitMergeConflictBlock,
        strategy: MergeConflictResolution,
        in content: String
    ) -> String? {
        var lines = content.components(separatedBy: "\n")
        guard block.startLine >= 0,
              block.endLine < lines.count,
              block.startLine < block.separatorLine,
              block.separatorLine < block.endLine,
              lines[block.startLine].hasPrefix("<<<<<<<"),
              lines[block.separatorLine].hasPrefix("======="),
              lines[block.endLine].hasPrefix(">>>>>>>") else {
            return nil
        }

        let replacementLines: [String]
        switch strategy {
        case .keepCurrent:
            replacementLines = block.currentLines
        case .keepIncoming:
            replacementLines = block.incomingLines
        case .keepBoth:
            replacementLines = block.currentLines + block.incomingLines
        }

        lines.replaceSubrange(block.startLine...block.endLine, with: replacementLines)
        return lines.joined(separator: "\n")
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
    var diffSessionsByKey: [String: GitDiffSessionContext] = [:]
    var lastGitError: String? = nil
    var lastGitErrorDetail: String? = nil
    var lastGitErrorCategory: GitErrorCategory? = nil
    var lastGitSuccess: String? = nil
    var activeRemoteOperationMessage: String? = nil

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
        diffSessionsByKey = [:]
        lastGitError = nil
        lastGitErrorDetail = nil
        lastGitErrorCategory = nil
        lastGitSuccess = nil
        activeRemoteOperationMessage = nil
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

    static func parseSideBySideDiff(_ unifiedDiff: String, relativePath: String? = nil) -> GitParsedDiffDocument {
        let lines = unifiedDiff.components(separatedBy: "\n")
        let isBinary = lines.contains { $0 == "GIT binary patch" || ($0.hasPrefix("Binary files ") && $0.hasSuffix(" differ")) }
        let isRenamed = lines.contains { $0.hasPrefix("rename from ") || $0.hasPrefix("rename to ") }

        if isBinary {
            return GitParsedDiffDocument(
                rawUnifiedDiff: unifiedDiff,
                rows: [],
                hunkRowIndices: [],
                isBinary: true,
                isRenamed: isRenamed,
                isTruncatedForPerformance: false,
                relativePath: relativePath
            )
        }

        var isTruncated = lines.count > maxStructuredDiffLines || unifiedDiff.utf8.count > maxDiffOutputBytes
        let cappedLines = lines.prefix(maxStructuredDiffLines)
        let headerRegex = Self.diffHunkHeaderRegex

        var rows: [GitSideBySideRow] = []
        var hunkIndices: [Int] = []
        var oldNum = 0
        var newNum = 0
        var pendingDeletes: [(Int, String)] = []
        var pendingAdds: [(Int, String)] = []
        var rowID = 0

        func flushPending() {
            let maxCount = max(pendingDeletes.count, pendingAdds.count)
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
                    newKind: a != nil ? .added : .empty
                ))
                rowID += 1
            }
            pendingDeletes.removeAll(keepingCapacity: true)
            pendingAdds.removeAll(keepingCapacity: true)
        }

        var detectedPath = relativePath
        var inHunk = false
        for raw in cappedLines {
            let line: String
            if raw.utf8.count > 4096 {
                line = String(decoding: raw.utf8.prefix(4096), as: UTF8.self) + "…"
                isTruncated = true
            } else {
                line = raw
            }
            if line.hasPrefix("diff --git ") { inHunk = false }
            if !inHunk && line.hasPrefix("+++ b/") && detectedPath == nil {
                detectedPath = unquoteGitPath(String(line.dropFirst(6)))
            }
            if line.hasPrefix("@@ ") {
                inHunk = true
                flushPending()
                let ns = line as NSString
                if let m = headerRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                    oldNum = Int(ns.substring(with: m.range(at: 1))) ?? 1
                    newNum = Int(ns.substring(with: m.range(at: 2))) ?? 1
                }
                hunkIndices.append(rows.count)
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: nil,
                    oldText: line,
                    oldKind: .header,
                    newLineNumber: nil,
                    newText: line,
                    newKind: .header
                ))
                rowID += 1
            } else if line.hasPrefix("diff --git ") || (!inHunk && (line.hasPrefix("--- ") || line.hasPrefix("+++ ")))
                        || line.hasPrefix("index ") || line.hasPrefix("new file ")
                        || line.hasPrefix("deleted file ") || line.hasPrefix("rename ")
                        || line.hasPrefix("similarity index ") {
                flushPending()
                if line.hasPrefix("diff --git ") {
                    rows.append(GitSideBySideRow(
                        id: rowID,
                        oldLineNumber: nil,
                        oldText: line,
                        oldKind: .header,
                        newLineNumber: nil,
                        newText: "",
                        newKind: .header
                    ))
                    rowID += 1
                }
            } else if line.hasPrefix("-") {
                pendingDeletes.append((oldNum, String(line.dropFirst())))
                oldNum += 1
            } else if line.hasPrefix("+") {
                pendingAdds.append((newNum, String(line.dropFirst())))
                newNum += 1
            } else if line.hasPrefix(" ") {
                flushPending()
                let body = String(line.dropFirst())
                rows.append(GitSideBySideRow(
                    id: rowID,
                    oldLineNumber: oldNum,
                    oldText: body,
                    oldKind: .context,
                    newLineNumber: newNum,
                    newText: body,
                    newKind: .context
                ))
                oldNum += 1
                newNum += 1
                rowID += 1
            }
        }
        flushPending()

        return GitParsedDiffDocument(
            rawUnifiedDiff: unifiedDiff,
            rows: rows,
            hunkRowIndices: hunkIndices,
            isBinary: false,
            isRenamed: isRenamed,
            isTruncatedForPerformance: isTruncated,
            relativePath: detectedPath
        )
    }

    static func fetchDiffOutput(
        source: GitDiffSessionContext.Source,
        ignoreWhitespace: Bool,
        hasHead: Bool,
        in repoDir: URL
    ) -> String {
        let wsFlags = ignoreWhitespace ? ["-w"] : []
        switch source {
        case .uncommittedAll:
            if hasHead {
                let res = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff", "HEAD"], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                return res.stdout
            } else {
                let staged = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff", "--cached"], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                let unstaged = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff"], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                return [staged.stdout, unstaged.stdout].filter { !$0.isEmpty }.joined(separator: "\n")
            }
        case .uncommittedFile(let relPath, let isUntracked):
            if isUntracked {
                let res = runGit(["--no-optional-locks", "diff", "--no-index"] + wsFlags + ["--", "/dev/null", relPath], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                return res.stdout
            } else if hasHead {
                let res = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff", "HEAD", "--", relPath], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                return res.stdout
            } else {
                let staged = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff", "--cached", "--", relPath], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                let unstaged = runGit(["--no-optional-locks", "-M"] + wsFlags + ["diff", "--", relPath], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
                return [staged.stdout, unstaged.stdout].filter { !$0.isEmpty }.joined(separator: "\n")
            }
        case .commit(let hash, _, let filePath):
            var args = ["--no-optional-locks", "-M"] + wsFlags + ["show", "--stat", "--patch", hash]
            if let filePath, !filePath.isEmpty {
                args.append(contentsOf: ["--", filePath])
            }
            let res = runGit(args, in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
            return res.stdout
        case .stash(let refName, _):
            let res = runGit(["--no-optional-locks", "-M"] + wsFlags + ["stash", "show", "-p", "--include-untracked", refName], in: repoDir, maxStdoutBytes: maxDiffOutputBytes)
            return res.stdout
        }
    }
}
