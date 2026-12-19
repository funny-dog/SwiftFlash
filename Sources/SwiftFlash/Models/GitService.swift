import AppKit
import Foundation

// MARK: - Concurrent, Deadlock-Free Git Runner & Parsers

struct GitMetadataSnapshot: Sendable {
    let repoTopLevel: URL
    let branch: String
    let currentWorktreeName: String
    let worktrees: [GitWorktreeItem]
    let branches: [GitBranchItem]
    let changes: [GitChangedFileItem]
    let commitHistory: [GitCommitLogItem]
    let lastCommitShortHash: String
    let lastCommitSubject: String
    let aheadCount: Int
    let behindCount: Int
    let includesDetails: Bool
}

enum GitGutterLineKind: Equatable, Sendable {
    case added
    case modified
    case deleted
}

struct GitDiffHunk: Identifiable, Equatable, Sendable {
    var id: String { "\(oldStart),\(oldCount)->\(newStart),\(newCount)" }
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let headerLine: String
    let bodyLines: [String]

    var kind: GitGutterLineKind {
        if oldCount == 0 && newCount > 0 { return .added }
        if newCount == 0 && oldCount > 0 { return .deleted }
        return .modified
    }

    /// 0-based line indices in the current buffer corresponding to this hunk.
    var affectedNewLineIndices: ClosedRange<Int> {
        if newCount <= 0 {
            let anchor = max(0, newStart - 1)
            return anchor...anchor
        }
        let start = max(0, newStart - 1)
        return start...(start + newCount - 1)
    }

    func buildSingleHunkPatch(relativePath: String) -> String {
        var lines: [String] = [
            "diff --git a/\(relativePath) b/\(relativePath)",
            "--- a/\(relativePath)",
            "+++ b/\(relativePath)",
            headerLine
        ]
        lines.append(contentsOf: bodyLines)
        return lines.joined(separator: "\n") + "\n"
    }
}

struct GitPorcelainV2Result: Equatable, Sendable {
    let branch: String
    let headOID: String
    let aheadCount: Int
    let behindCount: Int
    let changes: [GitChangedFileItem]
    let hasUpstream: Bool
    let isDetached: Bool
}

enum GitService {
    static let maxDiffOutputBytes = 2 * 1024 * 1024

    static func runGit(
        _ arguments: [String],
        in directory: URL,
        stdinData: Data? = nil,
        maxStdoutBytes: Int? = nil,
        timeoutSeconds: TimeInterval = 20
    ) -> ProcessRunResult {
        ProcessRunner.run(
            executablePath: "/usr/bin/git",
            arguments: ["-C", directory.path] + arguments,
            environment: ToolchainEnvironment.augmentedEnvironment(
                extraVariables: [
                    "GIT_TERMINAL_PROMPT": "0",
                    "GCM_INTERACTIVE": "never",
                    "GIT_OPTIONAL_LOCKS": "0"
                ]
            ),
            stdinData: stdinData,
            maxStdoutBytes: maxStdoutBytes,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Lightweight single-process status query (`git --no-optional-locks status --porcelain=v2 --branch -uall`)
    /// used for routine saves and FSEvents refreshes so saving a file spawns only 1 git process.
    static func fetchLightStatusSnapshot(in root: URL, knownTopLevel: URL? = nil) -> GitMetadataSnapshot? {
        let topLevel = knownTopLevel ?? root.resolvingSymlinksInPath().standardized
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain=v2", "--branch", "-uall"],
            in: root,
            timeoutSeconds: 12
        )
        guard res.exitCode == 0 else { return nil }
        let parsed = parsePorcelainV2(res.stdout, repoTopLevel: topLevel)
        // Keep light status refreshes truly single-process; full refreshes resolve ahead/behind fallback.
        return GitMetadataSnapshot(
            repoTopLevel: topLevel,
            branch: parsed.branch,
            currentWorktreeName: parsed.branch,
            worktrees: [],
            branches: [],
            changes: parsed.changes,
            commitHistory: [],
            lastCommitShortHash: parsed.headOID == "(initial)" ? "" : String(parsed.headOID.prefix(7)),
            lastCommitSubject: "",
            aheadCount: parsed.aheadCount,
            behindCount: parsed.behindCount,
            includesDetails: false
        )
    }

    static func fetchMetadataSnapshot(in root: URL, includeDetails: Bool = true, knownTopLevel: URL? = nil) async -> GitMetadataSnapshot? {
        if !includeDetails, let knownTopLevel {
            return fetchLightStatusSnapshot(in: root, knownTopLevel: knownTopLevel)
        }

        let topLevelRes = runGit(["--no-optional-locks", "rev-parse", "--show-toplevel"], in: root, timeoutSeconds: 8)
        guard topLevelRes.exitCode == 0 else { return nil }
        let topStr = topLevelRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topStr.isEmpty else { return nil }
        let repoTopLevel = URL(fileURLWithPath: topStr).resolvingSymlinksInPath().standardized

        if !includeDetails {
            return fetchLightStatusSnapshot(in: root, knownTopLevel: repoTopLevel)
        }

        async let statusTask = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain=v2", "--branch", "-uall"],
                in: repoTopLevel,
                timeoutSeconds: 12
            )
            let parsed = parsePorcelainV2(res.stdout, repoTopLevel: repoTopLevel)
            let (ahead, behind) = resolveAheadBehind(for: parsed, in: repoTopLevel)
            return GitPorcelainV2Result(
                branch: parsed.branch,
                headOID: parsed.headOID,
                aheadCount: ahead,
                behindCount: behind,
                changes: parsed.changes,
                hasUpstream: parsed.hasUpstream,
                isDetached: parsed.isDetached
            )
        }.value

        async let worktreeTask = Task.detached(priority: .utility) {
            let res = runGit(["--no-optional-locks", "worktree", "list", "--porcelain"], in: repoTopLevel, timeoutSeconds: 8)
            return parseWorktrees(res.stdout, currentRepoPath: repoTopLevel.path)
        }.value

        async let branchTask = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "branch", "-a", "--format=%(refname)|%(refname:short)|%(HEAD)|%(objectname:short)"],
                in: repoTopLevel,
                timeoutSeconds: 8
            )
            return parseBranches(res.stdout)
        }.value

        async let historyTask = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "log", "-n", "40", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar"],
                in: repoTopLevel,
                timeoutSeconds: 10
            )
            return res.exitCode == 0 ? parseCommitHistory(res.stdout) : []
        }.value

        let (statusV2, worktrees, branches, history) = await (
            statusTask,
            worktreeTask,
            branchTask,
            historyTask
        )

        let currentBranch = statusV2.branch.isEmpty ? "HEAD" : statusV2.branch
        let resolvedWorktreeName: String = {
            if let activeWT = worktrees.first(where: { $0.isCurrent }) {
                if worktrees.first?.id == activeWT.id {
                    return activeWT.branch.isEmpty ? activeWT.name : activeWT.branch
                }
                return activeWT.name
            }
            return currentBranch
        }()

        return GitMetadataSnapshot(
            repoTopLevel: repoTopLevel,
            branch: currentBranch,
            currentWorktreeName: resolvedWorktreeName,
            worktrees: worktrees,
            branches: branches,
            changes: statusV2.changes,
            commitHistory: history,
            lastCommitShortHash: history.first?.shortHash ?? (statusV2.headOID == "(initial)" ? "" : String(statusV2.headOID.prefix(7))),
            lastCommitSubject: history.first?.subject ?? "",
            aheadCount: statusV2.aheadCount,
            behindCount: statusV2.behindCount,
            includesDetails: true
        )
    }

    static func parsePorcelainV2(_ output: String, repoTopLevel: URL) -> GitPorcelainV2Result {
        var branch = "HEAD"
        var headOID = "(initial)"
        var ahead = 0
        var behind = 0
        var hasUpstream = false
        var isDetached = false
        var items: [GitChangedFileItem] = []

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("# branch.oid ") {
                headOID = String(line.dropFirst("# branch.oid ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("# branch.head ") {
                let rawHead = String(line.dropFirst("# branch.head ".count)).trimmingCharacters(in: .whitespaces)
                if rawHead == "(detached)" {
                    isDetached = true
                    branch = headOID == "(initial)" ? "HEAD" : String(headOID.prefix(7))
                } else if !rawHead.isEmpty {
                    branch = rawHead
                }
            } else if line.hasPrefix("# branch.upstream ") {
                hasUpstream = true
            } else if line.hasPrefix("# branch.ab ") {
                hasUpstream = true
                let parts = line.dropFirst("# branch.ab ".count).split(whereSeparator: { $0.isWhitespace })
                for token in parts {
                    if token.hasPrefix("+"), let n = Int(token.dropFirst()) {
                        ahead = n
                    } else if token.hasPrefix("-"), let n = Int(token.dropFirst()) {
                        behind = n
                    }
                }
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") || line.hasPrefix("u ") {
                let isRename = line.hasPrefix("2 ")
                let isUnmerged = line.hasPrefix("u ")
                let fieldCount = isUnmerged ? 10 : (isRename ? 9 : 8)
                let fields = line.split(separator: " ", maxSplits: fieldCount, omittingEmptySubsequences: false)
                guard fields.count > fieldCount else { continue }
                let xy = String(fields[1])
                let x = xy.first.map { $0 == "." ? " " : String($0) } ?? " "
                let y = xy.dropFirst().first.map { $0 == "." ? " " : String($0) } ?? " "
                var rawPath = String(fields[fieldCount])
                if isRename, let tabIdx = rawPath.firstIndex(of: "\t") {
                    rawPath = String(rawPath[..<tabIdx])
                }
                let relPath = unquoteGitPath(rawPath)
                let isStaged = x != " " && x != "!"
                let hasUnstaged = y != " " && y != "!"
                let displayStatus: String
                if isUnmerged || x == "U" || y == "U" {
                    displayStatus = "!"
                } else if y != " " {
                    displayStatus = y
                } else {
                    displayStatus = x
                }
                let fileURL = repoTopLevel.appendingPathComponent(relPath)
                items.append(GitChangedFileItem(
                    id: relPath,
                    url: fileURL,
                    relativePath: relPath,
                    fileName: (relPath as NSString).lastPathComponent,
                    indexStatus: x,
                    worktreeStatus: y,
                    isStaged: isStaged,
                    hasUnstagedChanges: hasUnstaged,
                    isUntracked: false,
                    displayStatus: displayStatus
                ))
            } else if line.hasPrefix("? ") {
                let relPath = unquoteGitPath(String(line.dropFirst(2)))
                let fileURL = repoTopLevel.appendingPathComponent(relPath)
                items.append(GitChangedFileItem(
                    id: relPath,
                    url: fileURL,
                    relativePath: relPath,
                    fileName: (relPath as NSString).lastPathComponent,
                    indexStatus: "?",
                    worktreeStatus: "?",
                    isStaged: false,
                    hasUnstagedChanges: true,
                    isUntracked: true,
                    displayStatus: "?"
                ))
            }
        }

        if branch == "(detached)" {
            isDetached = true
            branch = headOID == "(initial)" ? "HEAD" : String(headOID.prefix(7))
        }
        return GitPorcelainV2Result(
            branch: branch,
            headOID: headOID,
            aheadCount: ahead,
            behindCount: behind,
            changes: items,
            hasUpstream: hasUpstream,
            isDetached: isDetached
        )
    }

    static func parseAheadBehindCounts(_ output: String) -> (ahead: Int, behind: Int)? {
        let parts = output
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2,
              let ahead = Int(parts[0]),
              let behind = Int(parts[1]) else {
            return nil
        }
        return (ahead, behind)
    }

    /// When a branch has no explicit upstream tracking branch configured (common after
    /// manual remote setup or newly created local branches), fall back to comparing
    /// against `origin/<branch>` (or any other remote's matching branch), and finally
    /// against commits not yet reachable from any remote ref.
    static func resolveAheadBehind(for parsed: GitPorcelainV2Result, in repoDir: URL) -> (ahead: Int, behind: Int) {
        if parsed.hasUpstream {
            return (parsed.aheadCount, parsed.behindCount)
        }
        guard !parsed.isDetached,
              parsed.headOID != "(initial)",
              !parsed.branch.isEmpty,
              parsed.branch != "HEAD" else {
            return (parsed.aheadCount, parsed.behindCount)
        }

        let originRef = "refs/remotes/origin/\(parsed.branch)"
        let originRes = runGit(
            ["--no-optional-locks", "rev-list", "--left-right", "--count", "HEAD...\(originRef)"],
            in: repoDir,
            timeoutSeconds: 6
        )
        if originRes.exitCode == 0, let counts = parseAheadBehindCounts(originRes.stdout) {
            return counts
        }

        let remotesRes = runGit(["--no-optional-locks", "remote"], in: repoDir, timeoutSeconds: 6)
        guard remotesRes.exitCode == 0 else {
            return (parsed.aheadCount, parsed.behindCount)
        }
        let remotes = remotesRes.stdout
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !remotes.isEmpty else {
            return (0, 0)
        }

        for remote in remotes where remote != "origin" {
            let remoteRef = "refs/remotes/\(remote)/\(parsed.branch)"
            let res = runGit(
                ["--no-optional-locks", "rev-list", "--left-right", "--count", "HEAD...\(remoteRef)"],
                in: repoDir,
                timeoutSeconds: 6
            )
            if res.exitCode == 0, let counts = parseAheadBehindCounts(res.stdout) {
                return counts
            }
        }

        // Branch has no remote counterpart yet: count commits not on any remote ref.
        let unpushedRes = runGit(
            ["--no-optional-locks", "rev-list", "--count", "HEAD", "--not", "--remotes"],
            in: repoDir,
            timeoutSeconds: 6
        )
        if unpushedRes.exitCode == 0,
           let count = Int(unpushedRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return (max(0, count), 0)
        }
        return (parsed.aheadCount, parsed.behindCount)
    }

    static func resolveCurrentBranchName(in repoDir: URL) -> String? {
        let res = runGit(
            ["--no-optional-locks", "symbolic-ref", "--short", "-q", "HEAD"],
            in: repoDir,
            timeoutSeconds: 6
        )
        guard res.exitCode == 0 else { return nil }
        let name = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func resolvePushArguments(for branch: String? = nil, in repoDir: URL) -> [String] {
        let upstreamRes = runGit(
            ["--no-optional-locks", "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            in: repoDir,
            timeoutSeconds: 6
        )
        if upstreamRes.exitCode == 0,
           !upstreamRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ["push"]
        }
        // Prefer live symbolic-ref so detached HEAD hashes or stale UI state never get pushed with -u.
        guard let resolvedBranch = resolveCurrentBranchName(in: repoDir) else {
            return ["push"]
        }
        let remotesRes = runGit(["--no-optional-locks", "remote"], in: repoDir, timeoutSeconds: 6)
        guard remotesRes.exitCode == 0 else {
            return ["push"]
        }
        let remotes = remotesRes.stdout
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let targetRemote: String
        if remotes.contains("origin") {
            targetRemote = "origin"
        } else if remotes.count == 1, let only = remotes.first {
            targetRemote = only
        } else {
            return ["push"]
        }
        return ["push", "-u", "--", targetRemote, resolvedBranch]
    }

    // MARK: - Gutter Unified-Zero Diff Hunks & Virtual Diff Jump

    private static let hunkHeaderRegex = try! NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
    )

    static func parseUnifiedZeroDiff(_ diffOutput: String) -> [GitDiffHunk] {
        guard !diffOutput.isEmpty else { return [] }
        let lines = diffOutput.components(separatedBy: "\n")
        var hunks: [GitDiffHunk] = []

        var curOldStart = 0
        var curOldCount = 0
        var curNewStart = 0
        var curNewCount = 0
        var curHeader: String?
        var curBody: [String] = []

        func flushHunk() {
            if let header = curHeader {
                hunks.append(GitDiffHunk(
                    oldStart: curOldStart,
                    oldCount: curOldCount,
                    newStart: curNewStart,
                    newCount: curNewCount,
                    headerLine: header,
                    bodyLines: curBody
                ))
                curHeader = nil
                curBody = []
            }
        }

        for line in lines {
            if line.hasPrefix("@@ ") {
                flushHunk()
                let ns = line as NSString
                let full = NSRange(location: 0, length: ns.length)
                if let m = hunkHeaderRegex.firstMatch(in: line, range: full) {
                    curOldStart = Int(ns.substring(with: m.range(at: 1))) ?? 0
                    curOldCount = m.range(at: 2).location != NSNotFound ? (Int(ns.substring(with: m.range(at: 2))) ?? 1) : 1
                    curNewStart = Int(ns.substring(with: m.range(at: 3))) ?? 0
                    curNewCount = m.range(at: 4).location != NSNotFound ? (Int(ns.substring(with: m.range(at: 4))) ?? 1) : 1
                    curHeader = line
                }
            } else if curHeader != nil {
                if line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix("\\") || line.hasPrefix(" ") {
                    curBody.append(line)
                } else if line.hasPrefix("diff --git ") {
                    flushHunk()
                }
            }
        }
        flushHunk()
        return hunks
    }

    static func fetchFileDiffHunks(for fileURL: URL, repoTopLevel: URL) -> [GitDiffHunk] {
        let stdTop = repoTopLevel.resolvingSymlinksInPath().standardized.path
        let stdFile = fileURL.resolvingSymlinksInPath().standardized.path
        let prefix = stdTop.hasSuffix("/") ? stdTop : stdTop + "/"
        guard stdFile.hasPrefix(prefix) else { return [] }
        let relPath = String(stdFile.dropFirst(prefix.count))

        var res = runGit(
            ["--no-optional-locks", "diff", "-U0", "HEAD", "--", relPath],
            in: repoTopLevel,
            maxStdoutBytes: maxDiffOutputBytes,
            timeoutSeconds: 8
        )
        if res.exitCode != 0 {
            res = runGit(
                ["--no-optional-locks", "diff", "-U0", "--", relPath],
                in: repoTopLevel,
                maxStdoutBytes: maxDiffOutputBytes,
                timeoutSeconds: 8
            )
        }
        guard res.exitCode == 0 else { return [] }
        return parseUnifiedZeroDiff(res.stdout)
    }

    static func stageHunk(_ hunk: GitDiffHunk, relativePath: String, in repoTopLevel: URL) -> ProcessRunResult {
        let patch = hunk.buildSingleHunkPatch(relativePath: relativePath)
        return runGit(
            ["apply", "--cached", "--unidiff-zero", "-"],
            in: repoTopLevel,
            stdinData: Data(patch.utf8),
            timeoutSeconds: 10
        )
    }

    static func revertHunk(_ hunk: GitDiffHunk, relativePath: String, in repoTopLevel: URL) -> ProcessRunResult {
        let patch = hunk.buildSingleHunkPatch(relativePath: relativePath)
        return runGit(
            ["apply", "-R", "--unidiff-zero", "-"],
            in: repoTopLevel,
            stdinData: Data(patch.utf8),
            timeoutSeconds: 10
        )
    }

    /// Resolves a line inside a unified diff buffer back to its source file URL and 1-based line number.
    static func parseDiffSourceLocation(
        in diffText: String,
        atLineIndex targetLineIndex: Int,
        repoTopLevel: URL
    ) -> ParsedOutputLocation? {
        let lines = diffText.components(separatedBy: "\n")
        guard targetLineIndex >= 0, targetLineIndex < lines.count else { return nil }

        var currentFileRelPath: String?
        var currentNewLine: Int?

        for idx in 0...targetLineIndex {
            let line = lines[idx]
            if line.hasPrefix("+++ b/") {
                currentFileRelPath = unquoteGitPath(String(line.dropFirst("+++ b/".count)))
                currentNewLine = nil
            } else if line.hasPrefix("+++ ") {
                let raw = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                if raw != "/dev/null" {
                    currentFileRelPath = unquoteGitPath(raw)
                }
                currentNewLine = nil
            } else if line.hasPrefix("@@ ") {
                let ns = line as NSString
                let full = NSRange(location: 0, length: ns.length)
                if let m = hunkHeaderRegex.firstMatch(in: line, range: full),
                   let start = Int(ns.substring(with: m.range(at: 3))) {
                    currentNewLine = max(1, start)
                    if idx == targetLineIndex, let rel = currentFileRelPath {
                        let url = repoTopLevel.appendingPathComponent(rel).standardized
                        if FileManager.default.fileExists(atPath: url.path) {
                            return ParsedOutputLocation(url: url, line: max(1, start), column: 1)
                        }
                    }
                }
            } else if let lineNum = currentNewLine {
                if idx == targetLineIndex {
                    guard let rel = currentFileRelPath else { return nil }
                    let url = repoTopLevel.appendingPathComponent(rel).standardized
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return ParsedOutputLocation(url: url, line: max(1, lineNum), column: 1)
                }
                if line.hasPrefix("+") || line.hasPrefix(" ") {
                    currentNewLine = lineNum + 1
                }
            }
        }

        if let rel = currentFileRelPath {
            let url = repoTopLevel.appendingPathComponent(rel).standardized
            if FileManager.default.fileExists(atPath: url.path) {
                return ParsedOutputLocation(url: url, line: max(1, currentNewLine ?? 1), column: 1)
            }
        }
        return nil
    }

    static func parseWorktrees(_ output: String, currentRepoPath: String) -> [GitWorktreeItem] {
        var items: [GitWorktreeItem] = []
        let blocks = output.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard !lines.isEmpty else { continue }

            var path: String?
            var head = ""
            var branch = ""
            var isDetached = false

            for line in lines {
                if line.hasPrefix("worktree ") {
                    path = String(line.dropFirst("worktree ".count))
                } else if line.hasPrefix("HEAD ") {
                    head = String(line.dropFirst("HEAD ".count).prefix(7))
                } else if line.hasPrefix("branch refs/heads/") {
                    branch = String(line.dropFirst("branch refs/heads/".count))
                } else if line.hasPrefix("branch ") {
                    branch = String(line.dropFirst("branch ".count))
                } else if line == "detached" {
                    isDetached = true
                }
            }

            guard let path else { continue }
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized
            let isCurrent = (url.path == currentRepoPath)
            let displayBranch = isDetached ? (head.isEmpty ? "detached" : head) : branch
            items.append(
                GitWorktreeItem(
                    id: url.path,
                    url: url,
                    name: url.lastPathComponent,
                    branch: displayBranch,
                    commitShort: head,
                    isCurrent: isCurrent,
                    isDetached: isDetached
                )
            )
        }
        return items
    }

    static func parseBranches(_ output: String) -> [GitBranchItem] {
        var branches: [GitBranchItem] = []
        var seen = Set<String>()
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { continue }
            let fullRef = parts[0]
            let shortName = parts[1]
            let headFlag = parts[2]
            let commitShort = parts[3]

            if fullRef.hasSuffix("/HEAD") || shortName == "origin" { continue }
            let isRemote = fullRef.hasPrefix("refs/remotes/")
            let key = "\(isRemote ? "R" : "L"):\(shortName)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            branches.append(
                GitBranchItem(
                    id: key,
                    name: shortName,
                    isCurrent: headFlag == "*",
                    isCheckedOutElsewhere: headFlag == "+",
                    isRemote: isRemote,
                    commitShort: commitShort
                )
            )
        }
        return branches
    }

    static func parseGitStatus(_ output: String, repoTopLevel: URL) -> [GitChangedFileItem] {
        var items: [GitChangedFileItem] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            guard line.count >= 4 else { continue }

            let x = String(line.prefix(1))
            let y = String(line.dropFirst(1).prefix(1))
            var relPath = String(line.dropFirst(3))

            if (x == "R" || x == "C"), let range = relPath.range(of: " -> ") {
                relPath = String(relPath[range.upperBound...])
            }
            relPath = unquoteGitPath(relPath)

            let isUntracked = (x == "?" && y == "?")
            let isStaged = !isUntracked && x != " " && x != "!"
            let hasUnstagedChanges = isUntracked || (y != " " && y != "!")

            let displayStatus: String
            if isUntracked {
                displayStatus = "?"
            } else if x == "U" || y == "U" {
                displayStatus = "!"
            } else if y != " " {
                displayStatus = y
            } else {
                displayStatus = x
            }

            let fileURL = repoTopLevel.appendingPathComponent(relPath)
            let fileName = (relPath as NSString).lastPathComponent
            items.append(
                GitChangedFileItem(
                    id: relPath,
                    url: fileURL,
                    relativePath: relPath,
                    fileName: fileName,
                    indexStatus: x,
                    worktreeStatus: y,
                    isStaged: isStaged,
                    hasUnstagedChanges: hasUnstagedChanges,
                    isUntracked: isUntracked,
                    displayStatus: displayStatus
                )
            )
        }
        return items
    }

    static func unquoteGitPath(_ raw: String) -> String {
        guard raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 else { return raw }
        let inner = String(raw.dropFirst().dropLast())
        var result = ""
        result.reserveCapacity(inner.count)
        var escaped = false
        for ch in inner {
            if escaped {
                switch ch {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "t": result.append("\t")
                case "n": result.append("\n")
                default:
                    result.append("\\")
                    result.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    static func parseCommitHistory(_ output: String) -> [GitCommitLogItem] {
        var items: [GitCommitLogItem] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = String(rawLine).components(separatedBy: "\u{1F}")
            guard parts.count >= 5 else { continue }
            items.append(
                GitCommitLogItem(
                    id: parts[0],
                    hash: parts[0],
                    shortHash: parts[1],
                    subject: parts[2],
                    author: parts[3],
                    relativeDate: parts[4]
                )
            )
        }
        return items
    }
}

// MARK: - WorkspaceState Git Integration

extension WorkspaceState {
    var filteredGitChanges: [GitChangedFileItem] {
        switch gitChangeFilter {
        case .all:
            return gitChanges
        case .staged:
            return gitChanges.filter { $0.isStaged }
        case .unstaged:
            return gitChanges.filter { $0.hasUnstagedChanges && !$0.isUntracked }
        case .untracked:
            return gitChanges.filter { $0.isUntracked }
        }
    }

    func refreshGitMetadata(includeDetails: Bool? = nil, completion: (@MainActor @Sendable () -> Void)? = nil) {
        gitMetadataTask?.cancel()
        let root = rootURL.standardized
        let shouldFetchDetails = includeDetails
            ?? ((isSidebarVisible && sidebarMode == .git)
                || activeOverlay == .branchSwitcher
                || activeOverlay == .worktreeSwitcher)
        let knownTopLevel = gitRepoTopLevel
        gitMetadataTask = Task.detached(priority: .utility) {
            let snapshot = await GitService.fetchMetadataSnapshot(
                in: root,
                includeDetails: shouldFetchDetails,
                knownTopLevel: knownTopLevel
            )
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self, self.rootURL.standardized.path == root.path else { return }
                guard let snapshot else {
                    self.isGitRepository = false
                    self.gitRepoTopLevel = nil
                    self.gitBranch = "no-git"
                    self.currentWorktreeName = root.lastPathComponent
                    self.gitWorktrees = []
                    self.gitBranches = []
                    self.gitChanges = []
                    self.gitCommitHistory = []
                    self.lastCommitSubject = ""
                    self.lastCommitShortHash = ""
                    self.gitAheadCount = 0
                    self.gitBehindCount = 0
                    self.onGitDiffUpdated?()
                    completion?()
                    return
                }
                self.isGitRepository = true
                self.gitRepoTopLevel = snapshot.repoTopLevel
                self.gitBranch = snapshot.branch
                self.gitChanges = snapshot.changes
                self.gitAheadCount = snapshot.aheadCount
                self.gitBehindCount = snapshot.behindCount
                if snapshot.includesDetails {
                    self.currentWorktreeName = snapshot.currentWorktreeName
                    self.gitWorktrees = snapshot.worktrees
                    self.gitBranches = snapshot.branches
                    self.gitCommitHistory = snapshot.commitHistory
                    self.lastCommitShortHash = snapshot.lastCommitShortHash
                    self.lastCommitSubject = snapshot.lastCommitSubject
                } else {
                    if self.currentWorktreeName.isEmpty || self.currentWorktreeName == "main" {
                        self.currentWorktreeName = snapshot.branch
                    }
                    if self.lastCommitShortHash.isEmpty {
                        self.lastCommitShortHash = snapshot.lastCommitShortHash
                    }
                }
                self.onGitDiffUpdated?()
                completion?()
            }
        }
    }

    func ensureGitPanelVisible() {
        gitPanelTab = .changes
        if let onEnsureSidebarModeAction {
            onEnsureSidebarModeAction(.git)
        } else {
            sidebarMode = .git
            isSidebarVisible = true
            refreshGitMetadata()
        }
    }

    func triggerAICommitDraftFromHeader() {
        gitPanelTab = .changes
        if let onEnsureSidebarModeAction {
            onEnsureSidebarModeAction(.git)
        } else {
            sidebarMode = .git
            isSidebarVisible = true
        }
        guard !gitDraft.isGeneratingCommitMessage else { return }
        let draftEmpty = gitDraft.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !gitChanges.isEmpty {
            refreshGitMetadata(includeDetails: true)
            if draftEmpty {
                generateDraftCommitMessage()
            }
            return
        }
        let expectedRoot = rootURL.standardized.path
        refreshGitMetadata(includeDetails: true) { [weak self] in
            guard let self,
                  self.rootURL.standardized.path == expectedRoot,
                  !self.gitDraft.isGeneratingCommitMessage,
                  !self.gitChanges.isEmpty,
                  self.gitDraft.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            self.generateDraftCommitMessage()
        }
    }

    func switchWorktree(to item: GitWorktreeItem) {
        switchProject(to: item.url)
        statusMessage = L10n("status.worktreeSwitchedFormat", item.name, item.branch)
    }

    func createAndSwitchWorktree(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        guard !name.isEmpty, isGitRepository else { return }

        let sanitizedDirSuffix = name.replacingOccurrences(of: "/", with: "-")
        let baseRepoDir = gitWorktrees.first?.url ?? rootURL
        let targetURL = baseRepoDir.deletingLastPathComponent()
            .appendingPathComponent("\(baseRepoDir.lastPathComponent)-\(sanitizedDirSuffix)")
            .standardized

        if FileManager.default.fileExists(atPath: targetURL.path) {
            switchProject(to: targetURL)
            statusMessage = L10n("status.openedWorktreeFormat", targetURL.lastPathComponent)
            return
        }

        let currentRoot = rootURL.standardized
        let hasLocalBranch = gitBranches.contains { !$0.isRemote && $0.name == name }
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let args: [String] = hasLocalBranch
                ? ["worktree", "add", targetURL.path, name]
                : ["worktree", "add", "-b", name, targetURL.path]
            let res = GitService.runGit(args, in: currentRoot, timeoutSeconds: 30)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == currentRoot.path else { return }
                if res.exitCode == 0 {
                    self.switchProject(to: targetURL)
                    self.statusMessage = L10n("status.createdWorktreeFormat", targetURL.lastPathComponent, name)
                } else {
                    let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = msg.isEmpty ? L10n("status.failedWorktree") : msg
                }
            }
        }
    }

    func switchGitBranch(to branchName: String, createNew: Bool = false, isRemote: Bool = false) {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isGitRepository else { return }

        let currentRoot = rootURL.standardized
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let args: [String]
            if createNew {
                args = ["checkout", "-b", trimmed]
            } else if isRemote {
                let localCandidate = trimmed.split(separator: "/", maxSplits: 1).last.map(String.init) ?? trimmed
                let checkLocal = GitService.runGit(["show-ref", "--verify", "--quiet", "refs/heads/\(localCandidate)"], in: currentRoot)
                if checkLocal.exitCode == 0 {
                    args = ["checkout", localCandidate]
                } else {
                    args = ["checkout", "--track", trimmed]
                }
            } else {
                args = ["checkout", trimmed]
            }

            let res = GitService.runGit(args, in: currentRoot, timeoutSeconds: 30)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == currentRoot.path else { return }
                if res.exitCode == 0 {
                    self.reloadWorkspace()
                    self.reloadUnmodifiedOpenTabs()
                    self.statusMessage = L10n("status.switchedBranchFormat", trimmed)
                    self.dismissOverlay()
                } else {
                    let errMsg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = errMsg.isEmpty ? L10n("status.gitCheckoutFailed") : errMsg
                }
            }
        }
    }

    func initializeGitRepository() {
        let currentRoot = rootURL.standardized
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(["init"], in: currentRoot)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == currentRoot.path else { return }
                if res.exitCode == 0 {
                    self.refreshGitMetadata()
                    self.statusMessage = L10n("status.initializedGitFormat", currentRoot.lastPathComponent)
                } else {
                    self.statusMessage = L10n("status.gitInitFailedFormat", res.stderr)
                }
            }
        }
    }

    func stageGitFile(_ item: GitChangedFileItem) {
        guard isGitRepository else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        runGitMutation(["add", "--", item.relativePath], in: repoDir, successMessage: L10n("status.stagedFileFormat", item.fileName))
    }

    func unstageGitFile(_ item: GitChangedFileItem) {
        guard isGitRepository else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        let hasHead = !lastCommitShortHash.isEmpty
        let args = hasHead
            ? ["reset", "-q", "HEAD", "--", item.relativePath]
            : ["rm", "--cached", "-q", "--", item.relativePath]
        runGitMutation(args, in: repoDir, successMessage: L10n("status.unstagedFileFormat", item.fileName))
    }

    func toggleStageGitFile(_ item: GitChangedFileItem) {
        if item.isStaged && !item.hasUnstagedChanges {
            unstageGitFile(item)
        } else {
            stageGitFile(item)
        }
    }

    func stageGitFiles(_ items: [GitChangedFileItem]) {
        guard isGitRepository, !items.isEmpty else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        var seen = Set<String>()
        let paths = items.map(\.relativePath).filter { seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        runGitMutation(["add", "--"] + paths, in: repoDir, successMessage: L10n("status.stagedAll"))
    }

    func unstageGitFiles(_ items: [GitChangedFileItem]) {
        guard isGitRepository, !items.isEmpty else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        var seen = Set<String>()
        let paths = items.map(\.relativePath).filter { seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        let hasHead = !lastCommitShortHash.isEmpty
        let args = hasHead
            ? ["reset", "-q", "HEAD", "--"] + paths
            : ["rm", "--cached", "-q", "--"] + paths
        runGitMutation(args, in: repoDir, successMessage: L10n("status.unstagedAll"))
    }

    func stageAllGitChanges(trackedOnly: Bool = false) {
        guard isGitRepository else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        let args = trackedOnly ? ["add", "-u"] : ["add", "-A"]
        let msg = trackedOnly ? L10n("status.stagedAllTracked") : L10n("status.stagedAll")
        runGitMutation(args, in: repoDir, successMessage: msg)
    }

    func unstageAllGitChanges() {
        guard isGitRepository else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        let hasHead = !lastCommitShortHash.isEmpty
        let args = hasHead ? ["reset", "-q", "HEAD"] : ["rm", "-r", "--cached", "-q", "."]
        runGitMutation(args, in: repoDir, successMessage: L10n("status.unstagedAll"))
    }

    func discardGitFileChanges(_ item: GitChangedFileItem) {
        guard isGitRepository else { return }
        let alert = NSAlert()
        alert.messageText = L10n("alert.discardFile.titleFormat", item.fileName)
        alert.informativeText = item.isUntracked
            ? L10n("alert.discardFile.untrackedMsg")
            : L10n("alert.discardFile.modifiedMsg")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.discard"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res: ProcessRunResult
            if item.isUntracked {
                res = GitService.runGit(["clean", "-fd", "--", item.relativePath], in: repoDir)
            } else if item.indexStatus == "A" {
                res = GitService.runGit(["rm", "-f", "--", item.relativePath], in: repoDir)
            } else {
                if item.isStaged {
                    _ = GitService.runGit(["reset", "-q", "HEAD", "--", item.relativePath], in: repoDir)
                }
                res = GitService.runGit(["checkout", "--", item.relativePath], in: repoDir)
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                if res.exitCode == 0 {
                    self.reloadWorkspace()
                    self.reloadUnmodifiedOpenTabs()
                    self.statusMessage = L10n("status.discardedFileFormat", item.fileName)
                } else {
                    let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = msg.isEmpty ? L10n("status.failedDiscardFileFormat", item.fileName) : msg
                }
            }
        }
    }

    func discardAllUnstagedGitChanges() {
        guard isGitRepository else { return }
        let alert = NSAlert()
        alert.messageText = L10n("alert.discardAll.title")
        alert.informativeText = L10n("alert.discardAll.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.discardAll"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        let hasHead = !lastCommitShortHash.isEmpty
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let checkoutRes: ProcessRunResult? = hasHead
                ? GitService.runGit(["checkout", "--", "."], in: repoDir)
                : nil
            let cleanRes = GitService.runGit(["clean", "-fd"], in: repoDir)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                let checkoutOK = (checkoutRes?.exitCode ?? 0) == 0
                if checkoutOK && cleanRes.exitCode == 0 {
                    self.reloadWorkspace()
                    self.reloadUnmodifiedOpenTabs()
                    self.statusMessage = L10n("status.discardedAll")
                } else {
                    let msg = ((checkoutRes?.stderr ?? "") + " " + cleanRes.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = msg.isEmpty ? L10n("status.failedDiscardAll") : msg
                }
            }
        }
    }

    func commitGitChanges() {
        guard isGitRepository else { return }
        let msg = gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.isEmpty && gitCommitActionMode != .amend {
            statusMessage = L10n("status.enterCommitMessage")
            return
        }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        let mode = gitCommitActionMode
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let res: ProcessRunResult
            switch mode {
            case .commitTracked:
                res = GitService.runGit(["commit", "-a", "-m", msg], in: repoDir, timeoutSeconds: 30)
            case .commitStaged:
                res = GitService.runGit(["commit", "-m", msg], in: repoDir, timeoutSeconds: 30)
            case .commitAll:
                let addRes = GitService.runGit(["add", "-A"], in: repoDir, timeoutSeconds: 30)
                if addRes.exitCode != 0 {
                    res = addRes
                } else {
                    res = GitService.runGit(["commit", "-m", msg], in: repoDir, timeoutSeconds: 30)
                }
            case .amend:
                if msg.isEmpty {
                    res = GitService.runGit(["commit", "--amend", "--no-edit"], in: repoDir, timeoutSeconds: 30)
                } else {
                    res = GitService.runGit(["commit", "--amend", "-m", msg], in: repoDir, timeoutSeconds: 30)
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                if res.exitCode == 0 {
                    self.gitCommitMessage = ""
                    self.refreshGitMetadata()
                    let summary = msg.components(separatedBy: .newlines).first ?? mode.rawValue
                    self.statusMessage = L10n("status.committedFormat", summary.isEmpty ? L10n("status.amended") : summary)
                } else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    let combined = !err.isEmpty ? err : out
                    self.statusMessage = combined.isEmpty ? L10n("status.commitFailed") : combined
                }
            }
        }
    }

    func uncommitLastGitCommit() {
        guard isGitRepository, !lastCommitShortHash.isEmpty else {
            statusMessage = L10n("status.noCommitToUndo")
            return
        }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let prevMsgRes = GitService.runGit(["log", "-1", "--pretty=format:%B"], in: repoDir)
            let prevMessage = prevMsgRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            let hasParent = GitService.runGit(["rev-parse", "--verify", "--quiet", "HEAD~1"], in: repoDir).exitCode == 0
            let resetRes = hasParent
                ? GitService.runGit(["reset", "--soft", "HEAD~1"], in: repoDir)
                : GitService.runGit(["update-ref", "-d", "HEAD"], in: repoDir)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                if resetRes.exitCode == 0 {
                    if self.gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !prevMessage.isEmpty {
                        self.gitCommitMessage = prevMessage
                    }
                    self.refreshGitMetadata()
                    self.statusMessage = L10n("status.uncommittedLast")
                } else {
                    let err = resetRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = err.isEmpty ? L10n("status.failedUndoCommit") : err
                }
            }
        }
    }

    func generateDraftCommitMessage() {
        guard isGitRepository, !gitDraft.isGeneratingCommitMessage else { return }

        let stagedItems = gitChanges.filter { $0.isStaged }
        let targetItems = stagedItems.isEmpty ? gitChanges : stagedItems
        guard !targetItems.isEmpty else {
            statusMessage = L10n("status.noChangesForDraft")
            return
        }

        let fallbackMessage = buildFallbackDraftCommitMessage(targetItems: targetItems)
        guard let config = CommitMessageSettingsStore.shared.resolvedConfig() else {
            gitCommitMessage = fallbackMessage
            statusMessage = L10n("status.generatedDraft")
            return
        }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        let stagedOnly = !stagedItems.isEmpty
        let preferredLocale = LocalizationManager.shared.loadedLanguagePluginID.lowercased().contains("zh")
            ? "zh-CN"
            : "en"

        gitDraft.isGeneratingCommitMessage = true
        statusMessage = L10n("status.generatingCommitFormat", config.model)

        Task.detached(priority: .userInitiated) {
            let diffContext = CommitMessageGenerator.collectDiffContext(
                in: repoDir,
                stagedOnly: stagedOnly
            )
            do {
                let generated = try await CommitMessageGenerator.generate(
                    config: config,
                    diffContext: diffContext,
                    preferredLocale: preferredLocale
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    guard self.rootURL.standardized.path == expectedRoot else { return }
                    self.gitCommitMessage = generated
                    self.statusMessage = L10n("status.generatedAICommitFormat", config.model)
                }
            } catch {
                let errorDetail = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    guard self.rootURL.standardized.path == expectedRoot else { return }
                    self.gitCommitMessage = fallbackMessage
                    self.statusMessage = L10n("status.aiCommitFallbackFormat", errorDetail)
                }
            }
        }
    }

    private func buildFallbackDraftCommitMessage(targetItems: [GitChangedFileItem]) -> String {
        if targetItems.count == 1, let only = targetItems.first {
            let verb: String
            let prefix: String
            if only.isUntracked || only.indexStatus == "A" {
                prefix = "feat"
                verb = "add"
            } else if only.displayStatus == "D" {
                prefix = "chore"
                verb = "remove"
            } else {
                prefix = "chore"
                verb = "update"
            }
            return "\(prefix): \(verb) \(only.fileName)"
        }
        let names = targetItems.prefix(2).map(\.fileName).joined(separator: ", ")
        let suffix = targetItems.count > 2 ? " and \(targetItems.count - 2) more files" : ""
        let details = targetItems.prefix(8).map { "- \($0.displayStatus): \($0.relativePath)" }.joined(separator: "\n")
        return "chore: update \(names)\(suffix)\n\n\(details)"
    }

    func performGitRemoteAction(_ action: String) {
        guard isGitRepository, !isGitOperationInProgress else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        let normalized = action.lowercased()
        let args: [String]
        switch normalized {
        case "fetch":
            args = ["fetch", "--prune"]
        case "pull":
            args = ["pull"]
        case "push":
            args = ["push"]
        default:
            return
        }

        beginGitOperation()
        statusMessage = L10n("status.runningGitFormat", normalized)

        Task.detached(priority: .userInitiated) {
            let finalArgs = normalized == "push"
                ? GitService.resolvePushArguments(in: repoDir)
                : args
            let res = GitService.runGit(finalArgs, in: repoDir, timeoutSeconds: 45)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                if res.timedOut {
                    self.statusMessage = L10n("status.gitTimedOutFormat", normalized)
                } else if res.exitCode == 0 {
                    if normalized == "pull" {
                        self.reloadWorkspace()
                        self.reloadUnmodifiedOpenTabs()
                    } else {
                        self.refreshGitMetadata()
                    }
                    self.statusMessage = L10n("status.gitCompletedFormat", normalized)
                } else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = err.isEmpty ? L10n("status.gitFailedFormat", normalized) : err
                }
            }
        }
    }

    func openGitDiffInEditor(for item: GitChangedFileItem? = nil) {
        guard isGitRepository else {
            statusMessage = L10n("git.notARepo.title")
            return
        }

        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path
        let hasHead = !lastCommitShortHash.isEmpty
        let snapshotChanges = gitChanges

        Task.detached(priority: .userInitiated) {
            var diffChunks: [String] = []
            if let item {
                if item.isUntracked {
                    let res = GitService.runGit(["--no-optional-locks", "diff", "--no-index", "--", "/dev/null", item.relativePath], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !res.stdout.isEmpty { diffChunks.append(res.stdout) }
                } else if hasHead {
                    let res = GitService.runGit(["--no-optional-locks", "diff", "HEAD", "--", item.relativePath], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !res.stdout.isEmpty { diffChunks.append(res.stdout) }
                } else {
                    let staged = GitService.runGit(["--no-optional-locks", "diff", "--cached", "--", item.relativePath], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    let unstaged = GitService.runGit(["--no-optional-locks", "diff", "--", item.relativePath], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !staged.stdout.isEmpty { diffChunks.append(staged.stdout) }
                    if !unstaged.stdout.isEmpty { diffChunks.append(unstaged.stdout) }
                }
            } else {
                if hasHead {
                    let res = GitService.runGit(["--no-optional-locks", "diff", "HEAD"], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !res.stdout.isEmpty { diffChunks.append(res.stdout) }
                } else {
                    let staged = GitService.runGit(["--no-optional-locks", "diff", "--cached"], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    let unstaged = GitService.runGit(["--no-optional-locks", "diff"], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !staged.stdout.isEmpty { diffChunks.append(staged.stdout) }
                    if !unstaged.stdout.isEmpty { diffChunks.append(unstaged.stdout) }
                }

                for untracked in snapshotChanges where untracked.isUntracked {
                    // Cap untracked diff size so binary files don't blow up editor memory.
                    let fileSize = (try? untracked.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard fileSize <= 1_000_000 else { continue }
                    let res = GitService.runGit(["--no-optional-locks", "diff", "--no-index", "--", "/dev/null", untracked.relativePath], in: repoDir, maxStdoutBytes: GitService.maxDiffOutputBytes)
                    if !res.stdout.isEmpty { diffChunks.append(res.stdout) }
                }
            }

            let combined = diffChunks.joined(separator: "\n")
            await MainActor.run { [weak self] in
                guard let self, self.rootURL.standardized.path == expectedRoot else { return }
                if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.statusMessage = item == nil ? L10n("status.noUncommittedDiff") : L10n("status.noFileDiffFormat", item!.fileName)
                    return
                }
                let key = item.map { "diff:\($0.relativePath)" } ?? "diff:uncommitted"
                let title = item.map { "Diff: \($0.fileName)" } ?? "Git Diff"
                self.openVirtualDiffTab(key: key, title: title, content: combined)
            }
        }
    }

    func openGitCommitDiffInEditor(commitHash: String, shortHash: String) {
        guard isGitRepository, !commitHash.isEmpty else { return }
        let repoDir = gitRepoTopLevel ?? rootURL
        let expectedRoot = rootURL.standardized.path

        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(
                ["--no-optional-locks", "show", "--stat", "--patch", commitHash],
                in: repoDir,
                maxStdoutBytes: GitService.maxDiffOutputBytes,
                timeoutSeconds: 20
            )
            await MainActor.run { [weak self] in
                guard let self, self.rootURL.standardized.path == expectedRoot else { return }
                if res.exitCode == 0, !res.stdout.isEmpty {
                    self.openVirtualDiffTab(
                        key: "commit:\(commitHash)",
                        title: "Commit \(shortHash)",
                        content: res.stdout
                    )
                } else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = err.isEmpty ? L10n("status.failedLoadCommitFormat", shortHash) : err
                }
            }
        }
    }

    func openVirtualDiffTab(key: String, title: String, content: String) {
        let displayContent = content.isEmpty ? "# No diff output\n" : content
        let targetPane: EditorPane = (isSplitEditorActive && focusedEditorPane == .secondary) ? .secondary : .primary
        let targetTabID: UUID
        if let existingIdx = openTabs.firstIndex(where: { $0.virtualKey == key }) {
            openTabs[existingIdx].title = title
            openTabs[existingIdx].replaceBufferAndMarkSaved(displayContent)
            openTabs[existingIdx].language = .diff
            openTabs[existingIdx].externalReloadRevision += 1
            targetTabID = openTabs[existingIdx].id
        } else {
            let tab = EditorTab(
                id: UUID(),
                url: nil,
                virtualKey: key,
                title: title,
                content: displayContent,
                savedContent: displayContent,
                language: .diff
            )
            openTabs.append(tab)
            targetTabID = tab.id
        }
        if targetPane == .secondary {
            secondaryTabID = targetTabID
            focusedEditorPane = .secondary
        } else {
            activeTabID = targetTabID
            focusedEditorPane = .primary
        }
        statusMessage = title
        handlers(for: targetPane)?.focusEditor?()
    }

    private func runGitMutation(_ arguments: [String], in repoDir: URL, successMessage: String) {
        let expectedRoot = rootURL.standardized.path
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(arguments, in: repoDir, timeoutSeconds: 20)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot else { return }
                if res.exitCode == 0 {
                    self.refreshGitMetadata()
                    self.statusMessage = successMessage
                } else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = err.isEmpty ? L10n("status.gitOpFailed") : err
                }
            }
        }
    }
}
