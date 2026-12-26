import AppKit
@preconcurrency import CodeEditTextView

extension WorkspaceState {
    func chooseFilesToCompare(first: URL? = nil) {
        let panel = NSOpenPanel()
        panel.message = first.map { L10n("compare.second", $0.lastPathComponent) } ?? L10n("compare.choose")
        panel.directoryURL = first?.deletingLastPathComponent() ?? (hasWorkspaceOpen ? rootURL : nil)
        panel.allowsMultipleSelection = first == nil
        guard panel.runModal() == .OK else { return }
        let urls = (first.map { [$0] } ?? []) + panel.urls
        if urls.count == 1 {
            chooseFilesToCompare(first: urls[0])
        } else if urls.count == 2 {
            compareFiles(urls[0], urls[1])
        } else {
            statusMessage = L10n("compare.choose")
        }
    }

    @discardableResult
    func compareFiles(_ left: URL, _ right: URL, ignoreWhitespace: Bool = false,
                      reloading: Bool = false) -> Task<Void, Never> {
        let key = "compare:\(left.absoluteString)│\(right.absoluteString)"
        let title = "\(left.lastPathComponent) ↔ \(right.lastPathComponent)"
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        let existingTabID = openTabs.first(where: { $0.virtualKey == key })?.id
        if reloading && (existingTabID == nil || gitWorkflow.diffSessionsByKey[key] == nil) {
            gitWorkflow.cancelAndInvalidateDiffLoad(forKey: key)
            return Task {}
        }

        let leftBuffer = editableTabIndex(for: left).map { openTabs[$0].content }
        let rightBuffer = editableTabIndex(for: right).map { openTabs[$0].content }
        gitWorkflow.comparisonTask?.cancel()
        gitWorkflow.nextDiffRequestToken &+= 1
        let requestToken = gitWorkflow.nextDiffRequestToken
        gitWorkflow.diffRequestTokensByKey[key] = requestToken
        gitWorkflow.comparisonKey = key

        let task = Task { [weak self] in
            do {
                let parsed = try await Self.fileDiff(left, right, leftBuffer, rightBuffer, ignoreWhitespace: ignoreWhitespace)
                guard let self, !Task.isCancelled, !isTornDown else { return }
                guard rootURL.standardized.path == expectedRoot,
                      gitContextID == expectedContext,
                      gitWorkflow.diffRequestTokensByKey[key] == requestToken else { return }
                let existing = gitWorkflow.diffSessionsByKey[key]
                let displayContent = parsed.rawUnifiedDiff.isEmpty ? L10n("compare.equal") : parsed.rawUnifiedDiff
                if reloading {
                    guard existing != nil,
                          let targetTabID = existingTabID,
                          let tabIdx = openTabs.firstIndex(where: { $0.id == targetTabID && $0.virtualKey == key }) else {
                        return
                    }
                    gitWorkflow.diffSessionsByKey[key] = GitDiffSessionContext(
                        key: key, title: title, origin: .files(left, right),
                        displayMode: existing?.displayMode ?? .sideBySide,
                        ignoreWhitespace: ignoreWhitespace, parsed: parsed)
                    openTabs[tabIdx].title = title
                    openTabs[tabIdx].replaceBufferAndMarkSaved(displayContent)
                    openTabs[tabIdx].language = .diff
                    openTabs[tabIdx].externalReloadRevision += 1
                    return
                }
                gitWorkflow.diffSessionsByKey[key] = GitDiffSessionContext(
                    key: key, title: title, origin: .files(left, right),
                    displayMode: existing?.displayMode ?? .sideBySide,
                    ignoreWhitespace: ignoreWhitespace, parsed: parsed)
                openVirtualDiffTab(key: key, title: title, content: displayContent)
            } catch {
                guard let self, !Task.isCancelled, !isTornDown else { return }
                guard rootURL.standardized.path == expectedRoot,
                      gitContextID == expectedContext,
                      gitWorkflow.diffRequestTokensByKey[key] == requestToken else { return }
                self.statusMessage = L10n("compare.failed")
            }
        }
        gitWorkflow.comparisonTask = task
        return task
    }

    private nonisolated static func fileDiff(_ left: URL, _ right: URL, _ leftBuffer: String?, _ rightBuffer: String?,
                                             ignoreWhitespace: Bool) async throws -> GitParsedDiffDocument {
        func text(_ url: URL, buffer: String?) throws -> String {
            if let buffer {
                guard buffer.utf8.count <= maxEditableFileSizeBytes else { throw CocoaError(.fileReadTooLarge) }
                return buffer
            }
            let target = url.resolvingSymlinksInPath()
            guard try target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let file = try readDocument(target) else { throw CocoaError(.fileReadUnknown) }
            return file.text
        }
        try Task.checkCancellation()
        let old = try text(left, buffer: leftBuffer)
        let new = try text(right, buffer: rightBuffer)
        if DocumentPolicy.identical(old, new) { return GitService.parseSideBySideDiff("") }
        try Task.checkCancellation()
        return try runUnifiedDiff(old: old, new: new, leftLabel: left.path, rightLabel: right.path, ignoreWhitespace: ignoreWhitespace)
    }

    nonisolated static func runUnifiedDiff(
        old: String,
        new: String,
        leftLabel: String,
        rightLabel: String,
        ignoreWhitespace: Bool
    ) throws -> GitParsedDiffDocument {
        if DocumentPolicy.identical(old, new) { return GitService.parseSideBySideDiff("") }
        try Task.checkCancellation()

        // diff accepts one input on stdin. Keep the second decoded buffer private.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("right")
        try Data(new.utf8).write(to: file)
        let flags = ignoreWhitespace ? ["-w"] : []
        let result = ProcessRunner.run(executablePath: "/usr/bin/diff",
            arguments: flags + ["-u", "-L", leftLabel, "-L", rightLabel, "-", file.path],
            stdinData: Data(old.utf8), maxStdoutBytes: GitService.maxDiffOutputBytes, timeoutSeconds: 5)
        try Task.checkCancellation()
        guard !result.timedOut, result.exitCode == 0 || result.exitCode == 1 else { throw CocoaError(.fileReadUnknown) }
        return GitService.parseSideBySideDiff(result.stdout)
    }

    static func externalConflictDiffKey(forTabID tabID: UUID) -> String {
        "external-conflict:\(tabID.uuidString)"
    }

    private enum DiskConflictIssue: Sendable {
        case deleted
        case binary
        case tooLarge(String)
        case unreadable(String)
    }

    private struct ExternalConflictComputation: Sendable {
        let context: ExternalConflictDiffContext
        let parsed: GitParsedDiffDocument
        let diskIssue: DiskConflictIssue?
    }

    private nonisolated static func readDiskSnapshotForConflict(
        url: URL
    ) -> (doc: RestoredDocument?, lineEndingLabel: String?, issue: DiskConflictIssue?) {
        let target = url.resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.standardized.path) || fm.fileExists(atPath: target.path) else {
            return (nil, nil, .deleted)
        }
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return (nil, nil, .unreadable(CocoaError(.fileReadUnknown).localizedDescription))
        }
        if let size = values.fileSize, size > maxEditableFileSizeBytes {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            return (nil, nil, .tooLarge(formatted))
        }
        do {
            guard let loaded = try readDocument(target) else {
                return (nil, nil, .binary)
            }
            return (loaded, LineEnding.detect(in: loaded.text).shortLabel, nil)
        } catch {
            return (nil, nil, .unreadable(error.localizedDescription))
        }
    }

    @discardableResult
    func compareExternalConflict(
        tabID: UUID,
        ignoreWhitespace: Bool = false,
        reloading: Bool = false
    ) -> Task<Void, Never> {
        let key = Self.externalConflictDiffKey(forTabID: tabID)
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              openTabs[idx].virtualKey == nil,
              let fileURL = openTabs[idx].url?.standardized else {
            statusMessage = L10n("editor.externalConflict.staleTabClosed")
            return Task {}
        }

        let originalTab = openTabs[idx]
        let existingTabID = openTabs.first(where: { $0.virtualKey == key })?.id
        if reloading && (existingTabID == nil || gitWorkflow.diffSessionsByKey[key] == nil) {
            gitWorkflow.cancelAndInvalidateDiffLoad(forKey: key)
            return Task {}
        }

        // Capture explicit local unsaved snapshot (never pass the same URL twice into compareFiles).
        let localText = originalTab.content
        let localVersion = originalTab.contentVersion
        let localEncoding = originalTab.encoding
        let localEncodingRaw = localEncoding.rawValue
        let localEncodingName = localEncoding.flashDisplayName
        let localHadBOM = originalTab.hadUTF8BOM
        let localLineEndingLabel = LineEnding.detect(in: localText).shortLabel
        let localHash = Self.sha256Digest(of: Data(localText.utf8))
        let fileName = originalTab.title

        // Preserve return cursor position when opening the comparison for the first time.
        let existingConflict: ExternalConflictDiffContext? = {
            if reloading, case .externalConflict(let prev) = gitWorkflow.diffSessionsByKey[key]?.origin {
                return prev
            }
            return nil
        }()
        let returnLine: Int
        let returnColumn: Int
        if let existingConflict {
            returnLine = existingConflict.returnLine
            returnColumn = existingConflict.returnColumn
        } else if focusedTabID == tabID {
            returnLine = max(1, editorStatus.cursorLine)
            returnColumn = max(1, editorStatus.cursorColumn)
        } else if let viewState = tabViewStates[tabID] {
            returnLine = max(1, viewState.cursorLine)
            returnColumn = max(1, viewState.cursorColumn)
        } else {
            returnLine = 1
            returnColumn = 1
        }

        let title = L10n("editor.externalConflict.diffTabTitle", fileName)
        let expectedRoot = rootURL.standardized.path
        let expectedContext = gitContextID
        gitWorkflow.cancelAndInvalidateDiffLoad(forKey: key)
        gitWorkflow.nextDiffRequestToken &+= 1
        let requestToken = gitWorkflow.nextDiffRequestToken
        gitWorkflow.diffRequestTokensByKey[key] = requestToken

        let diskLabel = L10n("editor.externalConflict.diskSideLabel", fileName)
        let localLabel = L10n("editor.externalConflict.localSideLabel", fileName)

        let localTooLargeMessage: String? = localText.utf8.count > Self.maxEditableFileSizeBytes
            ? L10n("editor.externalConflict.issueLocalTooLarge", fileName, ByteCountFormatter.string(fromByteCount: Int64(localText.utf8.count), countStyle: .file))
            : nil

        let task = Task { [weak self] in
            let computationResult = await Task.detached(priority: .userInitiated) { () -> Result<ExternalConflictComputation, Error> in
                do {
                    try Task.checkCancellation()
                    let diskRes = Self.readDiskSnapshotForConflict(url: fileURL)
                    if let issue = diskRes.issue {
                        let ctx = ExternalConflictDiffContext(
                            tabID: tabID,
                            fileURL: fileURL,
                            diskLabel: diskLabel,
                            localLabel: localLabel,
                            diskSnapshot: nil,
                            diskContentHash: nil,
                            diskEncodingRaw: nil,
                            diskEncodingName: nil,
                            diskHadUTF8BOM: nil,
                            diskLineEndingLabel: nil,
                            localContentVersion: localVersion,
                            localContentHash: localHash,
                            localEncodingRaw: localEncodingRaw,
                            localEncodingName: localEncodingName,
                            localHadUTF8BOM: localHadBOM,
                            localLineEndingLabel: localLineEndingLabel,
                            diskIssueMessage: nil,
                            returnLine: returnLine,
                            returnColumn: returnColumn
                        )
                        return .success(ExternalConflictComputation(context: ctx, parsed: GitService.parseSideBySideDiff(""), diskIssue: issue))
                    }
                    guard let diskDoc = diskRes.doc else {
                        let ctx = ExternalConflictDiffContext(
                            tabID: tabID,
                            fileURL: fileURL,
                            diskLabel: diskLabel,
                            localLabel: localLabel,
                            diskSnapshot: nil,
                            diskContentHash: nil,
                            diskEncodingRaw: nil,
                            diskEncodingName: nil,
                            diskHadUTF8BOM: nil,
                            diskLineEndingLabel: nil,
                            localContentVersion: localVersion,
                            localContentHash: localHash,
                            localEncodingRaw: localEncodingRaw,
                            localEncodingName: localEncodingName,
                            localHadUTF8BOM: localHadBOM,
                            localLineEndingLabel: localLineEndingLabel,
                            diskIssueMessage: nil,
                            returnLine: returnLine,
                            returnColumn: returnColumn
                        )
                        return .success(ExternalConflictComputation(context: ctx, parsed: GitService.parseSideBySideDiff(""), diskIssue: .unreadable(CocoaError(.fileReadUnknown).localizedDescription)))
                    }
                    if let localTooLargeMessage {
                        let ctx = ExternalConflictDiffContext(
                            tabID: tabID,
                            fileURL: fileURL,
                            diskLabel: diskLabel,
                            localLabel: localLabel,
                            diskSnapshot: diskDoc.snapshot,
                            diskContentHash: diskDoc.hash,
                            diskEncodingRaw: diskDoc.encoding.rawValue,
                            diskEncodingName: diskDoc.encoding.flashDisplayName,
                            diskHadUTF8BOM: diskDoc.hadUTF8BOM,
                            diskLineEndingLabel: diskRes.lineEndingLabel,
                            localContentVersion: localVersion,
                            localContentHash: localHash,
                            localEncodingRaw: localEncodingRaw,
                            localEncodingName: localEncodingName,
                            localHadUTF8BOM: localHadBOM,
                            localLineEndingLabel: localLineEndingLabel,
                            diskIssueMessage: localTooLargeMessage,
                            returnLine: returnLine,
                            returnColumn: returnColumn
                        )
                        return .success(ExternalConflictComputation(context: ctx, parsed: GitService.parseSideBySideDiff(""), diskIssue: nil))
                    }
                    // Left = latest disk snapshot, Right = current unsaved local buffer.
                    let parsed = try Self.runUnifiedDiff(
                        old: diskDoc.text,
                        new: localText,
                        leftLabel: diskLabel,
                        rightLabel: localLabel,
                        ignoreWhitespace: ignoreWhitespace
                    )
                    let ctx = ExternalConflictDiffContext(
                        tabID: tabID,
                        fileURL: fileURL,
                        diskLabel: diskLabel,
                        localLabel: localLabel,
                        diskSnapshot: diskDoc.snapshot,
                        diskContentHash: diskDoc.hash,
                        diskEncodingRaw: diskDoc.encoding.rawValue,
                        diskEncodingName: diskDoc.encoding.flashDisplayName,
                        diskHadUTF8BOM: diskDoc.hadUTF8BOM,
                        diskLineEndingLabel: diskRes.lineEndingLabel,
                        localContentVersion: localVersion,
                        localContentHash: localHash,
                        localEncodingRaw: localEncodingRaw,
                        localEncodingName: localEncodingName,
                        localHadUTF8BOM: localHadBOM,
                        localLineEndingLabel: localLineEndingLabel,
                        diskIssueMessage: nil,
                        returnLine: returnLine,
                        returnColumn: returnColumn
                    )
                    return .success(ExternalConflictComputation(context: ctx, parsed: parsed, diskIssue: nil))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self, !Task.isCancelled, !isTornDown else { return }
            guard rootURL.standardized.path == expectedRoot,
                  gitContextID == expectedContext,
                  gitWorkflow.diffRequestTokensByKey[key] == requestToken else { return }
            gitWorkflow.diffLoadTasksByKey[key] = nil

            switch computationResult {
            case .failure(let error):
                let fallbackContext = ExternalConflictDiffContext(
                    tabID: tabID,
                    fileURL: fileURL,
                    diskLabel: diskLabel,
                    localLabel: localLabel,
                    diskSnapshot: nil,
                    diskContentHash: nil,
                    diskEncodingRaw: nil,
                    diskEncodingName: nil,
                    diskHadUTF8BOM: nil,
                    diskLineEndingLabel: nil,
                    localContentVersion: localVersion,
                    localContentHash: localHash,
                    localEncodingRaw: localEncodingRaw,
                    localEncodingName: localEncodingName,
                    localHadUTF8BOM: localHadBOM,
                    localLineEndingLabel: localLineEndingLabel,
                    diskIssueMessage: L10n("editor.externalConflict.issueUnreadable", fileName, error.localizedDescription),
                    returnLine: returnLine,
                    returnColumn: returnColumn
                )
                let session = GitDiffSessionContext(
                    key: key,
                    title: title,
                    origin: .externalConflict(fallbackContext),
                    displayMode: .sideBySide,
                    ignoreWhitespace: ignoreWhitespace,
                    parsed: GitService.parseSideBySideDiff("")
                )
                gitWorkflow.diffSessionsByKey[key] = session
                statusMessage = fallbackContext.diskIssueMessage ?? L10n("compare.failed")
                if !reloading {
                    openVirtualDiffTab(key: key, title: title, content: fallbackContext.diskIssueMessage ?? L10n("compare.failed"))
                } else if let targetTabID = existingTabID,
                          let tabIdx = openTabs.firstIndex(where: { $0.id == targetTabID && $0.virtualKey == key }) {
                    openTabs[tabIdx].externalReloadRevision += 1
                }

            case .success(let comp):
                let resolvedIssueMessage: String? = {
                    if let explicit = comp.context.diskIssueMessage { return explicit }
                    guard let issue = comp.diskIssue else { return nil }
                    switch issue {
                    case .deleted:
                        return L10n("editor.externalConflict.issueDeleted", fileName)
                    case .binary:
                        return L10n("editor.externalConflict.issueBinary", fileName)
                    case .tooLarge(let formatted):
                        return L10n("editor.externalConflict.issueTooLarge", fileName, formatted)
                    case .unreadable(let reason):
                        return L10n("editor.externalConflict.issueUnreadable", fileName, reason)
                    }
                }()
                var finalContext = ExternalConflictDiffContext(
                    tabID: comp.context.tabID,
                    fileURL: comp.context.fileURL,
                    diskLabel: comp.context.diskLabel,
                    localLabel: comp.context.localLabel,
                    diskSnapshot: comp.context.diskSnapshot,
                    diskContentHash: comp.context.diskContentHash,
                    diskEncodingRaw: comp.context.diskEncodingRaw,
                    diskEncodingName: comp.context.diskEncodingName,
                    diskHadUTF8BOM: comp.context.diskHadUTF8BOM,
                    diskLineEndingLabel: comp.context.diskLineEndingLabel,
                    localContentVersion: comp.context.localContentVersion,
                    localContentHash: comp.context.localContentHash,
                    localEncodingRaw: comp.context.localEncodingRaw,
                    localEncodingName: comp.context.localEncodingName,
                    localHadUTF8BOM: comp.context.localHadUTF8BOM,
                    localLineEndingLabel: comp.context.localLineEndingLabel,
                    diskIssueMessage: resolvedIssueMessage,
                    returnLine: comp.context.returnLine,
                    returnColumn: comp.context.returnColumn
                )
                // If original tab changed while computing snapshot, mark stale immediately.
                if let currentIdx = openTabs.firstIndex(where: { $0.id == tabID }) {
                    let cur = openTabs[currentIdx]
                    if cur.contentVersion != localVersion || Self.sha256Digest(of: Data(cur.content.utf8)) != localHash {
                        finalContext.isStale = true
                        finalContext.staleReason = L10n("editor.externalConflict.staleLocalChanged")
                    }
                } else {
                    finalContext.isStale = true
                    finalContext.staleReason = L10n("editor.externalConflict.staleTabClosed")
                }

                let existing = gitWorkflow.diffSessionsByKey[key]
                let displayContent = finalContext.diskIssueMessage
                    ?? (comp.parsed.rawUnifiedDiff.isEmpty ? L10n("compare.equal") : comp.parsed.rawUnifiedDiff)
                let session = GitDiffSessionContext(
                    key: key,
                    title: title,
                    origin: .externalConflict(finalContext),
                    displayMode: existing?.displayMode ?? .sideBySide,
                    ignoreWhitespace: ignoreWhitespace,
                    parsed: comp.parsed
                )
                if reloading {
                    guard existing != nil,
                          let targetTabID = existingTabID,
                          let tabIdx = openTabs.firstIndex(where: { $0.id == targetTabID && $0.virtualKey == key }) else {
                        return
                    }
                    gitWorkflow.diffSessionsByKey[key] = session
                    openTabs[tabIdx].title = title
                    openTabs[tabIdx].replaceBufferAndMarkSaved(displayContent)
                    openTabs[tabIdx].language = .diff
                    openTabs[tabIdx].externalReloadRevision += 1
                } else {
                    gitWorkflow.diffSessionsByKey[key] = session
                    openVirtualDiffTab(key: key, title: title, content: displayContent)
                }
                if let issue = finalContext.diskIssueMessage {
                    statusMessage = issue
                }
            }
        }
        gitWorkflow.diffLoadTasksByKey[key] = task
        return task
    }

    /// Returns focus to the original conflicted tab (bound by `tabID`) without clearing conflict or editing buffers.
    @discardableResult
    func returnToTabFromExternalConflict(key: String, line: Int? = nil, column: Int? = nil) -> Bool {
        guard let session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(let conflict) = session.origin else {
            return false
        }
        guard let tabIdx = openTabs.firstIndex(where: { $0.id == conflict.tabID }) else {
            markExternalConflictDiffStaleIfNeeded(forTabID: conflict.tabID, reason: L10n("editor.externalConflict.staleTabClosed"))
            statusMessage = L10n("editor.externalConflict.staleTabClosed")
            return false
        }
        let targetLine = max(1, line ?? conflict.returnLine)
        let targetCol = max(1, column ?? conflict.returnColumn)
        let targetPane: EditorPane = (isSplitEditorActive && secondaryTabID == conflict.tabID && activeTabID != conflict.tabID)
            ? .secondary
            : .primary
        let alreadyShowing = (targetPane == .secondary ? secondaryTabID : activeTabID) == conflict.tabID
        selectTab(id: conflict.tabID, in: targetPane)
        editorStatus.cursorLine = targetLine
        editorStatus.cursorColumn = targetCol
        if alreadyShowing {
            handlers(for: targetPane)?.jumpToLocation?(targetLine, targetCol)
        } else {
            openTabs[tabIdx].pendingJumpLine = targetLine
            openTabs[tabIdx].pendingJumpColumn = targetCol
        }
        handlers(for: targetPane)?.focusEditor?()
        return true
    }

    /// Evaluates whether either the original local buffer or the disk file changed since `conflict` was snapshotted.
    func checkExternalConflictSnapshotStaleness(for conflict: ExternalConflictDiffContext) -> String? {
        guard let orig = openTabs.first(where: { $0.id == conflict.tabID }) else {
            return L10n("editor.externalConflict.staleTabClosed")
        }
        if orig.contentVersion != conflict.localContentVersion {
            return L10n("editor.externalConflict.staleLocalChanged")
        }
        if Self.sha256Digest(of: Data(orig.content.utf8)) != conflict.localContentHash {
            return L10n("editor.externalConflict.staleLocalChanged")
        }
        guard let url = orig.url?.standardized else {
            return L10n("editor.externalConflict.staleTabClosed")
        }
        let target = url.resolvingSymlinksInPath()
        let exists = FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: target.path)
        if conflict.diskSnapshot == nil {
            if exists {
                return L10n("editor.externalConflict.staleDiskChanged")
            }
            return nil
        }
        guard exists else {
            return L10n("editor.externalConflict.staleDiskDeleted")
        }
        guard Self.isWithinEditableFileSizeLimit(target),
              let data = try? Data(contentsOf: target) else {
            return L10n("editor.externalConflict.staleDiskChanged")
        }
        let currentHash = Self.sha256Digest(of: data)
        if currentHash != conflict.diskContentHash {
            return L10n("editor.externalConflict.staleDiskChanged")
        }
        return nil
    }

    func markExternalConflictDiffStaleIfNeeded(forTabID tabID: UUID, reason: String) {
        let key = Self.externalConflictDiffKey(forTabID: tabID)
        guard var session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(var conflict) = session.origin else { return }
        guard !conflict.isResolved else { return }
        if !conflict.isStale || conflict.staleReason != reason {
            conflict.isStale = true
            conflict.staleReason = reason
            session = GitDiffSessionContext(
                key: session.key,
                title: session.title,
                origin: .externalConflict(conflict),
                displayMode: session.displayMode,
                ignoreWhitespace: session.ignoreWhitespace,
                parsed: session.parsed,
                currentHunkIndex: session.currentHunkIndex,
                loadState: session.loadState,
                mappableHistoricalPaths: session.mappableHistoricalPaths
            )
            gitWorkflow.diffSessionsByKey[key] = session
        }
    }

    func markExternalConflictDiffResolvedIfNeeded(forTabID tabID: UUID, message: String) {
        let key = Self.externalConflictDiffKey(forTabID: tabID)
        guard var session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(var conflict) = session.origin else { return }
        conflict.isStale = false
        conflict.staleReason = nil
        conflict.isResolved = true
        conflict.resolvedMessage = message
        session = GitDiffSessionContext(
            key: session.key,
            title: session.title,
            origin: .externalConflict(conflict),
            displayMode: session.displayMode,
            ignoreWhitespace: session.ignoreWhitespace,
            parsed: session.parsed,
            currentHunkIndex: session.currentHunkIndex,
            loadState: session.loadState,
            mappableHistoricalPaths: session.mappableHistoricalPaths
        )
        gitWorkflow.diffSessionsByKey[key] = session
    }

    /// Safely reloads the original tab ONLY if neither disk nor local changed since the comparison snapshot.
    @discardableResult
    func applyExternalConflictReload(fromDiffKey key: String) -> Bool {
        guard let session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(let conflict) = session.origin else { return false }
        if conflict.isResolved {
            return false
        }
        if conflict.diskIssueMessage != nil {
            statusMessage = conflict.diskIssueMessage ?? L10n("compare.failed")
            return false
        }
        if let stale = checkExternalConflictSnapshotStaleness(for: conflict) {
            markExternalConflictDiffStaleIfNeeded(forTabID: conflict.tabID, reason: stale)
            statusMessage = stale
            return false
        }
        reloadConflictedTab(id: conflict.tabID)
        markExternalConflictDiffResolvedIfNeeded(forTabID: conflict.tabID, message: L10n("editor.externalConflict.resolvedReloaded"))
        returnToTabFromExternalConflict(key: key)
        return true
    }

    /// Safely marks local changes kept ONLY if neither disk nor local changed since the comparison snapshot.
    @discardableResult
    func applyExternalConflictKeepLocal(fromDiffKey key: String) -> Bool {
        guard let session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(let conflict) = session.origin else { return false }
        if conflict.isResolved {
            return false
        }
        if let stale = checkExternalConflictSnapshotStaleness(for: conflict) {
            markExternalConflictDiffStaleIfNeeded(forTabID: conflict.tabID, reason: stale)
            statusMessage = stale
            return false
        }
        keepLocalChangesForTab(id: conflict.tabID)
        markExternalConflictDiffResolvedIfNeeded(forTabID: conflict.tabID, message: L10n("editor.externalConflict.resolvedKeptLocal"))
        returnToTabFromExternalConflict(key: key)
        return true
    }
}
