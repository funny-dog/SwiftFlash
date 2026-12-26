import AppKit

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

        // diff accepts one input on stdin. Keep the second decoded buffer private.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("right")
        try Data(new.utf8).write(to: file)
        let flags = ignoreWhitespace ? ["-w"] : []
        let result = ProcessRunner.run(executablePath: "/usr/bin/diff",
            arguments: flags + ["-u", "-L", left.path, "-L", right.path, "-", file.path],
            stdinData: Data(old.utf8), maxStdoutBytes: GitService.maxDiffOutputBytes, timeoutSeconds: 5)
        try Task.checkCancellation()
        guard !result.timedOut, result.exitCode == 0 || result.exitCode == 1 else { throw CocoaError(.fileReadUnknown) }
        return GitService.parseSideBySideDiff(result.stdout)
    }
}
