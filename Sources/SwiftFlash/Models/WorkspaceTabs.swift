import AppKit

struct ClosedFile {
    var url: URL
    let index: Int
    let state: TabViewState?
    let secondary: Bool
    let pinned: Bool
}

extension WorkspaceState {
    var pinnedCount: Int { openTabs.prefix(while: \.isPinned).count }
    private var historyKey: String { hasWorkspaceOpen ? rootURL.standardized.path : "" }

    var recentFiles: [URL] {
        get {
            (userDefaults.stringArray(forKey: "swiftflash.recentFiles") ?? []).compactMap {
                FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil
            }
        }
        set { userDefaults.set(newValue.prefix(30).map(\.path), forKey: "swiftflash.recentFiles") }
    }

    func trackFocusedFile() {
        guard let tab = focusedTab else { return }
        if cyclingTabs.isEmpty, tabHistory.first != tab.id {
            tabHistory.removeAll { $0 == tab.id }
            tabHistory.insert(tab.id, at: 0)
        }
        guard let url = tab.url, tab.virtualKey == nil else { return }
        let paths = userDefaults.stringArray(forKey: "swiftflash.recentFiles") ?? []
        if paths.first != url.path {
            userDefaults.set([url.path] + paths.filter { $0 != url.path }.prefix(29), forKey: "swiftflash.recentFiles")
        }
    }

    func cycleTabs(reverse: Bool) {
        let ids = openTabs.map(\.id)
        guard ids.count > 1, let current = focusedTabID else { return }
        if cyclingTabs.isEmpty {
            cyclingTabs = [current] + tabHistory.filter { $0 != current && ids.contains($0) }
            cyclingTabs += ids.filter { !cyclingTabs.contains($0) }
        }
        guard let i = cyclingTabs.firstIndex(of: current) else { cyclingTabs = []; return }
        let count = cyclingTabs.count
        selectTab(id: cyclingTabs[(i + (reverse ? count - 1 : 1)) % count])
    }

    func rememberClosed(_ tab: EditorTab, at index: Int) {
        tabHistory.removeAll { $0 == tab.id }
        cyclingTabs = []
        guard let url = tab.url, tab.virtualKey == nil else { return }
        let item = ClosedFile(url: url, index: index, state: tabViewStates[tab.id],
                              secondary: isSplitEditorActive && secondaryTabID == tab.id && activeTabID != tab.id,
                              pinned: tab.isPinned)
        closedFiles[historyKey] = [item] + (closedFiles[historyKey] ?? []).prefix(29)
    }

    func reopenClosedFile() {
        let key = historyKey
        while closedFiles[key]?.isEmpty == false {
            guard let item = closedFiles[key]?.removeFirst() else { break }
            guard FileManager.default.fileExists(atPath: item.url.path) else {
                statusMessage = L10n("status.externalFileDeletedFormat", item.url.lastPathComponent)
                continue
            }
            if let existing = openTabs.first(where: { $0.url == item.url }) {
                selectTab(id: existing.id)
                return
            }
            let secondary = item.secondary && activeTabID != nil
            let previous = activeTabID
            openFile(url: item.url, targetPane: secondary ? .secondary : .primary)
            guard let idx = openTabs.firstIndex(where: { $0.url == item.url }) else { return }
            var tabs = openTabs
            var restored = tabs.remove(at: idx)
            restored.isPinned = item.pinned
            tabViewStates[restored.id] = item.state
            let index = item.pinned ? min(item.index, pinnedCount) : max(item.index, pinnedCount)
            tabs.insert(restored, at: min(index, tabs.count))
            openTabs = tabs
            if secondary {
                activeTabID = previous
                openInSecondaryPane(tabID: restored.id)
            }
            persistCurrentProjectSession()
            return
        }
    }

    func togglePin(_ id: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return }
        var tabs = openTabs
        var tab = tabs.remove(at: idx)
        let destination = pinnedCount - (tab.isPinned ? 1 : 0)
        tab.isPinned.toggle()
        tabs.insert(tab, at: destination)
        openTabs = tabs
        persistCurrentProjectSession()
    }

    func moveTab(_ id: UUID, to target: UUID) {
        guard let from = openTabs.firstIndex(where: { $0.id == id }),
              let to = openTabs.firstIndex(where: { $0.id == target }), from != to,
              openTabs[from].isPinned == openTabs[to].isPinned else { return }
        var tabs = openTabs
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: to)
        openTabs = tabs
        persistCurrentProjectSession()
    }

    @discardableResult
    func closeMatchingTabs(_ matches: (EditorTab) -> Bool) -> TabCloseResult {
        for id in openTabs.filter({ !$0.isPinned && matches($0) }).map(\.id) {
            let result = closeTab(id: id)
            if result == .cancelled || result == .saveFailed { return result }
        }
        return .closed
    }

    @discardableResult
    func closeTabs(onLeft: Bool, of id: UUID) -> TabCloseResult {
        guard let index = openTabs.firstIndex(where: { $0.id == id }) else { return .notFound }
        let ids = Set((onLeft ? openTabs[..<index] : openTabs[(index+1)...]).map(\.id))
        return closeMatchingTabs { ids.contains($0.id) }
    }

    func tabLabel(_ tab: EditorTab) -> String {
        guard let url = tab.url else { return tab.title }
        let others = openTabs.filter { $0.id != tab.id && $0.title == tab.title }.compactMap(\.url)
        guard !others.isEmpty else { return tab.title }
        let parts = url.deletingLastPathComponent().pathComponents
        guard !parts.isEmpty else { return tab.title }
        for n in 1...parts.count {
            let suffix = parts.suffix(n)
            if !others.contains(where: { $0.deletingLastPathComponent().pathComponents.suffix(n).elementsEqual(suffix) }) {
                return tab.title + " — " + NSString.path(withComponents: Array(suffix))
            }
        }
        return url.path
    }

    func relocatePreview(from key: String, to url: URL) {
        guard let idx = openTabs.firstIndex(where: { $0.virtualKey == EditorTab.markdownPreviewKeyPrefix + key }) else { return }
        let title = url.lastPathComponent
        openTabs[idx].virtualKey = EditorTab.markdownPreviewKeyPrefix + url.path
        openTabs[idx].title = L10n("editor.markdown.previewTabTitleFormat", title)
        markdownPreviewSources[openTabs[idx].id] = .init(sourceKey: url.path, sourceURL: url, sourceTitle: title)
    }
}
