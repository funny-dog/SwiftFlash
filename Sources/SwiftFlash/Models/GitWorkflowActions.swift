import AppKit
import Foundation

extension WorkspaceState {
    // MARK: - B1: Branch Protection & Management

    func protectDirtyTabsBeforeGitCheckout() -> Bool {
        let dirtyTabs = openTabs.filter { $0.virtualKey == nil && $0.isDirty }
        guard !dirtyTabs.isEmpty else { return true }
        let title = dirtyTabs.count == 1
            ? L10n("alert.saveChanges.titleFormat", dirtyTabs[0].title)
            : L10n("alert.unsavedFiles.titleFormat", dirtyTabs.count)
        let decision = promptUnsavedDecision(title: title, message: L10n("git.branch.unsavedWarning"))
        switch decision {
        case .save:
            for tab in dirtyTabs {
                if !saveTab(id: tab.id) { return false }
            }
            return true
        case .dontSave:
            return true
        case .cancel:
            return false
        }
    }

    func createGitBranch(named rawName: String, startPoint: String? = nil, checkout: Bool = true) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }
        if checkout && !protectDirtyTabsBeforeGitCheckout() { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            var args = checkout ? ["checkout", "-b", name] : ["branch", name]
            if let startPoint, !startPoint.isEmpty {
                args.append(startPoint)
            }
            let res = GitService.runGit(args, in: repoDir, timeoutSeconds: 20)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.refreshGitMetadata(includeDetails: true)
                    self.statusMessage = L10n(checkout ? "git.branch.createdAndSwitchedFormat" : "git.branch.createdFormat", name)
                    self.gitWorkflow.lastGitError = nil
                    if checkout { self.dismissOverlay() }
                } else {
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitOpFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = msg
                }
            }
        }
    }

    func renameGitBranch(oldName: String, newName rawNew: String) {
        let newName = rawNew.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldName.isEmpty, !newName.isEmpty, oldName != newName,
              !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(["branch", "-m", "--", oldName, newName], in: repoDir, timeoutSeconds: 15)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.refreshGitMetadata(includeDetails: true)
                    self.statusMessage = L10n("git.branch.renamedFormat", oldName, newName)
                } else {
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitOpFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.lastGitError = msg
                }
            }
        }
    }

    func deleteGitBranch(_ branch: GitBranchItem, force: Bool = false) {
        guard !branch.isRemote else { return }
        guard !branch.isCurrent else {
            statusMessage = L10n("git.branch.cannotDeleteCurrent")
            return
        }
        guard !branch.isCheckedOutElsewhere else {
            statusMessage = L10n("git.error.checkedOutInWorktree")
            return
        }
        guard !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let flag = force ? "-D" : "-d"
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            let res = GitService.runGit(["branch", flag, "--", branch.name], in: repoDir, timeoutSeconds: 15)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.refreshGitMetadata(includeDetails: true)
                    self.statusMessage = L10n("git.branch.deletedFormat", branch.name)
                } else {
                    let classified = GitErrorDiagnostics.classify(res.stderr)
                    if !force && classified.category == .unmergedBranch {
                        self.promptForceDeleteUnmergedBranch(branch)
                    } else {
                        let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitOpFailed")
                        self.statusMessage = msg
                        self.gitWorkflow.lastGitError = msg
                    }
                }
            }
        }
    }

    private func promptForceDeleteUnmergedBranch(_ branch: GitBranchItem) {
        let alert = NSAlert()
        alert.messageText = L10n("git.branch.unmergedTitleFormat", branch.name)
        alert.informativeText = L10n("git.branch.unmergedMessage")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("git.branch.forceDelete"))
        alert.addButton(withTitle: L10n("common.cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            deleteGitBranch(branch, force: true)
        }
    }

    // MARK: - B2: Git Stash Management

    func refreshGitStashes() {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            gitWorkflow.stashes = []
            return
        }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        stashRequest &+= 1
        let request = stashRequest
        gitWorkflow.isLoadingStashes = true
        Task.detached(priority: .utility) {
            let list = GitService.fetchStashList(in: repoDir)
            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                guard self.stashRequest == request else { return }
                self.gitWorkflow.stashes = list
                self.gitWorkflow.isLoadingStashes = false
            }
        }
    }

    func createGitStash(message: String, includeUntracked: Bool) {
        guard !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            var args = ["stash", "push"]
            if includeUntracked { args.append("-u") }
            if !trimmed.isEmpty { args.append(contentsOf: ["-m", trimmed]) }
            let res = GitService.runGit(args, in: repoDir, timeoutSeconds: 20)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.reloadWorkspace()
                    self.reloadUnmodifiedOpenTabs()
                    self.refreshGitStashes()
                    self.statusMessage = L10n("git.stash.created")
                    self.gitWorkflow.stashError = nil
                } else {
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitOpFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.stashError = msg
                }
            }
        }
    }

    func openGitStashDiff(_ item: GitStashItem) {
        let source: GitDiffSessionContext.Source = .stash(refName: item.refName, hash: item.hash)
        openStructuredDiffTab(key: "stash:\(item.hash)", title: "Stash: \(item.refName)", source: source)
    }

    func applyGitStash(_ item: GitStashItem, pop: Bool) {
        guard !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            guard GitService.verifyStashIdentity(item, in: repoDir) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.endGitOperation()
                    guard self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext else { return }
                    let msg = L10n("git.stash.identityMismatch")
                    self.statusMessage = msg
                    self.gitWorkflow.stashError = msg
                    self.refreshGitStashes()
                }
                return
            }
            // Run `stash apply` first when popping so a conflict NEVER deletes the stash entry!
            let applyRes = GitService.runGit(["stash", "apply", item.refName], in: repoDir, timeoutSeconds: 20)
            var dropFailedMessage: String? = nil
            if applyRes.exitCode == 0 && pop {
                let dropRes = GitService.runGit(["stash", "drop", item.refName], in: repoDir, timeoutSeconds: 15)
                if dropRes.exitCode != 0 {
                    dropFailedMessage = GitErrorDiagnostics.redactSensitiveTokens(dropRes.stderr)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                self.reloadWorkspace()
                self.reloadUnmodifiedOpenTabs()
                self.refreshGitStashes()
                if applyRes.exitCode != 0 {
                    let msg = pop
                        ? L10n("git.stash.popConflictKept")
                        : GitErrorDiagnostics.friendlyMessage(for: applyRes, fallbackKey: "status.gitOpFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.stashError = msg
                } else if let dropErr = dropFailedMessage {
                    self.statusMessage = L10n("git.stash.appliedDropFailedFormat", dropErr)
                } else {
                    self.statusMessage = L10n(pop ? "git.stash.popped" : "git.stash.applied")
                    self.gitWorkflow.stashError = nil
                }
            }
        }
    }

    func dropGitStash(_ item: GitStashItem) {
        let alert = NSAlert()
        alert.messageText = L10n("git.stash.dropConfirmTitleFormat", item.refName)
        alert.informativeText = item.subject
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.delete"))
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !isGitOperationInProgress, let repoDir = verifiedGitRepoTopLevel() else { return }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        beginGitOperation()
        Task.detached(priority: .userInitiated) {
            guard GitService.verifyStashIdentity(item, in: repoDir) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.endGitOperation()
                    guard self.rootURL.standardized.path == expectedRoot,
                          self.gitContextID == expectedContext else { return }
                    self.statusMessage = L10n("git.stash.identityMismatch")
                    self.refreshGitStashes()
                }
                return
            }
            let res = GitService.runGit(["stash", "drop", item.refName], in: repoDir, timeoutSeconds: 15)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.endGitOperation()
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if res.exitCode == 0 {
                    self.refreshGitStashes()
                    self.statusMessage = L10n("git.stash.dropped")
                } else {
                    let msg = GitErrorDiagnostics.friendlyMessage(for: res, fallbackKey: "status.gitOpFailed")
                    self.statusMessage = msg
                    self.gitWorkflow.stashError = msg
                }
            }
        }
    }

    // MARK: - B3: Paginated Commit History, Search & Commit Files

    func loadGitCommitHistory(reset: Bool = true) {
        guard let repoDir = verifiedGitRepoTopLevel() else { return }
        let skip = reset ? 0 : gitCommitHistory.count
        let query = gitWorkflow.historySearchQuery
        let filePath = gitWorkflow.historyFileFilterPath
        let follow = gitWorkflow.historyFollowRenames
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        historyRequest &+= 1
        let request = historyRequest
        gitWorkflow.isLoadingHistory = true

        Task.detached(priority: .utility) {
            let page = GitService.fetchCommitHistoryPage(
                in: repoDir,
                skip: skip,
                limit: GitService.historyPageSize,
                query: query,
                filePath: filePath,
                followRenames: follow
            )
            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                guard self.historyRequest == request else { return }
                self.gitWorkflow.isLoadingHistory = false
                if reset {
                    self.gitCommitHistory = page.items
                } else {
                    let existing = Set(self.gitCommitHistory.map(\.hash))
                    let appended = page.items.filter { !existing.contains($0.hash) }
                    self.gitCommitHistory.append(contentsOf: appended)
                }
                self.gitWorkflow.historyHasMore = page.hasMore
            }
        }
    }

    func toggleCommitFilesExpansion(for commitHash: String) {
        if gitWorkflow.expandedCommitHash == commitHash {
            gitWorkflow.expandedCommitHash = nil
            return
        }
        gitWorkflow.expandedCommitHash = commitHash
        guard gitWorkflow.commitFilesByHash[commitHash] == nil,
              let repoDir = verifiedGitRepoTopLevel() else { return }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        Task.detached(priority: .utility) {
            let files = GitService.fetchCommitFiles(commitHash: commitHash, in: repoDir)
            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                if self.gitWorkflow.commitFilesByHash.count >= 32,
                   let victim = self.gitWorkflow.commitFilesByHash.keys.first(where: { $0 != self.gitWorkflow.expandedCommitHash }) {
                    self.gitWorkflow.commitFilesByHash[victim] = nil
                }
                self.gitWorkflow.commitFilesByHash[commitHash] = files
            }
        }
    }

    func toggleHistoryCurrentFileFilter() {
        if gitWorkflow.historyFileFilterPath != nil {
            gitWorkflow.historyFileFilterPath = nil
        } else if let tabURL = focusedTab?.url, let repoTop = verifiedGitRepoTopLevel() {
            let prefix = repoTop.resolvingSymlinksInPath().standardized.path + "/"
            let stdPath = tabURL.resolvingSymlinksInPath().standardized.path
            if stdPath.hasPrefix(prefix) {
                gitWorkflow.historyFileFilterPath = String(stdPath.dropFirst(prefix.count))
            }
        }
        loadGitCommitHistory(reset: true)
    }

    // MARK: - B4: Structured Unified / Side-by-Side Diff Tabs

    @discardableResult
    func openStructuredDiffTab(
        key: String,
        title: String,
        source: GitDiffSessionContext.Source,
        ignoreWhitespace: Bool = false,
        preferredMode: GitDiffDisplayMode? = nil,
        reloading: Bool = false
    ) -> Task<Void, Never>? {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return nil
        }

        let existingTabIdx = openTabs.firstIndex(where: { $0.virtualKey == key })
        if reloading && existingTabIdx == nil {
            gitWorkflow.cancelAndInvalidateDiffLoad(forKey: key)
            return nil
        }

        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let hasHead = !lastCommitShortHash.isEmpty
        let existingSession = gitWorkflow.diffSessionsByKey[key]
        let mode = preferredMode ?? existingSession?.displayMode ?? .unified
        let fetcherOverride = gitWorkflow.diffFetcherOverride

        gitWorkflow.nextDiffRequestToken &+= 1
        let requestToken = gitWorkflow.nextDiffRequestToken
        gitWorkflow.diffRequestTokensByKey[key] = requestToken
        gitWorkflow.diffLoadTasksByKey.removeValue(forKey: key)?.cancel()

        let relPath: String? = {
            switch source {
            case .uncommittedFile(let p, _): return p
            case .commit(_, _, let p): return p
            default: return nil
            }
        }()

        let targetTabID: UUID
        if let idx = existingTabIdx {
            targetTabID = openTabs[idx].id
            if var current = gitWorkflow.diffSessionsByKey[key] {
                current.ignoreWhitespace = ignoreWhitespace
                current.displayMode = mode
                if case .failed = current.loadState {
                    current.loadState = .loading
                } else if case .timedOut = current.loadState {
                    current.loadState = .loading
                }
                gitWorkflow.diffSessionsByKey[key] = current
            } else {
                gitWorkflow.diffSessionsByKey[key] = GitDiffSessionContext(
                    key: key,
                    title: title,
                    origin: .git(source),
                    displayMode: mode,
                    ignoreWhitespace: ignoreWhitespace,
                    parsed: GitService.parseSideBySideDiff("", relativePath: relPath),
                    currentHunkIndex: 0,
                    loadState: .loading
                )
            }
            if !reloading {
                openVirtualDiffTab(key: key, title: title, content: openTabs[idx].content)
            }
        } else {
            gitWorkflow.diffSessionsByKey[key] = GitDiffSessionContext(
                key: key,
                title: title,
                origin: .git(source),
                displayMode: mode,
                ignoreWhitespace: ignoreWhitespace,
                parsed: GitService.parseSideBySideDiff("", relativePath: relPath),
                currentHunkIndex: 0,
                loadState: .loading
            )
            openVirtualDiffTab(key: key, title: title, content: "# \(L10n("git.diff.loading"))\n")
            guard let createdID = openTabs.first(where: { $0.virtualKey == key })?.id else { return nil }
            targetTabID = createdID
        }

        let task = Task.detached(priority: .userInitiated) {
            let outcome: GitDiffFetchOutcome
            if let fetcherOverride {
                outcome = await fetcherOverride(source, ignoreWhitespace, hasHead, repoDir)
            } else {
                outcome = GitService.fetchDiffResult(
                    source: source,
                    ignoreWhitespace: ignoreWhitespace,
                    hasHead: hasHead,
                    in: repoDir
                )
            }

            let parsed: GitParsedDiffDocument
            switch outcome {
            case .diff(let raw, let isTruncated):
                parsed = GitService.parseSideBySideDiff(raw, relativePath: relPath, isOutputTruncated: isTruncated)
            case .noDiff, .timedOut, .error:
                parsed = GitService.parseSideBySideDiff("", relativePath: relPath)
            }

            let mappableHistoricalPaths: Set<String>?
            switch (source, outcome) {
            case (.commit(let hash, _, _), .diff):
                if let differing = GitService.fetchDifferingWorktreePaths(againstRef: hash, in: repoDir) {
                    var mappable = Set<String>()
                    for section in parsed.fileSections where !section.isDeleted && !section.isBinary {
                        if let path = section.navigablePath, !differing.contains(path) {
                            mappable.insert(path)
                        }
                    }
                    if parsed.fileSections.isEmpty, let fallbackPath = parsed.relativePath, !differing.contains(fallbackPath) {
                        mappable.insert(fallbackPath)
                    }
                    mappableHistoricalPaths = mappable
                } else {
                    mappableHistoricalPaths = []
                }
            case (.stash(let refName, let hash), .diff):
                let stashRef = hash.isEmpty ? refName : hash
                if let differing = GitService.fetchDifferingWorktreePaths(againstRef: stashRef, in: repoDir) {
                    var mappable = Set<String>()
                    for section in parsed.fileSections where !section.isDeleted && !section.isBinary {
                        if let path = section.navigablePath, !differing.contains(path) {
                            mappable.insert(path)
                        }
                    }
                    if parsed.fileSections.isEmpty, let fallbackPath = parsed.relativePath, !differing.contains(fallbackPath) {
                        mappable.insert(fallbackPath)
                    }
                    mappableHistoricalPaths = mappable
                } else {
                    mappableHistoricalPaths = []
                }
            default:
                mappableHistoricalPaths = nil
            }

            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, !self.isTornDown else { return }
                guard self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                guard self.gitWorkflow.diffRequestTokensByKey[key] == requestToken else { return }
                guard let tabIdx = self.openTabs.firstIndex(where: { $0.id == targetTabID && $0.virtualKey == key }) else {
                    self.gitWorkflow.diffLoadTasksByKey[key] = nil
                    self.gitWorkflow.diffSessionsByKey[key] = nil
                    return
                }
                self.gitWorkflow.diffLoadTasksByKey[key] = nil

                let latestDisplayMode = self.gitWorkflow.diffSessionsByKey[key]?.displayMode ?? mode
                let loadState: GitDiffLoadState
                let displayContent: String
                switch outcome {
                case .diff(let raw, _):
                    loadState = .ready
                    displayContent = raw.isEmpty ? "# \(L10n("compare.equal"))\n" : raw
                case .noDiff:
                    loadState = .ready
                    displayContent = "# \(L10n("compare.equal"))\n"
                case .timedOut(let detail):
                    let message = outcome.localizedErrorMessage(fallbackKey: "git.diff.failed")
                    loadState = .timedOut(message: message)
                    displayContent = "# \(message)\n"
                    self.statusMessage = message
                    self.gitWorkflow.lastGitError = message
                    self.gitWorkflow.lastGitErrorCategory = .timeout
                    self.gitWorkflow.lastGitErrorDetail = detail.isEmpty ? nil : detail
                case .error(_, let category, let detail):
                    let message = outcome.localizedErrorMessage(fallbackKey: "git.diff.failed")
                    loadState = .failed(message: message, detail: detail.isEmpty ? nil : detail, category: category)
                    displayContent = "# \(message)\n"
                    self.statusMessage = message
                    self.gitWorkflow.lastGitError = message
                    self.gitWorkflow.lastGitErrorCategory = category
                    self.gitWorkflow.lastGitErrorDetail = detail.isEmpty ? nil : detail
                }

                let ctx = GitDiffSessionContext(
                    key: key,
                    title: title,
                    origin: .git(source),
                    displayMode: latestDisplayMode,
                    ignoreWhitespace: ignoreWhitespace,
                    parsed: parsed,
                    currentHunkIndex: 0,
                    loadState: loadState,
                    mappableHistoricalPaths: mappableHistoricalPaths
                )
                self.gitWorkflow.diffSessionsByKey[key] = ctx
                self.openTabs[tabIdx].title = title
                self.openTabs[tabIdx].replaceBufferAndMarkSaved(displayContent)
                self.openTabs[tabIdx].language = .diff
                self.openTabs[tabIdx].externalReloadRevision += 1
            }
        }
        gitWorkflow.diffLoadTasksByKey[key] = task
        return task
    }

    @discardableResult
    func reloadDiffSession(key: String, ignoreWhitespace: Bool) -> Task<Void, Never>? {
        guard let existing = gitWorkflow.diffSessionsByKey[key],
              openTabs.contains(where: { $0.virtualKey == key }) else { return nil }
        switch existing.origin {
        case .git(let source):
            return openStructuredDiffTab(
                key: key,
                title: existing.title,
                source: source,
                ignoreWhitespace: ignoreWhitespace,
                preferredMode: existing.displayMode,
                reloading: true
            )
        case .files(let left, let right):
            return compareFiles(left, right, ignoreWhitespace: ignoreWhitespace, reloading: true)
        case .externalConflict(let conflict):
            return compareExternalConflict(tabID: conflict.tabID, ignoreWhitespace: ignoreWhitespace, reloading: true)
        }
    }

    func setDiffDisplayMode(key: String, mode: GitDiffDisplayMode) {
        guard var existing = gitWorkflow.diffSessionsByKey[key] else { return }
        existing.displayMode = mode
        gitWorkflow.diffSessionsByKey[key] = existing
    }

    private func validatedRepoFileURL(relativePath: String, in repoDir: URL) -> URL? {
        guard !relativePath.isEmpty else { return nil }
        let repoStd = repoDir.resolvingSymlinksInPath().standardized
        let candidate = repoDir.appendingPathComponent(relativePath).standardized
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardized
        let repoPrefix = repoStd.path == "/" ? "/" : repoStd.path + "/"
        guard resolvedCandidate.path.hasPrefix(repoPrefix) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return candidate
    }

    func resolvedDiffJumpTarget(
        for row: GitSideBySideRow,
        in context: GitDiffSessionContext,
        left: Bool
    ) -> (url: URL, line: Int)? {
        guard row.oldKind != .header || row.newKind != .header else { return nil }
        switch context.origin {
        case .files(let before, let after):
            let url = left ? before : after
            guard let line = left ? row.oldLineNumber : row.newLineNumber else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { return nil }
            return (url, max(1, line))

        case .externalConflict(let conflict):
            guard let line = left ? (row.oldLineNumber ?? row.newLineNumber) : (row.newLineNumber ?? row.oldLineNumber) else {
                return nil
            }
            return (conflict.fileURL, max(1, line))

        case .git(let source):
            guard let repoDir = verifiedGitRepoTopLevel() else { return nil }
            let rel: String
            if !context.parsed.fileSections.isEmpty {
                guard let section = context.parsed.fileSection(for: row),
                      !section.isDeleted,
                      !section.isBinary,
                      let path = section.navigablePath else {
                    return nil
                }
                rel = path
            } else {
                guard !context.parsed.isBinary,
                      let path = context.parsed.relativePath,
                      !path.isEmpty else {
                    return nil
                }
                rel = path
            }

            guard let fileURL = validatedRepoFileURL(relativePath: rel, in: repoDir) else {
                return nil
            }

            switch source {
            case .uncommittedAll, .uncommittedFile:
                let targetLine = row.newLineNumber ?? row.oldLineNumber ?? 1
                return (fileURL, max(1, targetLine))
            case .commit, .stash:
                guard let newLine = row.newLineNumber else { return nil }
                guard let mappable = context.mappableHistoricalPaths, mappable.contains(rel) else {
                    return nil
                }
                return (fileURL, max(1, newLine))
            }
        }
    }

    func resolvedDiffOpenSourceURL(in context: GitDiffSessionContext, activeHunkIndex: Int) -> URL? {
        guard case .git(let source) = context.origin,
              let repoDir = verifiedGitRepoTopLevel() else { return nil }
        let rel: String
        if !context.parsed.fileSections.isEmpty {
            let section = context.parsed.fileSection(forHunkIndex: activeHunkIndex)
                ?? (context.parsed.fileSections.count == 1 ? context.parsed.fileSections[0] : nil)
            guard let section,
                  !section.isDeleted,
                  let path = section.navigablePath else {
                return nil
            }
            rel = path
        } else {
            guard let path = context.parsed.relativePath, !path.isEmpty else { return nil }
            rel = path
        }

        switch source {
        case .uncommittedAll, .uncommittedFile:
            break
        case .commit, .stash:
            guard let mappable = context.mappableHistoricalPaths, mappable.contains(rel) else {
                return nil
            }
        }
        return validatedRepoFileURL(relativePath: rel, in: repoDir)
    }

    func jumpToSourceFromDiffRow(_ row: GitSideBySideRow, in context: GitDiffSessionContext, left: Bool) {
        if case .externalConflict = context.origin {
            guard row.oldKind != .header || row.newKind != .header else { return }
            let targetLine = left ? (row.oldLineNumber ?? row.newLineNumber) : (row.newLineNumber ?? row.oldLineNumber)
            guard let targetLine else { return }
            returnToTabFromExternalConflict(key: context.key, line: targetLine, column: 1)
            return
        }
        guard let target = resolvedDiffJumpTarget(for: row, in: context, left: left) else { return }
        openFile(url: target.url, atLine: target.line, recordHistory: true)
    }

    // MARK: - B5: Undoable Merge Conflict Resolution

    @discardableResult
    func resolveMergeConflict(
        inTabID tabID: UUID,
        block: GitMergeConflictBlock,
        strategy: MergeConflictResolution,
        pane: EditorPane,
        expectedContentVersion: UInt64? = nil
    ) -> Bool {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              openTabs[idx].virtualKey == nil else { return false }
        let currentVersion = openTabs[idx].contentVersion
        if let expectedContentVersion, currentVersion != expectedContentVersion {
            gitWorkflow.mergeConflictRefreshRevision &+= 1
            objectWillChange.send()
            statusMessage = L10n("git.conflict.staleRefreshed")
            return false
        }
        let currentContent = openTabs[idx].content
        let updated: String
        switch GitMergeConflictParser.resolveDetailed(block: block, strategy: strategy, in: currentContent) {
        case .resolved(let nextContent):
            updated = nextContent
        case .stale:
            gitWorkflow.mergeConflictRefreshRevision &+= 1
            objectWillChange.send()
            statusMessage = L10n("git.conflict.staleRefreshed")
            return false
        case .malformed:
            gitWorkflow.mergeConflictRefreshRevision &+= 1
            objectWillChange.send()
            statusMessage = L10n("git.conflict.malformed")
            return false
        }
        // Apply through mounted editor whenever possible so Cmd+Z undoes cleanly!
        if let replaceAll = handlers(for: pane)?.replaceAllText, tabID == (pane == .secondary ? secondaryTabID : activeTabID) {
            replaceAll(updated)
        } else if let replaceAll = onReplaceAllTextInActiveEditor, tabID == focusedTabID {
            replaceAll(updated)
        } else {
            _ = openTabs[idx].updateBufferContent(updated)
            openTabs[idx].externalReloadRevision += 1
        }
        gitWorkflow.mergeConflictRefreshRevision &+= 1
        objectWillChange.send()
        let stillHasConflicts = GitMergeConflictParser.hasUnresolvedConflicts(in: updated)
        statusMessage = stillHasConflicts
            ? L10n("git.conflict.resolvedOneRemaining")
            : L10n("git.conflict.allResolved")
        return true
    }

    func jumpToAdjacentMergeConflict(next: Bool) {
        guard let tab = focusedTab, tab.virtualKey == nil else { return }
        let parsed = GitMergeConflictParser.parse(in: tab.content)
        guard !parsed.blocks.isEmpty else {
            statusMessage = L10n("git.conflict.none")
            return
        }
        let curLine0 = max(0, editorStatus.cursorLine - 1)
        let target: GitMergeConflictBlock
        if next {
            target = parsed.blocks.first(where: { $0.startLine > curLine0 }) ?? parsed.blocks[0]
        } else {
            target = parsed.blocks.last(where: { $0.startLine < curLine0 }) ?? parsed.blocks[parsed.blocks.count - 1]
        }
        handlers(for: focusedEditorPane)?.jumpToLocation?(target.startLine + 1, 1)
    }
}
