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
                presentComparison(
                    key: key, title: title, origin: .files(left, right), parsed: parsed,
                    ignoreWhitespace: ignoreWhitespace, reloadTabID: reloading ? existingTabID : nil
                )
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

    private func presentComparison(
        key: String, title: String, origin: GitDiffSessionContext.Origin, parsed: GitParsedDiffDocument,
        ignoreWhitespace: Bool, reloadTabID: UUID?, issue: String? = nil
    ) {
        let existing = gitWorkflow.diffSessionsByKey[key]
        let session = GitDiffSessionContext(
            key: key, title: title, origin: origin, displayMode: existing?.displayMode ?? .sideBySide,
            ignoreWhitespace: ignoreWhitespace, parsed: parsed
        )
        let content = issue ?? (parsed.rawUnifiedDiff.isEmpty ? L10n("compare.equal") : parsed.rawUnifiedDiff)
        if let reloadTabID {
            guard existing != nil,
                  let index = openTabs.firstIndex(where: { $0.id == reloadTabID && $0.virtualKey == key }) else { return }
            gitWorkflow.diffSessionsByKey[key] = session
            openTabs[index].title = title
            openTabs[index].replaceBufferAndMarkSaved(content)
            openTabs[index].language = .diff
            openTabs[index].externalReloadRevision += 1
        } else {
            gitWorkflow.diffSessionsByKey[key] = session
            openVirtualDiffTab(key: key, title: title, content: content)
        }
        if let issue { statusMessage = issue }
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
        return try runUnifiedDiff(old: old, new: new, leftLabel: left.path, rightLabel: right.path, ignoreWhitespace: ignoreWhitespace)
    }

    private nonisolated static func runUnifiedDiff(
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

    private enum ConflictIssue: Error {
        case deleted
        case binary
        case tooLarge(String)
        case localTooLarge(String)
        case unreadable(String)

        @MainActor
        func message(for fileName: String) -> String {
            switch self {
            case .deleted: L10n("editor.externalConflict.issueDeleted", fileName)
            case .binary: L10n("editor.externalConflict.issueBinary", fileName)
            case .tooLarge(let size): L10n("editor.externalConflict.issueTooLarge", fileName, size)
            case .localTooLarge(let size): L10n("editor.externalConflict.issueLocalTooLarge", fileName, size)
            case .unreadable(let reason): L10n("editor.externalConflict.issueUnreadable", fileName, reason)
            }
        }
    }

    private struct ExternalConflictComputation: Sendable {
        let localHash: Data
        let localLineEnding: String
        let disk: RestoredDocument?
        let diskLineEnding: String?
        let parsed: GitParsedDiffDocument
        let issue: ConflictIssue?
    }

    private nonisolated static func readDiskSnapshotForConflict(url: URL) throws -> RestoredDocument {
        let target = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: target.path) else { throw ConflictIssue.deleted }
        let values = try target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        if let size = values.fileSize, size > maxEditableFileSizeBytes {
            throw ConflictIssue.tooLarge(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        guard let loaded = try readDocument(target) else { throw ConflictIssue.binary }
        return loaded
    }

    private nonisolated static func computeExternalConflict(
        url: URL, localText: String, diskLabel: String, localLabel: String, ignoreWhitespace: Bool
    ) async -> ExternalConflictComputation {
        let localData = Data(localText.utf8)
        let disk: RestoredDocument?
        let parsed: GitParsedDiffDocument
        let issue: ConflictIssue?
        do {
            let document = try readDiskSnapshotForConflict(url: url)
            if localData.count > maxEditableFileSizeBytes {
                issue = .localTooLarge(ByteCountFormatter.string(fromByteCount: Int64(localData.count), countStyle: .file))
                parsed = GitService.parseSideBySideDiff("")
            } else {
                parsed = try runUnifiedDiff(
                    old: document.text, new: localText, leftLabel: diskLabel, rightLabel: localLabel,
                    ignoreWhitespace: ignoreWhitespace
                )
                issue = nil
            }
            disk = document
        } catch {
            disk = nil
            parsed = GitService.parseSideBySideDiff("")
            issue = error as? ConflictIssue ?? .unreadable(error.localizedDescription)
        }
        return ExternalConflictComputation(
            localHash: sha256Digest(of: localData), localLineEnding: LineEnding.detect(in: localText).shortLabel,
            disk: disk, diskLineEnding: disk.map { LineEnding.detect(in: $0.text).shortLabel },
            parsed: parsed, issue: issue
        )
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
        let localHadBOM = originalTab.hadUTF8BOM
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

        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Self.computeExternalConflict(
                url: fileURL, localText: localText, diskLabel: diskLabel, localLabel: localLabel,
                ignoreWhitespace: ignoreWhitespace
            )
            guard let self, !Task.isCancelled, !isTornDown,
                  rootURL.standardized.path == expectedRoot, gitContextID == expectedContext,
                  gitWorkflow.diffRequestTokensByKey[key] == requestToken else { return }
            gitWorkflow.diffLoadTasksByKey[key] = nil

            let disk = result.disk
            var conflict = ExternalConflictDiffContext(
                tabID: tabID, fileURL: fileURL, diskLabel: diskLabel, localLabel: localLabel,
                diskSnapshot: disk?.snapshot, diskContentHash: disk?.hash,
                diskEncodingRaw: disk?.encoding.rawValue, diskEncodingName: disk?.encoding.flashDisplayName,
                diskHadUTF8BOM: disk?.hadUTF8BOM, diskLineEndingLabel: result.diskLineEnding,
                localContentVersion: localVersion, localContentHash: result.localHash,
                localEncodingRaw: localEncoding.rawValue, localEncodingName: localEncoding.flashDisplayName,
                localHadUTF8BOM: localHadBOM, localLineEndingLabel: result.localLineEnding,
                diskIssueMessage: result.issue?.message(for: fileName),
                returnLine: returnLine, returnColumn: returnColumn
            )
            // Compare with the captured buffer directly while it is still available.
            if let current = openTabs.first(where: { $0.id == tabID }) {
                if current.contentVersion != localVersion || !DocumentPolicy.identical(current.content, localText) {
                    conflict.staleReason = L10n("editor.externalConflict.staleLocalChanged")
                }
            } else {
                conflict.staleReason = L10n("editor.externalConflict.staleTabClosed")
            }
            conflict.isStale = conflict.staleReason != nil
            presentComparison(
                key: key, title: title, origin: .externalConflict(conflict), parsed: result.parsed,
                ignoreWhitespace: ignoreWhitespace, reloadTabID: reloading ? existingTabID : nil,
                issue: conflict.diskIssueMessage
            )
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

    func markExternalConflictDiffStaleIfNeeded(forTabID tabID: UUID, reason: String) {
        let key = Self.externalConflictDiffKey(forTabID: tabID)
        guard var session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(var conflict) = session.origin,
              !conflict.isResolved, !conflict.isStale || conflict.staleReason != reason else { return }
        conflict.isStale = true
        conflict.staleReason = reason
        session.origin = .externalConflict(conflict)
        gitWorkflow.diffSessionsByKey[key] = session
    }

    func markExternalConflictDiffResolvedIfNeeded(forTabID tabID: UUID, message: String) {
        let key = Self.externalConflictDiffKey(forTabID: tabID)
        guard var session = gitWorkflow.diffSessionsByKey[key],
              case .externalConflict(var conflict) = session.origin else { return }
        conflict.isStale = false
        conflict.staleReason = nil
        conflict.isResolved = true
        conflict.resolvedMessage = message
        session.origin = .externalConflict(conflict)
        gitWorkflow.diffSessionsByKey[key] = session
    }

    @discardableResult
    func applyExternalConflictReload(fromDiffKey key: String) -> Bool {
        resolveExternalConflict(key: key, reload: true)
    }

    @discardableResult
    func applyExternalConflictKeepLocal(fromDiffKey key: String) -> Bool {
        resolveExternalConflict(key: key, reload: false)
    }

    private func resolveExternalConflict(key: String, reload: Bool) -> Bool {
        guard case .externalConflict(let conflict) = gitWorkflow.diffSessionsByKey[key]?.origin,
              !conflict.isResolved else { return false }
        if reload, let issue = conflict.diskIssueMessage {
            statusMessage = issue
            return false
        }

        func reject(_ reason: String) -> Bool {
            markExternalConflictDiffStaleIfNeeded(forTabID: conflict.tabID, reason: reason)
            statusMessage = reason
            return false
        }

        guard let index = openTabs.firstIndex(where: { $0.id == conflict.tabID }),
              let url = openTabs[index].url else {
            return reject(L10n("editor.externalConflict.staleTabClosed"))
        }
        let tab = openTabs[index]
        guard tab.contentVersion == conflict.localContentVersion,
              Self.sha256Digest(of: Data(tab.content.utf8)) == conflict.localContentHash else {
            return reject(L10n("editor.externalConflict.staleLocalChanged"))
        }
        guard url.standardized == conflict.fileURL else {
            return reject(L10n("editor.externalConflict.staleDiskChanged"))
        }

        // Apply the exact bytes we verified. A second read could silently accept a newer disk edit.
        let exists = FileManager.default.fileExists(atPath: url.path)
        if conflict.diskSnapshot == nil {
            guard !reload, !exists else { return reject(L10n("editor.externalConflict.staleDiskChanged")) }
            acceptLocalChanges(at: index, snapshot: nil, hash: nil)
        } else {
            guard exists else { return reject(L10n("editor.externalConflict.staleDiskDeleted")) }
            guard let document = try? Self.readDocument(url), document.hash == conflict.diskContentHash else {
                return reject(L10n("editor.externalConflict.staleDiskChanged"))
            }
            if reload {
                applyReloadedDocument(document, at: index)
            } else {
                acceptLocalChanges(at: index, snapshot: document.snapshot, hash: document.hash)
            }
        }
        return returnToTabFromExternalConflict(key: key)
    }
}
