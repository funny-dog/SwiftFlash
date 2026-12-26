import AppKit
import CoreTransferable
import UniformTypeIdentifiers

struct ExplorerDrag: Codable, Transferable {
    let urls: [URL]
    let owner: UUID?
    var tabID: UUID?

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "dev.swiftflash.files")).visibility(.ownProcess)
        ProxyRepresentation(importing: { (tab: DraggedTab) in ExplorerDrag(urls: [], owner: nil, tabID: tab.id) })
        ProxyRepresentation(exporting: { item -> URL in
            guard let first = item.urls.first else { throw CocoaError(.fileNoSuchFile) }
            return first
        }, importing: { ExplorerDrag(urls: [$0], owner: nil) })
    }
}

struct ExplorerFilter: Sendable {
    let showHidden: Bool
    let ignores: WorkspaceSearchEngine.CompiledGlobMatcher

    init(showHidden: Bool = true, excluded: String = "") {
        self.showHidden = showHidden
        ignores = .init(rawGlobs: excluded)
    }

    func allows(_ relative: String) -> Bool {
        var path = ""
        for part in relative.split(separator: "/") {
            if FileItem.ignoredNames.contains(String(part)) || (!showHidden && part.hasPrefix(".")) { return false }
            if !ignores.isEmpty {
                path += (path.isEmpty ? "" : "/") + part
                if ignores.matches(relativePath: path) || ignores.matches(relativePath: path + "/") { return false }
            }
        }
        return true
    }
}

extension URL {
    func relocated(from old: URL, to new: URL) -> URL {
        if path == old.path { return new }
        guard path.hasPrefix(old.path + "/") else { return self }
        return new.appendingPathComponent(String(path.dropFirst(old.path.count + 1)))
    }
}

extension WorkspaceState {
    var liveWorkspaces: [WorkspaceState] {
        if isProductionDefaults, let delegate = NSApp?.delegate as? AppDelegate {
            return delegate.workspaces
        }
        return [self]
    }

    func isFileInUse(_ url: URL, excluding id: UUID? = nil, includeChildren: Bool = false) -> Bool {
        let path = url.resolvingSymlinksInPath().standardized.path
        let identity = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        func matches(_ tab: EditorTab) -> Bool {
            guard tab.id != id, let target = tab.url else { return false }
            let candidate = target.resolvingSymlinksInPath().standardized.path
            if candidate == path || (includeChildren && candidate.hasPrefix(path + "/")) { return true }
            if let identity, let other = try? target.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier {
                return identity.isEqual(other)
            }
            return false
        }
        return liveWorkspaces.contains { ws in
            ws.openTabs.contains(where: matches) || ws.projectSessions.contains { key, snapshot in
                key != ws.rootURL.path && snapshot.openTabs.contains(where: matches)
            }
        }
    }

    func openDropped(_ items: [ExplorerDrag], pane: EditorPane? = nil) -> Bool {
        let urls = items.flatMap(\.urls).filter(\.isFileURL)
        guard !urls.isEmpty else { return false }
        if let pane, isSplitEditorActive { focusPane(pane) }
        openExternalURLs(urls)
        return true
    }

    func expandDirectory(at url: URL) {
        guard hasWorkspaceOpen else { return }
        let targetStd = url.standardized
        let rootStd = rootURL.standardized
        let targetResolved = targetStd.resolvingSymlinksInPath().standardized
        let rootResolved = rootStd.resolvingSymlinksInPath().standardized
        if targetStd.path == rootStd.path || targetResolved.path == rootResolved.path {
            return
        }
        let inStdRoot = targetStd.path.hasPrefix(rootStd.path + "/")
        let inResolvedRoot = targetResolved.path.hasPrefix(rootResolved.path + "/")
        guard inStdRoot || inResolvedRoot else { return }

        func matches(_ itemPath: String, _ resolvedItemPath: String) -> Bool {
            itemPath == targetStd.path || resolvedItemPath == targetResolved.path
        }
        func contains(_ itemPath: String, _ resolvedItemPath: String) -> Bool {
            itemPath == targetStd.path
                || targetStd.path.hasPrefix(itemPath + "/")
                || resolvedItemPath == targetResolved.path
                || targetResolved.path.hasPrefix(resolvedItemPath + "/")
        }
        var level = rootItems
        var didChange = false
        while let item = level.first(where: {
            guard $0.isDirectory else { return false }
            let itemStd = $0.url.standardized.path
            let itemRes = $0.url.resolvingSymlinksInPath().standardized.path
            return contains(itemStd, itemRes)
        }) {
            let itemStd = item.url.standardized.path
            let itemRes = item.url.resolvingSymlinksInPath().standardized.path
            item.loadChildrenIfNeeded()
            if !item.isExpanded {
                item.isExpanded = true
                didChange = true
            }
            if matches(itemStd, itemRes) {
                if didChange { explorerTreeRevision &+= 1 }
                return
            }
            level = item.children ?? []
        }
        if didChange { explorerTreeRevision &+= 1 }
    }

    /// Expands a directory on demand. When `compactFolders` is enabled, continues expanding through
    /// consecutive single-visible-directory children without scanning unrelated or collapsed subtrees.
    func expandDirectoryOnDemand(_ item: FileItem, compactFolders: Bool) {
        guard item.isDirectory else { return }
        let visibleColorPaths: Set<String>? = {
            guard case .color(let color) = fileTagFilter else { return nil }
            return fileTags.visiblePaths(matching: color)
        }()
        let filterColor: FileTagColor? = {
            if case .color(let color) = fileTagFilter { return color }
            return nil
        }()

        func isVisible(_ candidate: FileItem, parentMatchedColor: Bool) -> Bool {
            switch fileTagFilter {
            case .all:
                return true
            case .color:
                guard let rel = normalizedWorkspaceRelativePath(for: candidate.url) else { return false }
                return parentMatchedColor || (visibleColorPaths?.contains(rel) == true)
            case .untagged:
                guard let rel = normalizedWorkspaceRelativePath(for: candidate.url) else { return true }
                return fileTags.tags[rel] == nil
            }
        }

        func hasAncestorMatchedColor(_ url: URL) -> Bool {
            guard let filterColor, let rel = normalizedWorkspaceRelativePath(for: url) else { return false }
            var parts = rel.split(separator: "/").map(String.init)
            var prefix = ""
            while !parts.isEmpty {
                let seg = parts.removeFirst()
                prefix = prefix.isEmpty ? seg : "\(prefix)/\(seg)"
                if fileTags.tags[prefix] == filterColor { return true }
            }
            return false
        }

        var current = item
        var steps = 0
        var parentMatchedColor = hasAncestorMatchedColor(item.url)
        while current.isDirectory && steps < FileTreeLayoutBuilder.maxCompactChainDepth {
            current.loadChildrenIfNeeded()
            current.isExpanded = true
            steps += 1
            guard compactFolders, let children = current.children else { break }
            let visibleChildren = children.filter { isVisible($0, parentMatchedColor: parentMatchedColor) }
            guard visibleChildren.count == 1,
                  let onlyChild = visibleChildren.first,
                  onlyChild.isDirectory else {
                break
            }
            if let filterColor,
               let rel = normalizedWorkspaceRelativePath(for: onlyChild.url),
               fileTags.tags[rel] == filterColor {
                parentMatchedColor = true
            }
            current = onlyChild
        }
        explorerTreeRevision &+= 1
    }

    func collapseDirectoryChain(_ segments: [FileItem]) {
        var didChange = false
        for segment in segments where segment.isDirectory && segment.isExpanded {
            segment.isExpanded = false
            didChange = true
        }
        if didChange {
            explorerTreeRevision &+= 1
        }
    }

    func toggleDirectoryRowExpansion(_ segments: [FileItem], compactFolders: Bool) {
        guard let tail = segments.last, tail.isDirectory else { return }
        if tail.isExpanded {
            collapseDirectoryChain(segments)
        } else {
            expandDirectoryOnDemand(tail, compactFolders: compactFolders)
        }
    }

    func revealFile(_ url: URL?, explicit: Bool = true) {
        guard let url, hasWorkspaceOpen else {
            if explicit { statusMessage = L10n("tree.outside") }
            return
        }
        let targetStd = url.standardized
        let rootStd = rootURL.standardized
        let targetResolved = targetStd.resolvingSymlinksInPath().standardized
        let rootResolved = rootStd.resolvingSymlinksInPath().standardized
        let inStdRoot = targetStd.path.hasPrefix(rootStd.path + "/")
        let inResolvedRoot = targetResolved.path.hasPrefix(rootResolved.path + "/")
        guard inStdRoot || inResolvedRoot else {
            if explicit { statusMessage = L10n("tree.outside") }
            return
        }
        if explicit { onEnsureSidebarModeAction?(.explorer) }
        func matches(_ itemPath: String, _ targetPath: String, _ resolvedItemPath: String) -> Bool {
            itemPath == targetPath || resolvedItemPath == targetResolved.path
        }
        func contains(_ itemPath: String, _ targetPath: String, _ resolvedItemPath: String) -> Bool {
            itemPath == targetPath
                || targetPath.hasPrefix(itemPath + "/")
                || resolvedItemPath == targetResolved.path
                || targetResolved.path.hasPrefix(resolvedItemPath + "/")
        }
        var level = rootItems
        var didExpand = false
        while let item = level.first(where: {
            let itemStd = $0.url.standardized.path
            let itemRes = $0.url.resolvingSymlinksInPath().standardized.path
            return contains(itemStd, targetStd.path, itemRes)
        }) {
            let itemStd = item.url.standardized.path
            let itemRes = item.url.resolvingSymlinksInPath().standardized.path
            if matches(itemStd, targetStd.path, itemRes) {
                if didExpand { explorerTreeRevision &+= 1 }
                explorerSelection = [item.url.standardized]
                revealRequest = UUID()
                return
            }
            item.loadChildrenIfNeeded()
            if !item.isExpanded {
                item.isExpanded = true
                didExpand = true
            }
            level = item.children ?? []
        }
        if didExpand { explorerTreeRevision &+= 1 }
        if explicit { statusMessage = L10n("tree.hidden") }
    }

    func copyFileName(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.lastPathComponent, forType: .string)
    }

    func copyFiles(_ files: [URL], cut: Bool) {
        guard !files.isEmpty else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects(files as [NSURL])
        cutChangeCount = cut ? board.changeCount : nil
    }

    func pasteFiles(into directory: URL, move: Bool = false) {
        let board = NSPasteboard.general
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return }
        let shouldMove = move || cutChangeCount == board.changeCount
        cutChangeCount = nil
        Task { await transferFiles(urls, into: directory, move: shouldMove) }
    }

    func dropFiles(_ items: [ExplorerDrag], into directory: URL) -> Bool {
        let move = items.allSatisfy { $0.owner == workspaceID } && !NSEvent.modifierFlags.contains(.option)
        let urls = items.flatMap(\.urls)
        guard !urls.isEmpty else { return false }
        Task { await transferFiles(urls, into: directory, move: move) }
        return true
    }

    nonisolated static func topLevelItems(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls.filter(\.isFileURL).map(\.standardizedFileURL).sorted(by: { $0.path.count < $1.path.count }) {
            if !result.contains(where: { url.path == $0.path || url.path.hasPrefix($0.path + "/") }) {
                result.append(url)
            }
        }
        return result
    }

    func containsProjectRoot(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardized.path
        return liveWorkspaces.contains { ws in
            ws.windowProjects.contains {
                let root = $0.resolvingSymlinksInPath().standardized.path
                return root == path || root.hasPrefix(path + "/")
            }
        }
    }

    func transferFiles(_ urls: [URL], into directory: URL, move: Bool) async {
        let fm = FileManager.default
        let root = rootURL
        let base = root.resolvingSymlinksInPath().standardized.path
        let dest = directory.resolvingSymlinksInPath().standardized.path
        guard hasWorkspaceOpen, Self.isExistingDirectory(directory),
              dest == base || dest.hasPrefix(base + "/"), !dest.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else {
            statusMessage = L10n("status.invalidPath")
            return
        }
        var changed = false
        defer {
            if changed && rootURL == root {
                explorerSelection = []
                reloadWorkspace(ensuringExpanded: [directory])
            }
        }
        for source in Self.topLevelItems(urls) {
            guard rootURL == root else { break }
            let path = source.resolvingSymlinksInPath().standardized.path
            let folder = Self.isExistingDirectory(source)
            let name = source.lastPathComponent
            guard path != "/", path != base, !move || !folder || !containsProjectRoot(source),
                  !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }),
                  dest != path, !dest.hasPrefix(path + "/"),
                  !source.standardized.path.hasPrefix(root.path + "/") || path.hasPrefix(base + "/"),
                  (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  validatedRelativeURL(named: name, inside: directory) != nil else {
                statusMessage = L10n("status.invalidPath")
                break
            }
            var target = directory.appendingPathComponent(name, isDirectory: folder)
            let same = target.resolvingSymlinksInPath().path == path
            if same && move { continue }
            var replace = false
            if fm.fileExists(atPath: target.path) {
                if !same {
                    let alert = NSAlert()
                    alert.messageText = L10n("status.itemExistsFormat", name)
                    alert.addButton(withTitle: L10n("tree.both"))
                    alert.addButton(withTitle: L10n("common.cancel"))
                    if !containsProjectRoot(target), !isFileInUse(target, includeChildren: true), !path.hasPrefix(target.resolvingSymlinksInPath().path + "/"),
                       (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false {
                        alert.addButton(withTitle: L10n("tree.replace"))
                    }
                    let response = alert.runModal()
                    if response == .alertSecondButtonReturn { break }
                    replace = response == .alertThirdButtonReturn
                }
                if !replace {
                    let ext = folder || source.pathExtension.isEmpty ? "" : "." + source.pathExtension
                    var n = 2
                    repeat {
                        target = directory.appendingPathComponent(String(name.dropLast(ext.count)) + " \(n)" + ext, isDirectory: folder)
                        n += 1
                    } while fm.fileExists(atPath: target.path)
                }
            }
            guard !isFileInUse(target, includeChildren: true) else {
                statusMessage = L10n("file.inUse", target.lastPathComponent)
                break
            }
            var displaced: NSURL?
            do {
                let destination = target
                if replace {
                    try fm.trashItem(at: destination, resultingItemURL: &displaced)
                }
                try await Task.detached(priority: .userInitiated) {
                    guard directory.resolvingSymlinksInPath().standardized.path == dest,
                          source.resolvingSymlinksInPath().standardized.path == path else {
                        throw CocoaError(.fileWriteInvalidFileName)
                    }
                    if move {
                        try FileManager.default.moveItem(at: source, to: destination)
                    } else {
                        try FileManager.default.copyItem(at: source, to: destination)
                    }
                }.value
                changed = true
                if move {
                    for ws in liveWorkspaces {
                        ws.updateOpenTabsForRenamedItem(from: source, to: target, isDirectory: folder)
                    }
                }
            } catch {
                statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
                if let original = displaced as URL? {
                    changed = true
                    do { try fm.moveItem(at: original, to: target) }
                    catch { statusMessage += " — " + original.path + " — " + error.localizedDescription }
                }
                break
            }
        }
    }

    func trashFiles(_ urls: [URL]) {
        let sources = Self.topLevelItems(urls)
        guard !sources.isEmpty else { return }
        explorerPendingPermanentDelete = nil
        let result = performDeleteItems(sources, permanently: false)
        if !result.deletedNames.isEmpty {
            let summary = result.deletedNames.count == 1 ? result.deletedNames[0] : "\(result.deletedNames.count)"
            statusMessage = L10n("status.movedToTrashFormat", summary)
            if !result.trashedRecords.isEmpty {
                presentTrashUndoNotice(result.trashedRecords, summary: summary)
            }
        }
    }

    func requestPermanentDelete(_ urls: [URL], anchor: URL? = nil) {
        let sources = Self.topLevelItems(urls)
        guard !sources.isEmpty, hasWorkspaceOpen else { return }
        explorerInlineEdit = nil
        onEnsureSidebarModeAction?(.explorer)
        let anchorURL: URL
        if let anchor {
            let anchorStd = anchor.standardized
            if sources.contains(where: { anchorStd.path == $0.standardized.path || anchorStd.path.hasPrefix($0.standardized.path + "/") }) {
                anchorURL = anchorStd
            } else {
                anchorURL = sources[0].standardized
            }
        } else {
            anchorURL = sources[0].standardized
        }
        expandDirectory(at: anchorURL.deletingLastPathComponent())
        explorerPendingPermanentDelete = ExplorerPendingPermanentDelete(
            id: UUID(),
            anchorURL: anchorURL,
            targets: sources
        )
    }

    func cancelPendingPermanentDelete() {
        explorerPendingPermanentDelete = nil
    }

    @discardableResult
    func confirmPendingPermanentDelete() -> Bool {
        guard let pending = explorerPendingPermanentDelete else { return false }
        explorerPendingPermanentDelete = nil
        let result = performDeleteItems(pending.targets, permanently: true)
        if !result.deletedNames.isEmpty {
            let summary = result.deletedNames.count == 1 ? result.deletedNames[0] : "\(result.deletedNames.count)"
            statusMessage = L10n("status.deletedPermanentlyFormat", summary)
            return true
        }
        return false
    }

    private func presentTrashUndoNotice(_ records: [TrashedFileRecord], summary: String) {
        explorerTrashUndoDismissTask?.cancel()
        let noticeID = UUID()
        explorerTrashUndoNotice = ExplorerTrashUndoNotice(
            id: noticeID,
            items: records,
            summaryName: summary
        )
        scheduleTrashUndoAutoDismiss(for: noticeID, delaySeconds: 6)
    }

    private func scheduleTrashUndoAutoDismiss(for noticeID: UUID, delaySeconds: Double) {
        explorerTrashUndoDismissTask?.cancel()
        explorerTrashUndoDismissTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.5, delaySeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.explorerTrashUndoNotice?.id == noticeID else { return }
            self.explorerTrashUndoNotice = nil
            self.explorerTrashUndoDismissTask = nil
        }
    }

    func setTrashUndoBannerHovered(_ hovered: Bool) {
        guard let notice = explorerTrashUndoNotice else { return }
        if hovered {
            explorerTrashUndoDismissTask?.cancel()
            explorerTrashUndoDismissTask = nil
        } else {
            scheduleTrashUndoAutoDismiss(for: notice.id, delaySeconds: 3)
        }
    }

    func dismissTrashUndoNotice() {
        explorerTrashUndoDismissTask?.cancel()
        explorerTrashUndoDismissTask = nil
        explorerTrashUndoNotice = nil
    }

    @discardableResult
    func undoLastTrash() -> Bool {
        guard let notice = explorerTrashUndoNotice else { return false }
        dismissTrashUndoNotice()

        let fm = FileManager.default
        var restoredURLs: [URL] = []
        var parentDirs: [URL] = []

        for record in notice.items.reversed() {
            guard fm.fileExists(atPath: record.trashedURL.path) else { continue }
            let target = record.originalURL.standardized
            if fm.fileExists(atPath: target.path) {
                statusMessage = L10n("status.itemExistsFormat", target.lastPathComponent)
                continue
            }
            let parent = target.deletingLastPathComponent()
            do {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                try fm.moveItem(at: record.trashedURL, to: target)
                restoredURLs.append(target)
                parentDirs.append(parent)
            } catch {
                statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
            }
        }

        guard !restoredURLs.isEmpty else { return false }
        reloadWorkspace(ensuringExpanded: parentDirs)
        explorerSelection = Set(restoredURLs)
        revealRequest = UUID()
        let summary = restoredURLs.count == 1 ? restoredURLs[0].lastPathComponent : "\(restoredURLs.count)"
        statusMessage = L10n("status.restoredFromTrashFormat", summary)
        return true
    }

    private func performDeleteItems(_ sources: [URL], permanently: Bool) -> (deletedNames: [String], trashedRecords: [TrashedFileRecord]) {
        defer { explorerSelection = []; reloadWorkspace() }
        var normalizedRoot = rootURL.standardized.path
        if normalizedRoot.count > 1, normalizedRoot.hasSuffix("/") {
            normalizedRoot.removeLast()
        }
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardized.path
        let fm = FileManager.default
        var deletedNames: [String] = []
        var trashedRecords: [TrashedFileRecord] = []

        for url in sources {
            guard fm.fileExists(atPath: url.path) else { continue }
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardized.path
            guard hasWorkspaceOpen,
                  url.standardized.path.hasPrefix(normalizedRoot + "/"),
                  !containsProjectRoot(url),
                  parent == resolvedRoot || parent.hasPrefix(resolvedRoot + "/"),
                  !url.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
                statusMessage = L10n("status.invalidPath")
                return (deletedNames, trashedRecords)
            }
            let folder = Self.isExistingDirectory(url)
            for ws in liveWorkspaces {
                func affected(_ tab: EditorTab) -> Bool {
                    guard tab.isDirty, let path = tab.url?.path else { return false }
                    return path == url.path || path.hasPrefix(url.path + "/")
                }
                if ws.projectSessions.contains(where: { $0.key != ws.rootURL.path && $0.value.openTabs.contains(where: affected) }) {
                    statusMessage = L10n("file.inUse", url.lastPathComponent)
                    return (deletedNames, trashedRecords)
                }
                for tab in ws.openTabs.filter(affected) where ws.closeTab(id: tab.id) != .closed {
                    return (deletedNames, trashedRecords)
                }
            }
            do {
                if permanently {
                    try fm.removeItem(at: url)
                } else {
                    var resultingURL: NSURL? = nil
                    try fm.trashItem(at: url, resultingItemURL: &resultingURL)
                    if let trashed = resultingURL as URL? {
                        trashedRecords.append(TrashedFileRecord(
                            originalURL: url.standardized,
                            trashedURL: trashed,
                            isDirectory: folder
                        ))
                    }
                }
                for ws in liveWorkspaces { ws.closeOpenTabsForDeletedItem(at: url, isDirectory: folder) }
                deletedNames.append(url.lastPathComponent)
            } catch {
                statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
                return (deletedNames, trashedRecords)
            }
        }
        return (deletedNames, trashedRecords)
    }
}
