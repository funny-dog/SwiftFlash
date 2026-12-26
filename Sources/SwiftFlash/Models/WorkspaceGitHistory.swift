import Foundation

struct GitHistoryContext: Equatable, Sendable {
    let repo: URL?
    let generation: UInt64
    let branch: String
    let lastCommit: String
}

extension WorkspaceState {
    var historyContext: GitHistoryContext {
        GitHistoryContext(repo: verifiedGitRepoTopLevel(), generation: gitContextID,
                          branch: gitBranch, lastCommit: lastCommitShortHash)
    }

    func gitHistoryPath(for tab: EditorTab) -> String? {
        guard tab.virtualKey == nil, let url = tab.url, let root = verifiedGitRepoTopLevel() else { return nil }
        return WorkspaceSearchEngine.relativePath(of: WorkspaceSearchEngine.canonicalPath(for: url),
                                                  under: WorkspaceSearchEngine.canonicalPath(for: root))
    }

    func openSelectionHistory(tab: EditorTab? = nil, range: NSRange? = nil, pane: EditorPane? = nil) {
        guard let source = tab ?? focusedTab, let path = gitHistoryPath(for: source) else {
            statusMessage = L10n("git.timeline.unavailable")
            return
        }
        let selection = range ?? selectedRange(for: source.id)
        guard selection.length > 0 else {
            statusMessage = L10n("git.timeline.selectText")
            return
        }
        promotePreviewTab(id: source.id)
        openGitHistory(.selection(path: path, source: source.id, version: source.contentVersion, range: selection), in: pane)
    }

    func openGitHistory(_ scope: GitHistoryScope = .repository, in pane: EditorPane? = nil) {
        guard verifiedGitRepoTopLevel() != nil else {
            statusMessage = L10n("git.timeline.unavailable")
            return
        }
        if let existing = openTabs.first(where: { $0.gitHistoryScope == scope }) {
            selectTab(id: existing.id, in: pane, autoSaveLeaving: false)
            return
        }
        let title: String
        switch scope {
        case .repository: title = L10n("git.timeline.title")
        case .file(let path): title = L10n("git.timeline.title") + " · " + (path as NSString).lastPathComponent
        case .selection(let path, _, _, _): title = L10n("git.timeline.selection") + " · " + (path as NSString).lastPathComponent
        case .commit(let hash): title = "Git · " + hash.prefix(8)
        }
        let id = UUID()
        var tab = EditorTab(id: id, url: nil, virtualKey: "git-history:" + id.uuidString, title: title,
                            content: "", savedContent: "", language: .plainText)
        tab.gitHistoryScope = scope
        openTabs.append(tab)
        // Looking up an unsaved selection must never implicitly write it to disk.
        selectTab(id: id, in: pane, autoSaveLeaving: false)
    }
}
