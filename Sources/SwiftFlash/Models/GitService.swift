import AppKit
@preconcurrency import CodeEditTextView
import Foundation

// MARK: - Concurrent, Deadlock-Free Git Runner & Parsers

struct GitPushTargetInfo: Equatable, Sendable {
    let localBranch: String
    let isDetached: Bool
    let upstreamRef: String?
    let remoteName: String?
    let remoteBranch: String?
    let remoteURLDisplay: String?
    let willSetUpstream: Bool
    let availableRemotes: [String]
    let aheadCommits: [GitCommitLogItem]
    let unavailableReasonKey: String?

    var displayTarget: String? {
        if let upstreamRef, !upstreamRef.isEmpty {
            return upstreamRef
        }
        if let remoteName, !remoteName.isEmpty, let remoteBranch, !remoteBranch.isEmpty {
            return "\(remoteName)/\(remoteBranch)"
        }
        return nil
    }

    var canPushDirectly: Bool {
        !isDetached && unavailableReasonKey == nil && displayTarget != nil
    }
}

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
    let ignoredPaths: Set<String>
    let pushTarget: GitPushTargetInfo?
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
    let ignoredPaths: Set<String>
    let upstream: String?

    init(
        branch: String,
        headOID: String,
        aheadCount: Int,
        behindCount: Int,
        changes: [GitChangedFileItem],
        hasUpstream: Bool,
        isDetached: Bool,
        ignoredPaths: Set<String>,
        upstream: String? = nil
    ) {
        self.branch = branch
        self.headOID = headOID
        self.aheadCount = aheadCount
        self.behindCount = behindCount
        self.changes = changes
        self.hasUpstream = hasUpstream
        self.isDetached = isDetached
        self.ignoredPaths = ignoredPaths
        self.upstream = upstream
    }
}

enum GitService {
    static let maxDiffOutputBytes = 2 * 1024 * 1024

    /// Enables global `--literal-pathspecs` automatically for exact file-scoped read-only
    /// `log`, `diff`, and `show` queries (including callers in `GitWorkflowService.swift`)
    /// when `--` is followed by explicit file path(s) rather than `.` / `./`.
    static func shouldImplicitlyUseLiteralPathspecs(for arguments: [String]) -> Bool {
        guard let dashDashIndex = arguments.firstIndex(of: "--") else { return false }
        let pathArgs = arguments[(dashDashIndex + 1)...]
        guard !pathArgs.isEmpty else { return false }
        if pathArgs.contains(where: { $0.isEmpty || $0 == "." || $0 == "./" }) {
            return false
        }

        var i = 0
        var subcommand: String?
        while i < dashDashIndex {
            let arg = arguments[i]
            if arg == "-C" || arg == "-c" || arg == "--git-dir" || arg == "--work-tree" || arg == "--namespace" {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            subcommand = arg
            break
        }

        guard let subcommand else { return false }
        switch subcommand {
        case "log", "diff", "show":
            return true
        default:
            return false
        }
    }

    static func effectiveGitArguments(_ arguments: [String], literalPathspecs: Bool = false) -> [String] {
        let useLiteral = literalPathspecs || shouldImplicitlyUseLiteralPathspecs(for: arguments)
        let prefixBeforeDashDash = arguments.firstIndex(of: "--").map { arguments[..<$0] } ?? arguments[...]
        guard useLiteral, !prefixBeforeDashDash.contains("--literal-pathspecs") else {
            return arguments
        }
        return ["--literal-pathspecs"] + arguments
    }

    static func runGit(
        _ arguments: [String],
        in directory: URL,
        literalPathspecs: Bool = false,
        stdinData: Data? = nil,
        maxStdoutBytes: Int? = nil,
        timeoutSeconds: TimeInterval = 20
    ) -> ProcessRunResult {
        let effectiveArgs = effectiveGitArguments(arguments, literalPathspecs: literalPathspecs)
        return ProcessRunner.run(
            executablePath: "/usr/bin/git",
            arguments: ["-C", directory.path] + effectiveArgs,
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

    static func stageFilesArguments(paths: [String]) -> [String] {
        ["add", "--"] + paths
    }

    static func unstageFilesArguments(paths: [String], hasHead: Bool) -> [String] {
        hasHead
            ? ["reset", "-q", "HEAD", "--"] + paths
            : ["rm", "--cached", "-q", "--"] + paths
    }

    static func stageFiles(
        _ paths: [String],
        in repoDir: URL,
        timeoutSeconds: TimeInterval = 20
    ) -> ProcessRunResult {
        var seen = Set<String>()
        let uniquePaths = paths.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniquePaths.isEmpty else {
            return ProcessRunResult(exitCode: 0, stdoutData: Data(), stderrData: Data(), timedOut: false)
        }
        return runGit(
            stageFilesArguments(paths: uniquePaths),
            in: repoDir,
            literalPathspecs: true,
            timeoutSeconds: timeoutSeconds
        )
    }

    static func unstageFiles(
        _ paths: [String],
        hasHead: Bool,
        in repoDir: URL,
        timeoutSeconds: TimeInterval = 20
    ) -> ProcessRunResult {
        var seen = Set<String>()
        let uniquePaths = paths.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniquePaths.isEmpty else {
            return ProcessRunResult(exitCode: 0, stdoutData: Data(), stderrData: Data(), timedOut: false)
        }
        return runGit(
            unstageFilesArguments(paths: uniquePaths, hasHead: hasHead),
            in: repoDir,
            literalPathspecs: true,
            timeoutSeconds: timeoutSeconds
        )
    }

    static func previewCleanUntrackedFile(
        relativePath: String,
        in repoDir: URL,
        timeoutSeconds: TimeInterval = 20
    ) -> ProcessRunResult {
        guard !relativePath.isEmpty else {
            return ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data("empty path".utf8), timedOut: false)
        }
        return runGit(
            ["clean", "-nd", "--", relativePath],
            in: repoDir,
            literalPathspecs: true,
            timeoutSeconds: timeoutSeconds
        )
    }

    static func discardFileChanges(
        relativePath: String,
        isUntracked: Bool,
        indexStatus: String,
        isStaged: Bool,
        in repoDir: URL,
        runCommand: ([String], URL, Bool) -> ProcessRunResult = { args, dir, literal in
            GitService.runGit(args, in: dir, literalPathspecs: literal)
        }
    ) -> ProcessRunResult {
        guard !relativePath.isEmpty else {
            return ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data("empty path".utf8), timedOut: false)
        }
        if isUntracked {
            return runCommand(["clean", "-fd", "--", relativePath], repoDir, true)
        } else if indexStatus == "A" {
            return runCommand(["rm", "-f", "--", relativePath], repoDir, true)
        } else {
            if isStaged {
                let resetRes = runCommand(["reset", "-q", "HEAD", "--", relativePath], repoDir, true)
                if resetRes.exitCode != 0 || resetRes.timedOut {
                    return resetRes
                }
            }
            return runCommand(["checkout", "--", relativePath], repoDir, true)
        }
    }

    /// Lightweight single-process status query (`git --no-optional-locks status --porcelain=v2 --branch -uall`)
    /// used for routine saves and FSEvents refreshes so saving a file spawns only 1 git process.
    static func fetchLightStatusSnapshot(in root: URL, knownTopLevel: URL? = nil) -> GitMetadataSnapshot? {
        let resolvedRoot = root.resolvingSymlinksInPath().standardized
        let topLevel: URL
        if let knownTopLevel {
            let resolvedTop = knownTopLevel.resolvingSymlinksInPath().standardized
            let topPrefix = resolvedTop.path == "/" ? "/" : resolvedTop.path + "/"
            guard resolvedRoot.path == resolvedTop.path || resolvedRoot.path.hasPrefix(topPrefix) else {
                return nil
            }
            topLevel = resolvedTop
        } else {
            let topLevelRes = runGit(["--no-optional-locks", "rev-parse", "--show-toplevel"], in: root, timeoutSeconds: 8)
            guard topLevelRes.exitCode == 0 else { return nil }
            let topStr = topLevelRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topStr.isEmpty else { return nil }
            topLevel = URL(fileURLWithPath: topStr).resolvingSymlinksInPath().standardized
        }
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain=v2", "--branch", "--ignored=matching", "-uall"],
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
            includesDetails: false,
            ignoredPaths: parsed.ignoredPaths,
            pushTarget: nil
        )
    }

    static func fetchMetadataSnapshot(in root: URL, includeDetails: Bool = true, knownTopLevel: URL? = nil) async -> GitMetadataSnapshot? {
        if !includeDetails, let knownTopLevel {
            if let fast = fetchLightStatusSnapshot(in: root, knownTopLevel: knownTopLevel) {
                return fast
            }
        }

        let topLevelRes = runGit(["--no-optional-locks", "rev-parse", "--show-toplevel"], in: root, timeoutSeconds: 8)
        guard topLevelRes.exitCode == 0 else { return nil }
        let topStr = topLevelRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topStr.isEmpty else { return nil }
        let repoTopLevel = URL(fileURLWithPath: topStr).resolvingSymlinksInPath().standardized

        if !includeDetails {
            return fetchLightStatusSnapshot(in: root, knownTopLevel: repoTopLevel)
        }

        async let statusAndPushTask: (GitPorcelainV2Result, GitPushTargetInfo) = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain=v2", "--branch", "--ignored=matching", "-uall"],
                in: repoTopLevel,
                timeoutSeconds: 12
            )
            let parsed = parsePorcelainV2(res.stdout, repoTopLevel: repoTopLevel)
            let (ahead, behind) = resolveAheadBehind(for: parsed, in: repoTopLevel)
            let status = GitPorcelainV2Result(
                branch: parsed.branch,
                headOID: parsed.headOID,
                aheadCount: ahead,
                behindCount: behind,
                changes: parsed.changes,
                hasUpstream: parsed.hasUpstream,
                isDetached: parsed.isDetached,
                ignoredPaths: parsed.ignoredPaths,
                upstream: parsed.upstream
            )
            let pushTarget = resolvePushTargetInfo(parsed: status, in: repoTopLevel)
            return (status, pushTarget)
        }.value

        async let worktreeTask = Task.detached(priority: .utility) {
            let res = runGit(["--no-optional-locks", "worktree", "list", "--porcelain"], in: repoTopLevel, timeoutSeconds: 8)
            return parseWorktrees(res.stdout, currentRepoPath: repoTopLevel.path)
        }.value

        async let branchTask = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "branch", "-a", "--format=%(refname)|%(refname:short)|%(HEAD)|%(objectname:short)|%(upstream:short)|%(upstream:track)"],
                in: repoTopLevel,
                timeoutSeconds: 8
            )
            return parseBranchesDetailed(res.stdout)
        }.value

        async let historyTask = Task.detached(priority: .utility) {
            let res = runGit(
                ["--no-optional-locks", "log", "-n", "40", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar"],
                in: repoTopLevel,
                timeoutSeconds: 10
            )
            return res.exitCode == 0 ? parseCommitHistory(res.stdout) : []
        }.value

        let ((statusV2, pushTarget), worktrees, branches, history) = await (
            statusAndPushTask,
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
            includesDetails: true,
            ignoredPaths: statusV2.ignoredPaths,
            pushTarget: pushTarget
        )
    }

    static func parsePorcelainV2(_ output: String, repoTopLevel: URL) -> GitPorcelainV2Result {
        var branch = "HEAD"
        var headOID = "(initial)"
        var ahead = 0
        var behind = 0
        var hasUpstream = false
        var upstream: String? = nil
        var isDetached = false
        var items: [GitChangedFileItem] = []
        var ignoredPaths = Set<String>()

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
                let rawUpstream = String(line.dropFirst("# branch.upstream ".count)).trimmingCharacters(in: .whitespaces)
                if !rawUpstream.isEmpty {
                    upstream = rawUpstream
                }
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
                let isConflicted = isUnmerged || x == "U" || y == "U"
                    || (x == "A" && y == "A") || (x == "D" && y == "D")
                let displayStatus: String
                if isConflicted {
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
                    displayStatus: displayStatus,
                    isConflicted: isConflicted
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
            } else if line.hasPrefix("! ") {
                var relPath = unquoteGitPath(String(line.dropFirst(2)))
                while relPath.hasSuffix("/") {
                    relPath.removeLast()
                }
                guard !relPath.isEmpty else { continue }
                ignoredPaths.insert(repoTopLevel.appendingPathComponent(relPath).standardized.path)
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
            isDetached: isDetached,
            ignoredPaths: ignoredPaths,
            upstream: upstream
        )
    }

    static func normalizedIgnoredPaths(_ paths: Set<String>, rootURL: URL) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardized.path
        let rawRoot = rootURL.standardized.path
        guard resolvedRoot != rawRoot else { return paths }
        let prefix = resolvedRoot == "/" ? "/" : resolvedRoot + "/"
        return Set(paths.map { path in
            if path == resolvedRoot { return rawRoot }
            if path.hasPrefix(prefix) {
                return rawRoot + "/" + path.dropFirst(prefix.count)
            }
            return path
        })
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

    // MARK: - Push Target Info & Safe Remote URL Formatting

    static func parseRemoteURLs(_ output: String) -> [String: String] {
        var pushURLs: [String: String] = [:]
        var fetchURLs: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count >= 2 else { continue }
            let name = parts[0]
            let url = parts[1]
            let kind = parts.count >= 3 ? parts[2].lowercased() : ""
            if kind.contains("push") {
                pushURLs[name] = url
            } else if fetchURLs[name] == nil {
                fetchURLs[name] = url
            }
        }
        var merged = fetchURLs
        for (name, url) in pushURLs {
            merged[name] = url
        }
        return merged
    }

    static func formatRemoteURLForDisplay(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var sanitized = GitErrorDiagnostics.redactSensitiveTokens(trimmed)
        if sanitized.hasSuffix(".git") {
            sanitized = String(sanitized.dropLast(4))
        }
        if let schemeRange = sanitized.range(of: "://") {
            var afterScheme = String(sanitized[schemeRange.upperBound...])
            if let atIdx = afterScheme.lastIndex(of: "@") {
                let hostPart = afterScheme[afterScheme.index(after: atIdx)...]
                if sanitized.lowercased().hasPrefix("ssh://") || afterScheme.hasPrefix("***:***@") {
                    afterScheme = String(hostPart)
                }
            }
            return afterScheme
        }
        // SCP-style SSH URL: git@github.com:owner/repo
        if let colonIdx = sanitized.firstIndex(of: ":"),
           let atIdx = sanitized[..<colonIdx].lastIndex(of: "@") {
            let host = sanitized[sanitized.index(after: atIdx)..<colonIdx]
            let path = sanitized[sanitized.index(after: colonIdx)...]
            if !host.isEmpty && !path.isEmpty && !host.contains("/") {
                return "\(host)/\(path)"
            }
        }
        return sanitized
    }

    static func splitUpstreamRef(_ upstream: String, remotes: [String]) -> (remoteName: String?, remoteBranch: String?) {
        let sortedRemotes = remotes.sorted { $0.count > $1.count }
        for remote in sortedRemotes {
            let prefix = remote + "/"
            if upstream.hasPrefix(prefix) {
                let branch = String(upstream.dropFirst(prefix.count))
                return (remote, branch.isEmpty ? nil : branch)
            }
        }
        if let slash = upstream.firstIndex(of: "/") {
            let r = String(upstream[..<slash])
            let b = String(upstream[upstream.index(after: slash)...])
            return (r.isEmpty ? nil : r, b.isEmpty ? nil : b)
        }
        return (nil, nil)
    }

    static func resolvePushTargetInfo(parsed: GitPorcelainV2Result, in repoDir: URL) -> GitPushTargetInfo {
        let remoteRes = runGit(["--no-optional-locks", "remote", "-v"], in: repoDir, timeoutSeconds: 6)
        let remoteURLMap = remoteRes.exitCode == 0 ? parseRemoteURLs(remoteRes.stdout) : [:]
        var remotes = Array(remoteURLMap.keys).sorted()
        if remotes.isEmpty {
            let namesRes = runGit(["--no-optional-locks", "remote"], in: repoDir, timeoutSeconds: 6)
            if namesRes.exitCode == 0 {
                remotes = namesRes.stdout
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .sorted()
            }
        }

        if parsed.isDetached || parsed.branch == "HEAD" {
            return GitPushTargetInfo(
                localBranch: parsed.branch,
                isDetached: true,
                upstreamRef: parsed.upstream,
                remoteName: nil,
                remoteBranch: nil,
                remoteURLDisplay: nil,
                willSetUpstream: false,
                availableRemotes: remotes,
                aheadCommits: [],
                unavailableReasonKey: "git.push.detachedHead"
            )
        }

        let upstreamRef = parsed.upstream
        let remoteName: String?
        let remoteBranch: String?
        let willSetUpstream: Bool
        var unavailableReasonKey: String? = nil

        if let upstreamRef, !upstreamRef.isEmpty {
            let split = splitUpstreamRef(upstreamRef, remotes: remotes)
            remoteName = split.remoteName
            remoteBranch = split.remoteBranch
            willSetUpstream = false
        } else if remotes.isEmpty {
            remoteName = nil
            remoteBranch = nil
            willSetUpstream = false
            unavailableReasonKey = "git.push.noRemote"
        } else if remotes.contains("origin") {
            remoteName = "origin"
            remoteBranch = parsed.branch
            willSetUpstream = true
        } else if remotes.count == 1, let only = remotes.first {
            remoteName = only
            remoteBranch = parsed.branch
            willSetUpstream = true
        } else {
            remoteName = nil
            remoteBranch = nil
            willSetUpstream = false
            unavailableReasonKey = "git.push.multipleRemotesNoUpstream"
        }

        let remoteURLDisplay = remoteName.flatMap { remoteURLMap[$0] }.map(formatRemoteURLForDisplay)

        var aheadCommits: [GitCommitLogItem] = []
        if parsed.headOID != "(initial)" {
            let logArgs: [String]?
            if let upstreamRef, !upstreamRef.isEmpty {
                logArgs = [
                    "--no-optional-locks", "log", "-n", "20",
                    "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                    "\(upstreamRef)..HEAD"
                ]
            } else if let remoteName, let remoteBranch {
                let candidateRef = "refs/remotes/\(remoteName)/\(remoteBranch)"
                let verify = runGit(["--no-optional-locks", "rev-parse", "--verify", "--quiet", candidateRef], in: repoDir, timeoutSeconds: 4)
                if verify.exitCode == 0 {
                    logArgs = [
                        "--no-optional-locks", "log", "-n", "20",
                        "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                        "\(candidateRef)..HEAD"
                    ]
                } else {
                    logArgs = [
                        "--no-optional-locks", "log", "-n", "20",
                        "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                        "HEAD", "--not", "--remotes"
                    ]
                }
            } else if parsed.aheadCount > 0 {
                logArgs = [
                    "--no-optional-locks", "log", "-n", "20",
                    "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%ar",
                    "HEAD", "--not", "--remotes"
                ]
            } else {
                logArgs = nil
            }
            if let logArgs {
                let logRes = runGit(logArgs, in: repoDir, timeoutSeconds: 6)
                if logRes.exitCode == 0 {
                    aheadCommits = parseCommitHistory(logRes.stdout)
                }
            }
        }

        return GitPushTargetInfo(
            localBranch: parsed.branch,
            isDetached: false,
            upstreamRef: upstreamRef,
            remoteName: remoteName,
            remoteBranch: remoteBranch,
            remoteURLDisplay: remoteURLDisplay,
            willSetUpstream: willSetUpstream,
            availableRemotes: remotes,
            aheadCommits: aheadCommits,
            unavailableReasonKey: unavailableReasonKey
        )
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

    /// Fetches unstaged (Index -> Working Tree) unified-zero diff hunks for a file.
    /// These hunks match the Index base required by `git apply --cached` (stageHunk) and
    /// `git apply -R` (revertHunk) without corrupting already-staged changes.
    static func fetchFileDiffHunks(for fileURL: URL, repoTopLevel: URL) -> [GitDiffHunk] {
        let stdTop = repoTopLevel.resolvingSymlinksInPath().standardized.path
        let stdFile = fileURL.resolvingSymlinksInPath().standardized.path
        let prefix = stdTop.hasSuffix("/") ? stdTop : stdTop + "/"
        guard stdFile.hasPrefix(prefix) else { return [] }
        let relPath = String(stdFile.dropFirst(prefix.count))
        return fetchUnstagedDiffHunks(relativePath: relPath, in: repoTopLevel)
    }

    static func fetchUnstagedDiffHunks(relativePath: String, in repoTopLevel: URL) -> [GitDiffHunk] {
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff", "-U0", "--", relativePath],
            in: repoTopLevel,
            literalPathspecs: true,
            maxStdoutBytes: maxDiffOutputBytes,
            timeoutSeconds: 8
        )
        guard res.exitCode == 0 else { return [] }
        return parseUnifiedZeroDiff(res.stdout)
    }

    static func fetchStagedDiffHunks(relativePath: String, in repoTopLevel: URL) -> [GitDiffHunk] {
        let res = runGit(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff", "-U0", "--cached", "--", relativePath],
            in: repoTopLevel,
            literalPathspecs: true,
            maxStdoutBytes: maxDiffOutputBytes,
            timeoutSeconds: 8
        )
        guard res.exitCode == 0 else { return [] }
        return parseUnifiedZeroDiff(res.stdout)
    }

    static func isHunkCurrent(_ hunk: GitDiffHunk, relativePath: String, in repoTopLevel: URL) -> Bool {
        let fresh = fetchUnstagedDiffHunks(relativePath: relativePath, in: repoTopLevel)
        return fresh.contains(hunk)
    }

    static func stageHunk(_ hunk: GitDiffHunk, relativePath: String, in repoTopLevel: URL) -> ProcessRunResult {
        guard isHunkCurrent(hunk, relativePath: relativePath, in: repoTopLevel) else {
            return ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data("stale hunk".utf8), timedOut: false)
        }
        let patch = hunk.buildSingleHunkPatch(relativePath: relativePath)
        return runGit(
            ["apply", "--cached", "--unidiff-zero", "-"],
            in: repoTopLevel,
            stdinData: Data(patch.utf8),
            timeoutSeconds: 10
        )
    }

    static func revertHunk(_ hunk: GitDiffHunk, relativePath: String, in repoTopLevel: URL) -> ProcessRunResult {
        guard isHunkCurrent(hunk, relativePath: relativePath, in: repoTopLevel) else {
            return ProcessRunResult(exitCode: 1, stdoutData: Data(), stderrData: Data("stale hunk".utf8), timedOut: false)
        }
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
            return gitChanges.filter { $0.isStaged && !$0.isConflicted }
        case .unstaged:
            return gitChanges.filter { $0.hasUnstagedChanges && !$0.isUntracked && !$0.isConflicted }
        case .untracked:
            return gitChanges.filter { $0.isUntracked }
        case .conflicts:
            return gitChanges.filter { $0.isConflicted }
        }
    }

    func verifiedGitRepoTopLevel() -> URL? {
        guard isGitRepository,
              let top = gitRepoTopLevel,
              gitRepoTopLevelOwnerRootPath == rootURL.standardized.path else {
            return nil
        }
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardized.path
        let resolvedTop = top.resolvingSymlinksInPath().standardized.path
        let prefix = resolvedTop == "/" ? "/" : resolvedTop + "/"
        guard resolvedRoot == resolvedTop || resolvedRoot.hasPrefix(prefix) else {
            return nil
        }
        return top
    }

    func resetGitState(for newRoot: URL, savingDraftFor previousRoot: URL? = nil) {
        if let previousRoot {
            let prevKey = previousRoot.standardized.path
            gitCommitDraftsByProject[prevKey] = (gitDraft.commitActionMode, gitDraft.commitMessage)
        }
        gitMetadataTask?.cancel()
        gitMetadataTask = nil
        cancelDraftCommitMessageGeneration()
        gitContextID &+= 1
        gitMetadataGeneration &+= 1
        isGitRepository = false
        gitRepoTopLevel = nil
        gitRepoTopLevelOwnerRootPath = nil
        gitBranch = "no-git"
        currentWorktreeName = newRoot.lastPathComponent
        gitWorktrees = []
        gitBranches = []
        gitChanges = []
        gitIgnoredPaths = []
        gitCommitHistory = []
        lastCommitSubject = ""
        lastCommitShortHash = ""
        gitAheadCount = 0
        gitBehindCount = 0
        gitPushTarget = nil
        let restored = gitCommitDraftsByProject[newRoot.standardized.path]
        gitDraft.commitActionMode = restored?.mode ?? .commitTracked
        setCommitMessageDraftProgrammatically(restored?.message ?? "")
        gitDraft.isGeneratingCommitMessage = false
        gitWorkflow.reset()
        onGitDiffUpdated?()
    }

    func refreshGitMetadata(includeDetails: Bool? = nil, completion: (@MainActor @Sendable () -> Void)? = nil) {
        gitMetadataTask?.cancel()
        gitMetadataGeneration &+= 1
        let expectedGen = gitMetadataGeneration
        let expectedContext = gitContextID
        let root = rootURL.standardized
        let expectedHistory = historyRequest
        let hasVerifiedTop = verifiedGitRepoTopLevel() != nil
        let shouldFetchDetails = includeDetails
            ?? (!hasVerifiedTop
                || (isSidebarVisible && sidebarMode == .git)
                || activeOverlay == .branchSwitcher
                || activeOverlay == .worktreeSwitcher)
        let knownTopLevel = verifiedGitRepoTopLevel()
        gitMetadataTask = Task.detached(priority: .utility) { [weak self] in
            let snapshot = await GitService.fetchMetadataSnapshot(
                in: root,
                includeDetails: shouldFetchDetails,
                knownTopLevel: knownTopLevel
            )
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == root.path,
                      self.gitContextID == expectedContext,
                      self.gitMetadataGeneration == expectedGen else {
                    return
                }
                guard let snapshot else {
                    self.isGitRepository = false
                    self.gitRepoTopLevel = nil
                    self.gitRepoTopLevelOwnerRootPath = nil
                    self.gitBranch = "no-git"
                    self.currentWorktreeName = root.lastPathComponent
                    self.gitWorktrees = []
                    self.gitBranches = []
                    self.gitChanges = []
                    if !self.gitIgnoredPaths.isEmpty {
                        self.gitIgnoredPaths = []
                    }
                    self.gitCommitHistory = []
                    self.lastCommitSubject = ""
                    self.lastCommitShortHash = ""
                    self.gitAheadCount = 0
                    self.gitBehindCount = 0
                    self.gitPushTarget = nil
                    self.onGitDiffUpdated?()
                    completion?()
                    return
                }
                self.isGitRepository = true
                self.gitRepoTopLevel = snapshot.repoTopLevel
                self.gitRepoTopLevelOwnerRootPath = root.path
                self.gitBranch = snapshot.branch
                self.gitChanges = snapshot.changes
                let normalizedIgnored = GitService.normalizedIgnoredPaths(snapshot.ignoredPaths, rootURL: root)
                if self.gitIgnoredPaths != normalizedIgnored {
                    self.gitIgnoredPaths = normalizedIgnored
                }
                self.gitAheadCount = snapshot.aheadCount
                self.gitBehindCount = snapshot.behindCount
                if snapshot.includesDetails {
                    self.currentWorktreeName = snapshot.currentWorktreeName
                    self.gitWorktrees = snapshot.worktrees
                    self.gitBranches = snapshot.branches
                    if self.historyRequest == expectedHistory, !self.gitWorkflow.isLoadingHistory,
                       self.gitWorkflow.historySearchQuery.isEmpty, self.gitWorkflow.historyFileFilterPath == nil {
                        self.gitCommitHistory = snapshot.commitHistory
                        self.gitWorkflow.historyHasMore = snapshot.commitHistory.count >= GitService.historyPageSize
                    }
                    self.lastCommitShortHash = snapshot.lastCommitShortHash
                    self.lastCommitSubject = snapshot.lastCommitSubject
                    self.gitPushTarget = snapshot.pushTarget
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
        let expectedContext = gitContextID
        let expectedDraftRevision = commitDraftRevision
        refreshGitMetadata(includeDetails: true) { [weak self] in
            guard let self,
                  self.rootURL.standardized.path == expectedRoot,
                  self.gitContextID == expectedContext,
                  self.commitDraftRevision == expectedDraftRevision,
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
        guard !name.isEmpty, let currentRoot = verifiedGitRepoTopLevel() else {
            if !name.isEmpty && isGitRepository {
                statusMessage = L10n("status.gitNotReady")
            }
            return
        }

        let sanitizedDirSuffix = name.replacingOccurrences(of: "/", with: "-")
        let baseRepoDir = gitWorktrees.first?.url ?? currentRoot
        let targetURL = baseRepoDir.deletingLastPathComponent()
            .appendingPathComponent("\(baseRepoDir.lastPathComponent)-\(sanitizedDirSuffix)")
            .standardized

        if FileManager.default.fileExists(atPath: targetURL.path) {
            switchProject(to: targetURL)
            statusMessage = L10n("status.openedWorktreeFormat", targetURL.lastPathComponent)
            return
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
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
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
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
        guard !trimmed.isEmpty, !isGitOperationInProgress, let currentRoot = verifiedGitRepoTopLevel() else {
            if !trimmed.isEmpty && isGitRepository && !isGitOperationInProgress {
                statusMessage = L10n("status.gitNotReady")
            }
            return
        }

        // B1: Protect unsaved editor buffers before switching branches.
        guard protectDirtyTabsBeforeGitCheckout() else { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let args: [String]
            if createNew {
                args = ["checkout", "-b", "--", trimmed]
            } else if isRemote {
                let localCandidate = trimmed.split(separator: "/", maxSplits: 1).last.map(String.init) ?? trimmed
                let checkLocal = GitService.runGit(["show-ref", "--verify", "--quiet", "refs/heads/\(localCandidate)"], in: currentRoot)
                if checkLocal.exitCode == 0 {
                    args = ["checkout", localCandidate]
                } else {
                    args = ["checkout", "-b", localCandidate, "--track", trimmed]
                }
            } else {
                args = ["checkout", trimmed]
            }

            let res = GitService.runGit(args, in: currentRoot, timeoutSeconds: 30)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.reloadWorkspace()
                    self.reloadUnmodifiedOpenTabs()
                    self.statusMessage = L10n("status.switchedBranchFormat", trimmed)
                    self.gitWorkflow.lastGitError = nil
                    self.dismissOverlay()
                } else {
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitCheckoutFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = msg
                }
            }
        }
    }

    func initializeGitRepository() {
        let currentRoot = rootURL.standardized
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(["init"], in: currentRoot)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == currentRoot.path,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.gitRepoTopLevel = nil
                    self.gitRepoTopLevelOwnerRootPath = nil
                    self.refreshGitMetadata(includeDetails: true)
                    self.statusMessage = L10n("status.initializedGitFormat", currentRoot.lastPathComponent)
                } else {
                    self.statusMessage = L10n("status.gitInitFailedFormat", res.stderr)
                }
            }
        }
    }

    func stageGitFile(_ item: GitChangedFileItem) {
        guard !item.relativePath.isEmpty else { return }
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        runGitMutation(
            GitService.stageFilesArguments(paths: [item.relativePath]),
            in: repoDir,
            literalPathspecs: true,
            successMessage: L10n("status.stagedFileFormat", item.fileName)
        )
    }

    func unstageGitFile(_ item: GitChangedFileItem) {
        guard !item.relativePath.isEmpty else { return }
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let hasHead = !lastCommitShortHash.isEmpty
        let args = GitService.unstageFilesArguments(paths: [item.relativePath], hasHead: hasHead)
        runGitMutation(
            args,
            in: repoDir,
            literalPathspecs: true,
            successMessage: L10n("status.unstagedFileFormat", item.fileName)
        )
    }

    func toggleStageGitFile(_ item: GitChangedFileItem) {
        if item.isStaged && !item.hasUnstagedChanges {
            unstageGitFile(item)
        } else {
            stageGitFile(item)
        }
    }

    func stageGitFiles(_ items: [GitChangedFileItem]) {
        guard !items.isEmpty, let repoDir = verifiedGitRepoTopLevel() else {
            if !items.isEmpty { statusMessage = L10n("status.gitNotReady") }
            return
        }
        var seen = Set<String>()
        let paths = items.map(\.relativePath).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        runGitMutation(
            GitService.stageFilesArguments(paths: paths),
            in: repoDir,
            literalPathspecs: true,
            successMessage: L10n("status.stagedAll")
        )
    }

    func unstageGitFiles(_ items: [GitChangedFileItem]) {
        guard !items.isEmpty, let repoDir = verifiedGitRepoTopLevel() else {
            if !items.isEmpty { statusMessage = L10n("status.gitNotReady") }
            return
        }
        var seen = Set<String>()
        let paths = items.map(\.relativePath).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        let hasHead = !lastCommitShortHash.isEmpty
        let args = GitService.unstageFilesArguments(paths: paths, hasHead: hasHead)
        runGitMutation(
            args,
            in: repoDir,
            literalPathspecs: true,
            successMessage: L10n("status.unstagedAll")
        )
    }

    func stageAllGitChanges(trackedOnly: Bool = false) {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let args = trackedOnly ? ["add", "-u"] : ["add", "-A"]
        let msg = trackedOnly ? L10n("status.stagedAllTracked") : L10n("status.stagedAll")
        runGitMutation(args, in: repoDir, successMessage: msg)
    }

    func unstageAllGitChanges() {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let hasHead = !lastCommitShortHash.isEmpty
        let args = hasHead ? ["reset", "-q", "HEAD"] : ["rm", "-r", "--cached", "-q", "."]
        runGitMutation(args, in: repoDir, successMessage: L10n("status.unstagedAll"))
    }

    func discardGitFileChanges(_ item: GitChangedFileItem) {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n("alert.discardFile.titleFormat", item.fileName)
        alert.informativeText = item.isUntracked
            ? L10n("alert.discardFile.untrackedMsg")
            : L10n("alert.discardFile.modifiedMsg")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.discard"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.discardFileChanges(
                relativePath: item.relativePath,
                isUntracked: item.isUntracked,
                indexStatus: item.indexStatus,
                isStaged: item.isStaged,
                in: repoDir
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 && !res.timedOut {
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
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n("alert.discardAll.title")
        alert.informativeText = L10n("alert.discardAll.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.discardAll"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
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
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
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

    @MainActor
    private final class CommitDraftRuntimeState {
        var revision: UInt64 = 0
        var activeGenerationTask: Task<Void, Never>?
        var configProvider: (@MainActor () -> CommitMessageAIConfig?)?
        var generatorHandler: (@Sendable (
            _ config: CommitMessageAIConfig,
            _ diffContext: String,
            _ preferredLocale: String,
            _ style: CommitMessageStyle,
            _ customPrompt: String
        ) async throws -> String)?
        var commitRunner: (@Sendable (
            _ mode: GitCommitActionMode,
            _ message: String,
            _ repoDir: URL
        ) async -> ProcessRunResult)?
    }

    private static var commitDraftRuntimeAssocKey: UInt8 = 0

    private var commitDraftRuntime: CommitDraftRuntimeState {
        if let existing = objc_getAssociatedObject(gitDraft, &Self.commitDraftRuntimeAssocKey) as? CommitDraftRuntimeState {
            return existing
        }
        let created = CommitDraftRuntimeState()
        objc_setAssociatedObject(gitDraft, &Self.commitDraftRuntimeAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    /// Monotonic revision incremented on user edits, explicit clears, project switches, and programmatic draft writes.
    var commitDraftRevision: UInt64 {
        commitDraftRuntime.revision
    }

    /// Injectable hooks for deterministic offline tests.
    var commitMessageConfigProvider: (@MainActor () -> CommitMessageAIConfig?)? {
        get { commitDraftRuntime.configProvider }
        set { commitDraftRuntime.configProvider = newValue }
    }

    var commitMessageGeneratorHandler: (@Sendable (
        _ config: CommitMessageAIConfig,
        _ diffContext: String,
        _ preferredLocale: String,
        _ style: CommitMessageStyle,
        _ customPrompt: String
    ) async throws -> String)? {
        get { commitDraftRuntime.generatorHandler }
        set { commitDraftRuntime.generatorHandler = newValue }
    }

    var commitGitRunner: (@Sendable (
        _ mode: GitCommitActionMode,
        _ message: String,
        _ repoDir: URL
    ) async -> ProcessRunResult)? {
        get { commitDraftRuntime.commitRunner }
        set { commitDraftRuntime.commitRunner = newValue }
    }

    /// Records a user edit to the commit message draft and advances `commitDraftRevision`.
    func updateCommitMessageDraft(_ newText: String) {
        guard gitDraft.commitMessage != newText else { return }
        commitDraftRuntime.revision &+= 1
        gitDraft.commitMessage = newText
    }

    /// Explicitly clears the commit message draft and advances `commitDraftRevision`.
    func clearCommitMessageDraft() {
        commitDraftRuntime.revision &+= 1
        gitDraft.commitMessage = ""
    }

    func setCommitMessageDraftProgrammatically(_ newText: String) {
        commitDraftRuntime.revision &+= 1
        gitDraft.commitMessage = newText
    }

    /// Cancels any in-flight AI commit message generation and invalidates its write-back token.
    func cancelDraftCommitMessageGeneration() {
        commitDraftRuntime.activeGenerationTask?.cancel()
        commitDraftRuntime.activeGenerationTask = nil
        gitDraftGeneration &+= 1
        gitDraft.isGeneratingCommitMessage = false
    }

    func commitGitChanges() {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let msg = gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.isEmpty && gitCommitActionMode != .amend {
            statusMessage = L10n("status.enterCommitMessage")
            return
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let expectedDraftRevision = commitDraftRevision
        let expectedDraftText = gitDraft.commitMessage
        let mode = gitCommitActionMode
        let customCommitRunner = commitDraftRuntime.commitRunner
        beginGitOperation()

        Task.detached(priority: .userInitiated) {
            let res: ProcessRunResult
            if let customCommitRunner {
                res = await customCommitRunner(mode, msg, repoDir)
            } else {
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
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    if self.commitDraftRevision == expectedDraftRevision
                        && self.gitDraft.commitMessage == expectedDraftText {
                        self.clearCommitMessageDraft()
                    }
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
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        guard !lastCommitShortHash.isEmpty else {
            statusMessage = L10n("status.noCommitToUndo")
            return
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let expectedDraftRevision = commitDraftRevision
        let expectedDraftText = gitDraft.commitMessage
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
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if resetRes.exitCode == 0 {
                    if self.commitDraftRevision == expectedDraftRevision
                        && self.gitDraft.commitMessage == expectedDraftText
                        && self.gitDraft.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !prevMessage.isEmpty {
                        self.setCommitMessageDraftProgrammatically(prevMessage)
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
        guard let repoDir = verifiedGitRepoTopLevel(), !gitDraft.isGeneratingCommitMessage else {
            if !gitDraft.isGeneratingCommitMessage && isGitRepository {
                statusMessage = L10n("status.gitNotReady")
            }
            return
        }

        let stagedItems = gitChanges.filter { $0.isStaged }
        let targetItems = stagedItems.isEmpty ? gitChanges : stagedItems
        guard !targetItems.isEmpty else {
            statusMessage = L10n("status.noChangesForDraft")
            return
        }

        let fallbackMessage = buildFallbackDraftCommitMessage(targetItems: targetItems)
        let resolvedConfig: CommitMessageAIConfig?
        if let customProvider = commitDraftRuntime.configProvider {
            resolvedConfig = customProvider()
        } else if AIAssistantSettings.shared.commitEnabled {
            resolvedConfig = CommitMessageSettingsStore.shared.resolvedConfig()
        } else {
            resolvedConfig = nil
        }

        guard let config = resolvedConfig else {
            setCommitMessageDraftProgrammatically(fallbackMessage)
            statusMessage = L10n("status.generatedDraft")
            return
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        gitDraftGeneration &+= 1
        let expectedDraftGen = gitDraftGeneration
        let expectedDraftRevision = commitDraftRevision
        let expectedDraftText = gitDraft.commitMessage
        let stagedOnly = !stagedItems.isEmpty
        let commitStyle = CommitMessageSettingsStore.shared.commitStyle
        let customPrompt = CommitMessageSettingsStore.shared.customPrompt
        let preferredLocale = LocalizationManager.shared.loadedLanguagePluginID.lowercased().contains("zh")
            ? "zh-CN"
            : "en"
        let customGenerator = commitDraftRuntime.generatorHandler

        gitDraft.isGeneratingCommitMessage = true
        statusMessage = L10n("status.generatingCommitFormat", config.model)

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let diffContext = CommitMessageGenerator.collectDiffContext(
                in: repoDir,
                stagedOnly: stagedOnly
            )
            if Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self,
                          self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext,
                          self.gitDraftGeneration == expectedDraftGen else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    self.commitDraftRuntime.activeGenerationTask = nil
                }
                return
            }

            do {
                let generated: String
                if let customGenerator {
                    generated = try await customGenerator(
                        config,
                        diffContext,
                        preferredLocale,
                        commitStyle,
                        customPrompt
                    )
                } else {
                    generated = try await CommitMessageGenerator.generate(
                        config: config,
                        diffContext: diffContext,
                        preferredLocale: preferredLocale,
                        style: commitStyle,
                        customPrompt: customPrompt
                    )
                }
                await MainActor.run { [weak self] in
                    guard let self,
                          self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext,
                          self.gitDraftGeneration == expectedDraftGen else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    self.commitDraftRuntime.activeGenerationTask = nil
                    if self.commitDraftRevision == expectedDraftRevision
                        && self.gitDraft.commitMessage == expectedDraftText {
                        self.setCommitMessageDraftProgrammatically(generated)
                        self.statusMessage = L10n("status.generatedAICommitFormat", config.model)
                    } else {
                        self.statusMessage = L10n("status.aiCommitSkippedDraftModified")
                    }
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    guard let self,
                          self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext,
                          self.gitDraftGeneration == expectedDraftGen else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    self.commitDraftRuntime.activeGenerationTask = nil
                }
            } catch {
                let errorDetail = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self,
                          self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext,
                          self.gitDraftGeneration == expectedDraftGen else { return }
                    self.gitDraft.isGeneratingCommitMessage = false
                    self.commitDraftRuntime.activeGenerationTask = nil
                    if self.commitDraftRevision == expectedDraftRevision
                        && self.gitDraft.commitMessage == expectedDraftText {
                        self.setCommitMessageDraftProgrammatically(fallbackMessage)
                        self.statusMessage = L10n("status.aiCommitFallbackFormat", errorDetail)
                    } else {
                        self.statusMessage = L10n("status.aiCommitSkippedDraftModified")
                    }
                }
            }
        }
        commitDraftRuntime.activeGenerationTask = task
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
        guard !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else {
            if !isGitOperationInProgress && isGitRepository {
                statusMessage = L10n("status.gitNotReady")
            }
            return
        }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let normalized = action.lowercased()
        let args: [String]
        let targetDisplay = gitPushTarget?.displayTarget
        let aheadCountSnapshot = gitAheadCount
        switch normalized {
        case "fetch":
            args = ["fetch", "--prune"]
        case "pull":
            args = ["pull"]
        case "push":
            if let pushTarget = gitPushTarget, let reasonKey = pushTarget.unavailableReasonKey {
                let msg = L10n(reasonKey)
                statusMessage = msg
                gitWorkflow.lastGitSuccess = nil
                gitWorkflow.lastGitError = msg
                gitWorkflow.lastGitErrorDetail = nil
                gitWorkflow.lastGitErrorCategory = pushTarget.availableRemotes.isEmpty ? .other : .noUpstream
                return
            }
            args = ["push"]
        default:
            return
        }

        beginGitOperation()
        gitWorkflow.lastGitError = nil
        gitWorkflow.lastGitErrorDetail = nil
        gitWorkflow.lastGitErrorCategory = nil
        gitWorkflow.lastGitSuccess = nil
        let runningMsg: String
        if normalized == "push", let targetDisplay {
            runningMsg = aheadCountSnapshot > 0
                ? L10n("git.push.runningCountFormat", aheadCountSnapshot, targetDisplay)
                : L10n("git.push.runningTargetFormat", targetDisplay)
        } else {
            runningMsg = L10n("status.runningGitFormat", normalized)
        }
        statusMessage = runningMsg
        gitWorkflow.activeRemoteOperationMessage = runningMsg

        Task.detached(priority: .userInitiated) {
            let finalArgs = normalized == "push"
                ? GitService.resolvePushArguments(in: repoDir)
                : args
            let res = GitService.runGit(finalArgs, in: repoDir, timeoutSeconds: 45)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                self.gitWorkflow.activeRemoteOperationMessage = nil
                if res.timedOut {
                    let msg = L10n("status.gitTimedOutFormat", normalized)
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = msg
                    self.gitWorkflow.lastGitErrorCategory = .timeout
                    self.gitWorkflow.lastGitErrorDetail = nil
                } else if res.exitCode == 0 {
                    if normalized == "pull" {
                        self.reloadWorkspace()
                        self.reloadUnmodifiedOpenTabs()
                    } else {
                        self.refreshGitMetadata(includeDetails: true)
                    }
                    let combined = (res.stdout + "\n" + res.stderr).lowercased()
                    let msg: String
                    if normalized == "push", let targetDisplay {
                        if combined.contains("everything up-to-date") {
                            msg = L10n("git.push.upToDateFormat", targetDisplay)
                        } else if aheadCountSnapshot > 0 {
                            msg = L10n("git.push.successCountFormat", aheadCountSnapshot, targetDisplay)
                        } else {
                            msg = L10n("git.push.successTargetFormat", targetDisplay)
                        }
                    } else {
                        msg = L10n("status.gitCompletedFormat", normalized)
                    }
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = nil
                    self.gitWorkflow.lastGitErrorDetail = nil
                    self.gitWorkflow.lastGitErrorCategory = nil
                    self.gitWorkflow.lastGitSuccess = msg
                } else {
                    let raw = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let classified = GitErrorDiagnostics.classify(raw.isEmpty ? res.stdout : raw, timedOut: res.timedOut)
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitFailedFormat")
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = msg
                    self.gitWorkflow.lastGitErrorCategory = classified.category
                    self.gitWorkflow.lastGitErrorDetail = classified.message.isEmpty ? nil : classified.message
                }
            }
        }
    }

    func openGitDiffInEditor(for item: GitChangedFileItem? = nil) {
        if let item {
            openStructuredDiffTab(
                key: "diff:\(item.relativePath)",
                title: "Diff: \(item.fileName)",
                source: .uncommittedFile(relativePath: item.relativePath, isUntracked: item.isUntracked)
            )
        } else {
            openStructuredDiffTab(
                key: "diff:uncommitted",
                title: "Git Diff",
                source: .uncommittedAll
            )
        }
    }

    func openGitCommitDiffInEditor(commitHash: String, shortHash: String, filePath: String? = nil) {
        guard !commitHash.isEmpty else { return }
        let suffix = filePath.map { ":\($0)" } ?? ""
        let label = filePath.map { "Commit \(shortHash) — \(($0 as NSString).lastPathComponent)" } ?? "Commit \(shortHash)"
        openStructuredDiffTab(
            key: "commit:\(commitHash)\(suffix)",
            title: label,
            source: .commit(hash: commitHash, shortHash: shortHash, filePath: filePath)
        )
    }

    func openVirtualDiffTab(key: String, title: String, content: String) {
        let displayContent = content.isEmpty ? "# No diff output\n" : content
        let targetPane: EditorPane = (isSplitEditorActive && focusedEditorPane == .secondary) ? .secondary : .primary
        let leavingTabID = focusedTabID
        let targetTabID: UUID
        if let existingIdx = openTabs.firstIndex(where: { $0.virtualKey == key }) {
            targetTabID = openTabs[existingIdx].id
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: targetTabID)
            openTabs[existingIdx].title = title
            openTabs[existingIdx].replaceBufferAndMarkSaved(displayContent)
            openTabs[existingIdx].language = .diff
            openTabs[existingIdx].externalReloadRevision += 1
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
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: tab.id)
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
        syncFindStateAfterTabOrFocusChange()
        statusMessage = title
        handlers(for: targetPane)?.focusEditor?()
    }

    private func runGitMutation(
        _ arguments: [String],
        in repoDir: URL,
        literalPathspecs: Bool = false,
        successMessage: String
    ) {
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(
                arguments,
                in: repoDir,
                literalPathspecs: literalPathspecs,
                timeoutSeconds: 20
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 && !res.timedOut {
                    self.refreshGitMetadata()
                    self.statusMessage = successMessage
                } else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.statusMessage = err.isEmpty ? L10n("status.gitOpFailed") : err
                }
            }
        }
    }

    // MARK: - Safe Git Hunk Revert (P0-05)

    enum GitHunkRevertPreflight: Equatable {
        case allowed(tabID: UUID, fileURL: URL, initialContent: String, initialContentVersion: UInt64, repoTopLevel: URL, relativePath: String)
        case blocked(reason: String)
    }

    func prepareGitHunkRevert(tabID: UUID, fileURL: URL) -> GitHunkRevertPreflight {
        guard let repoTop = verifiedGitRepoTopLevel() else {
            return .blocked(reason: L10n("status.gitNotReady"))
        }
        guard let tab = openTabs.first(where: { $0.id == tabID }),
              tab.virtualKey == nil,
              tab.url?.standardized.path == fileURL.standardized.path else {
            return .blocked(reason: L10n("status.gitOpFailed"))
        }
        if tab.isDeletedOnDisk {
            return .blocked(reason: L10n("status.externalFileDeletedFormat", tab.title))
        }
        if tab.hasExternalConflict || tab.isDirty || hasUnsavedEditElsewhere(for: fileURL) {
            return .blocked(reason: L10n("git.hunk.revertRequiresClean"))
        }
        let stdTop = repoTop.resolvingSymlinksInPath().standardized.path
        let stdFile = fileURL.resolvingSymlinksInPath().standardized.path
        let prefix = stdTop.hasSuffix("/") ? stdTop : stdTop + "/"
        guard stdFile.hasPrefix(prefix) else {
            return .blocked(reason: L10n("status.gitOpFailed"))
        }
        let relPath = String(stdFile.dropFirst(prefix.count))
        cancelAutoSave(for: tabID)
        return .allowed(
            tabID: tabID,
            fileURL: fileURL.standardized,
            initialContent: tab.content,
            initialContentVersion: tab.contentVersion,
            repoTopLevel: repoTop,
            relativePath: relPath
        )
    }

    func revertGitHunkSafely(
        hunk: GitDiffHunk,
        forTabID tabID: UUID,
        fileURL: URL,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let preflight = prepareGitHunkRevert(tabID: tabID, fileURL: fileURL)
        guard case let .allowed(targetTabID, targetFileURL, initialContent, initialContentVersion, repoTop, relPath) = preflight else {
            if case let .blocked(reason) = preflight {
                statusMessage = reason
            }
            completion?(false)
            return
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID

        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.revertHunk(hunk, relativePath: relPath, in: repoTop)
            }.value
            guard let self,
                  self.rootURL.standardized.path == expectedRoot,
                  self.gitContextID == expectedContext,
                  self.verifiedGitRepoTopLevel()?.path == repoTop.path else {
                completion?(false)
                return
            }
            guard res.exitCode == 0 else {
                let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                self.statusMessage = msg == "stale hunk"
                    ? L10n("git.hunk.stale")
                    : (msg.isEmpty ? L10n("status.gitOpFailed") : msg)
                self.onGitDiffUpdated?()
                completion?(false)
                return
            }

            guard let idx = self.openTabs.firstIndex(where: { $0.id == targetTabID }),
                  self.openTabs[idx].url?.standardized.path == targetFileURL.path else {
                self.refreshGitMetadata()
                self.onGitDiffUpdated?()
                completion?(true)
                return
            }

            // Preserve any new edits made while `git apply -R` was running.
            if self.openTabs[idx].isDirty
                || self.openTabs[idx].contentVersion != initialContentVersion
                || self.openTabs[idx].content != initialContent {
                self.openTabs[idx].hasExternalConflict = true
                self.cancelAutoSave(for: targetTabID)
                self.statusMessage = L10n("git.hunk.revertConcurrentEdit")
                self.refreshGitMetadata()
                self.onGitDiffUpdated?()
                completion?(true)
                return
            }

            if let data = try? Data(contentsOf: targetFileURL),
               let decoded = WorkspaceState.decodeTextFileWithEncoding(data) {
                let diskMeta = FileDiskSnapshot.capture(at: targetFileURL)
                let diskHash = WorkspaceState.sha256Digest(of: data)
                self.openTabs[idx].hadUTF8BOM = data.starts(with: SafeTextFileIO.utf8BOM)
                self.openTabs[idx].encoding = decoded.encoding
                self.openTabs[idx].lineEnding = LineEnding.detect(in: decoded.text)
                self.openTabs[idx].replaceBufferAndMarkSaved(
                    decoded.text,
                    diskSnapshot: diskMeta,
                    diskContentHash: diskHash
                )
                self.openTabs[idx].externalReloadRevision += 1
                for pane in [EditorPane.primary, .secondary] {
                    self.handlers(for: pane)?.syncBufferExternally?(targetTabID, decoded.text)
                }
                self.syncMarkdownPreviewIfOpen(forSourceURL: targetFileURL, content: decoded.text)
                if self.isProductionDefaults {
                    LSPManager.shared.notifyDocumentChanged(
                        url: targetFileURL,
                        language: self.openTabs[idx].language,
                        content: decoded.text,
                        workspaceRoot: self.rootURL
                    )
                }
                if targetTabID == self.focusedTabID {
                    self.refreshActiveDocumentSymbols()
                }
                self.syncFindStateAfterTabOrFocusChange()
            }
            self.statusMessage = L10n("git.hunk.reverted")
            self.refreshGitMetadata()
            self.onGitDiffUpdated?()
            completion?(true)
        }
    }
}
