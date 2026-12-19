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

    func promptCreateBranch(startPoint: String? = nil) {
        let alert = NSAlert()
        alert.messageText = L10n("git.branch.createTitle")
        alert.informativeText = startPoint.map { L10n("git.branch.createFromFormat", $0) } ?? L10n("git.branch.createFromCurrent")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "feature/my-branch"
        alert.accessoryView = input
        alert.addButton(withTitle: L10n("git.branch.createAndCheckout"))
        alert.addButton(withTitle: L10n("git.branch.createOnly"))
        alert.addButton(withTitle: L10n("common.cancel"))
        let response = alert.runModal()
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if response == .alertFirstButtonReturn {
            createGitBranch(named: name, startPoint: startPoint, checkout: true)
        } else if response == .alertSecondButtonReturn {
            createGitBranch(named: name, startPoint: startPoint, checkout: false)
        }
    }

    func promptRenameBranch(_ branch: GitBranchItem) {
        let alert = NSAlert()
        alert.messageText = L10n("git.branch.renameTitleFormat", branch.name)
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = branch.name
        alert.accessoryView = input
        alert.addButton(withTitle: L10n("explorer.context.rename"))
        alert.addButton(withTitle: L10n("common.cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            renameGitBranch(oldName: branch.name, newName: input.stringValue)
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

    func openStructuredDiffTab(
        key: String,
        title: String,
        source: GitDiffSessionContext.Source,
        ignoreWhitespace: Bool = false,
        preferredMode: GitDiffDisplayMode? = nil
    ) {
        guard let repoDir = verifiedGitRepoTopLevel() else {
            statusMessage = L10n("status.gitNotReady")
            return
        }
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let hasHead = !lastCommitShortHash.isEmpty
        let mode = preferredMode ?? gitWorkflow.diffSessionsByKey[key]?.displayMode ?? .unified

        Task.detached(priority: .userInitiated) {
            let raw = GitService.fetchDiffOutput(
                source: source,
                ignoreWhitespace: ignoreWhitespace,
                hasHead: hasHead,
                in: repoDir
            )
            let relPath: String? = {
                switch source {
                case .uncommittedFile(let p, _): return p
                case .commit(_, _, let p): return p
                default: return nil
                }
            }()
            let parsed = GitService.parseSideBySideDiff(raw, relativePath: relPath)
            await MainActor.run { [weak self] in
                guard let self,
                      self.rootURL.standardized.path == expectedRoot,
                      self.gitContextID == expectedContext else { return }
                let ctx = GitDiffSessionContext(
                    key: key,
                    title: title,
                    origin: .git(source),
                    displayMode: mode,
                    ignoreWhitespace: ignoreWhitespace,
                    parsed: parsed,
                    currentHunkIndex: 0
                )
                self.gitWorkflow.diffSessionsByKey[key] = ctx
                self.openVirtualDiffTab(key: key, title: title, content: raw.isEmpty ? "# No diff output\n" : raw)
            }
        }
    }

    func reloadDiffSession(key: String, ignoreWhitespace: Bool) {
        guard let existing = gitWorkflow.diffSessionsByKey[key] else { return }
        switch existing.origin {
        case .git(let source):
            openStructuredDiffTab(key: key, title: existing.title, source: source,
                                  ignoreWhitespace: ignoreWhitespace, preferredMode: existing.displayMode)
        case .files(let left, let right):
            compareFiles(left, right, ignoreWhitespace: ignoreWhitespace, reloading: true)
        }
    }

    func setDiffDisplayMode(key: String, mode: GitDiffDisplayMode) {
        guard var existing = gitWorkflow.diffSessionsByKey[key] else { return }
        existing.displayMode = mode
        gitWorkflow.diffSessionsByKey[key] = existing
    }

    func jumpToSourceFromDiffRow(_ row: GitSideBySideRow, in context: GitDiffSessionContext, left: Bool) {
        if case .files(let before, let after) = context.origin {
            guard let line = left ? row.oldLineNumber : row.newLineNumber else { return }
            openFile(url: left ? before : after, atLine: line)
            return
        }
        guard let repoDir = verifiedGitRepoTopLevel(),
              let rel = context.parsed.relativePath else { return }
        let fileURL = repoDir.appendingPathComponent(rel).standardized
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let targetLine = row.newLineNumber ?? row.oldLineNumber ?? 1
        openFile(url: fileURL, atLine: max(1, targetLine), recordHistory: true)
    }

    // MARK: - B5: Undoable Merge Conflict Resolution

    func resolveMergeConflict(
        inTabID tabID: UUID,
        block: GitMergeConflictBlock,
        strategy: MergeConflictResolution,
        pane: EditorPane
    ) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              openTabs[idx].virtualKey == nil else { return }
        let currentContent = openTabs[idx].content
        guard let updated = GitMergeConflictParser.resolve(block: block, strategy: strategy, in: currentContent) else {
            statusMessage = L10n("git.conflict.malformed")
            return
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
        let stillHasConflicts = GitMergeConflictParser.hasUnresolvedConflicts(in: updated)
        statusMessage = stillHasConflicts
            ? L10n("git.conflict.resolvedOneRemaining")
            : L10n("git.conflict.allResolved")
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
