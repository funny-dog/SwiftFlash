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
        while let item = level.first(where: {
            let itemStd = $0.url.standardized.path
            let itemRes = $0.url.resolvingSymlinksInPath().standardized.path
            return contains(itemStd, targetStd.path, itemRes)
        }) {
            let itemStd = item.url.standardized.path
            let itemRes = item.url.resolvingSymlinksInPath().standardized.path
            if matches(itemStd, targetStd.path, itemRes) {
                explorerSelection = [item.url.standardized]
                revealRequest = UUID()
                return
            }
            item.loadChildrenIfNeeded()
            item.isExpanded = true
            level = item.children ?? []
        }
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
        let alert = NSAlert()
        alert.alertStyle = .warning
        if sources.count == 1, let only = sources.first {
            let isDir = Self.isExistingDirectory(only)
            alert.messageText = L10n("explorer.dialog.deleteTitle", only.lastPathComponent)
            alert.informativeText = L10n(isDir ? "explorer.dialog.deleteFolderMessage" : "explorer.dialog.deleteFileMessage")
        } else {
            alert.messageText = L10n("tree.trash", sources.count)
            alert.informativeText = sources.prefix(6).map(\.lastPathComponent).joined(separator: "\n")
        }
        let confirmButton = alert.addButton(withTitle: L10n("explorer.dialog.deleteConfirm"))
        confirmButton.hasDestructiveAction = true
        alert.addButton(withTitle: L10n("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        defer { explorerSelection = []; reloadWorkspace() }
        var normalizedRoot = rootURL.standardized.path
        if normalizedRoot.count > 1, normalizedRoot.hasSuffix("/") {
            normalizedRoot.removeLast()
        }
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardized.path
        let fm = FileManager.default
        var trashedNames: [String] = []

        for url in sources {
            guard fm.fileExists(atPath: url.path) else { continue }
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardized.path
            guard hasWorkspaceOpen,
                  url.standardized.path.hasPrefix(normalizedRoot + "/"),
                  !containsProjectRoot(url),
                  parent == resolvedRoot || parent.hasPrefix(resolvedRoot + "/"),
                  !url.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
                statusMessage = L10n("status.invalidPath")
                return
            }
            let folder = Self.isExistingDirectory(url)
            for ws in liveWorkspaces {
                func affected(_ tab: EditorTab) -> Bool {
                    guard tab.isDirty, let path = tab.url?.path else { return false }
                    return path == url.path || path.hasPrefix(url.path + "/")
                }
                if ws.projectSessions.contains(where: { $0.key != ws.rootURL.path && $0.value.openTabs.contains(where: affected) }) {
                    statusMessage = L10n("file.inUse", url.lastPathComponent)
                    return
                }
                for tab in ws.openTabs.filter(affected) where ws.closeTab(id: tab.id) != .closed { return }
            }
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
                for ws in liveWorkspaces { ws.closeOpenTabsForDeletedItem(at: url, isDirectory: folder) }
                trashedNames.append(url.lastPathComponent)
            } catch {
                statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
                return
            }
        }
        if !trashedNames.isEmpty {
            let summary = trashedNames.count == 1 ? trashedNames[0] : "\(trashedNames.count)"
            statusMessage = L10n("status.movedToTrashFormat", summary)
        }
    }
}
