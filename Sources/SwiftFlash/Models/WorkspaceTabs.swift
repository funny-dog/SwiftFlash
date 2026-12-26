import AppKit

struct ClosedFile {
    var url: URL
    let index: Int
    let state: TabViewState?
    let secondary: Bool
    let pinned: Bool
}

struct TabSwitcherCandidate: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let disambiguatingPath: String?
    let language: CodeLanguage
    let isDirty: Bool
    let isPreview: Bool
    let isPinned: Bool
    let isMarkdownPreview: Bool
    var isPinnedSearchResult: Bool = false
    var isTerminalTool: Bool = false
}

struct TabSwitcherState: Equatable, Sendable {
    var candidates: [TabSwitcherCandidate] = []
    var selectedIndex: Int = 0
    var originalTabID: UUID? = nil
    var originalPane: EditorPane = .primary

    var selectedCandidate: TabSwitcherCandidate? {
        guard candidates.indices.contains(selectedIndex) else { return nil }
        return candidates[selectedIndex]
    }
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
        if cyclingTabs.isEmpty, tabSwitcher == nil, tabHistory.first != tab.id {
            tabHistory.removeAll { $0 == tab.id }
            tabHistory.insert(tab.id, at: 0)
        }
        guard let url = tab.url, tab.virtualKey == nil else { return }
        let paths = userDefaults.stringArray(forKey: "swiftflash.recentFiles") ?? []
        if paths.first != url.path {
            userDefaults.set([url.path] + paths.filter { $0 != url.path }.prefix(29), forKey: "swiftflash.recentFiles")
        }
    }

    // MARK: - Preview / Ephemeral Tab Helpers

    func canReplacePreviewTab(_ tab: EditorTab, for pane: EditorPane) -> Bool {
        guard tab.isPreview,
              !tab.isPinned,
              !tab.isDirty,
              tab.virtualKey == nil,
              !tab.hasExternalConflict,
              !tab.isDeletedOnDisk,
              !savingTabIDs.contains(tab.id) else {
            return false
        }
        if isSplitEditorActive {
            let otherPaneTabID = (pane == .secondary) ? activeTabID : secondaryTabID
            if otherPaneTabID == tab.id {
                return false
            }
        }
        return true
    }

    func replaceablePreviewTabID(in pane: EditorPane) -> UUID? {
        if let trackedID = previewTabIDByPane[pane],
           let trackedTab = openTabs.first(where: { $0.id == trackedID }) {
            if canReplacePreviewTab(trackedTab, for: pane) {
                return trackedID
            }
            return nil
        }
        let paneTabID = (pane == .secondary && isSplitEditorActive) ? secondaryTabID : activeTabID
        guard let paneTabID,
              let paneTab = openTabs.first(where: { $0.id == paneTabID }),
              canReplacePreviewTab(paneTab, for: pane) else {
            return nil
        }
        // Do not steal another pane's tracked preview slot.
        let otherPane: EditorPane = (pane == .secondary) ? .primary : .secondary
        if previewTabIDByPane[otherPane] == paneTabID {
            return nil
        }
        return paneTabID
    }

    func clearPreviewTabTracking(tabID: UUID) {
        for pane in [EditorPane.primary, .secondary] where previewTabIDByPane[pane] == tabID {
            previewTabIDByPane.removeValue(forKey: pane)
        }
    }

    @discardableResult
    func promotePreviewTab(id: UUID) -> Bool {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return false }
        guard openTabs[idx].isPreview else {
            clearPreviewTabTracking(tabID: id)
            return false
        }
        var tab = openTabs[idx]
        tab.isPreview = false
        openTabs[idx] = tab
        clearPreviewTabTracking(tabID: id)
        persistCurrentProjectSession()
        return true
    }

    func cleanupReplacedPreviewTab(_ oldTab: EditorTab) {
        clearPreviewTabTracking(tabID: oldTab.id)
        tabHistory.removeAll { $0 == oldTab.id }
        cyclingTabs.removeAll { $0 == oldTab.id }
        if tabSwitcher != nil {
            tabSwitcher = nil
            cyclingTabs = []
        }
        recovery.clear(oldTab.id)
        cancelModeCheck(for: oldTab.id)
        tabViewStates.removeValue(forKey: oldTab.id)
        cancelAutoSave(for: oldTab.id)
        if let oldURL = oldTab.url, isProductionDefaults {
            LSPManager.shared.notifyDocumentClosed(
                url: oldURL,
                language: oldTab.language,
                workspaceRoot: rootURL,
                ownerID: oldTab.id
            )
        }
        onTabClosed?(oldTab.id)
    }

    // MARK: - MRU Tab Switcher (Control+Tab)

    private func buildMRUOrder(current: UUID) -> [UUID] {
        let ids = openTabs.map(\.id)
        var order = [current] + tabHistory.filter { $0 != current && ids.contains($0) }
        order += ids.filter { !order.contains($0) }
        return order
    }

    func beginOrStepTabSwitcher(reverse: Bool) {
        guard openTabs.count > 1, let current = focusedTabID else { return }
        if var active = tabSwitcher, !active.candidates.isEmpty {
            let count = active.candidates.count
            active.selectedIndex = (active.selectedIndex + (reverse ? count - 1 : 1)) % count
            tabSwitcher = active
            return
        }
        let order = buildMRUOrder(current: current)
        guard order.count > 1 else { return }
        let candidates: [TabSwitcherCandidate] = order.compactMap { id in
            guard let tab = openTabs.first(where: { $0.id == id }) else { return nil }
            return TabSwitcherCandidate(
                id: tab.id,
                title: tab.title,
                disambiguatingPath: tabDisambiguatingPath(tab),
                language: tab.language,
                isDirty: tab.isDirty,
                isPreview: tab.isPreview,
                isPinned: tab.isPinned,
                isMarkdownPreview: tab.isMarkdownPreview,
                isPinnedSearchResult: tab.isPinnedSearchResult,
                isTerminalTool: tab.isTerminalToolTab
            )
        }
        guard candidates.count > 1 else { return }
        let initialIndex = reverse ? candidates.count - 1 : 1
        cyclingTabs = candidates.map(\.id)
        tabSwitcher = TabSwitcherState(
            candidates: candidates,
            selectedIndex: initialIndex,
            originalTabID: current,
            originalPane: isSplitEditorActive ? focusedEditorPane : .primary
        )
    }

    func commitTabSwitcher(overrideTabID: UUID? = nil) {
        guard let active = tabSwitcher else {
            if !cyclingTabs.isEmpty {
                cyclingTabs.removeAll()
                trackFocusedFile()
            }
            return
        }
        let targetID = overrideTabID ?? active.selectedCandidate?.id
        let originalPane = active.originalPane
        let originalTabID = active.originalTabID
        tabSwitcher = nil
        cyclingTabs = []
        guard let targetID,
              openTabs.contains(where: { $0.id == targetID }) else {
            return
        }
        if targetID != originalTabID || (isSplitEditorActive && focusedEditorPane != originalPane) {
            selectTab(id: targetID, in: originalPane)
        }
        trackFocusedFile()
    }

    func cancelTabSwitcher() {
        guard tabSwitcher != nil || !cyclingTabs.isEmpty else { return }
        let originalPane = tabSwitcher?.originalPane ?? focusedEditorPane
        tabSwitcher = nil
        cyclingTabs = []
        handlers(for: originalPane)?.focusEditor?()
    }

    func cycleTabs(reverse: Bool) {
        let ids = openTabs.map(\.id)
        guard ids.count > 1, let current = focusedTabID else { return }
        if cyclingTabs.isEmpty {
            cyclingTabs = buildMRUOrder(current: current)
        }
        guard let i = cyclingTabs.firstIndex(of: current) else { cyclingTabs = []; return }
        let count = cyclingTabs.count
        selectTab(id: cyclingTabs[(i + (reverse ? count - 1 : 1)) % count])
    }

    func rememberClosed(_ tab: EditorTab, at index: Int) {
        clearPreviewTabTracking(tabID: tab.id)
        tabHistory.removeAll { $0 == tab.id }
        cyclingTabs = []
        tabSwitcher = nil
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
            openFile(url: item.url, targetPane: secondary ? .secondary : .primary, closed: item)
            return
        }
    }

    func togglePin(_ id: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return }
        var tabs = openTabs
        var tab = tabs.remove(at: idx)
        let destination = pinnedCount - (tab.isPinned ? 1 : 0)
        tab.isPinned.toggle()
        if tab.isPinned && tab.isPreview {
            tab.isPreview = false
            clearPreviewTabTracking(tabID: tab.id)
        }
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
        for id in openTabs.filter({ !$0.isPinned && !$0.isTerminalToolTab && matches($0) }).map(\.id) {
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

    func tabDisambiguatingPath(_ tab: EditorTab) -> String? {
        guard let url = tab.url else { return nil }
        let others = openTabs.filter { $0.id != tab.id && $0.title == tab.title }.compactMap(\.url)
        guard !others.isEmpty else { return nil }
        let parts = url.deletingLastPathComponent().pathComponents
        guard !parts.isEmpty else { return nil }
        for n in 1...parts.count {
            let suffix = parts.suffix(n)
            if !others.contains(where: { $0.deletingLastPathComponent().pathComponents.suffix(n).elementsEqual(suffix) }) {
                return NSString.path(withComponents: Array(suffix))
            }
        }
        return url.deletingLastPathComponent().path
    }

    func tabLabel(_ tab: EditorTab) -> String {
        guard let disambiguator = tabDisambiguatingPath(tab) else { return tab.title }
        return tab.title + " — " + disambiguator
    }

    func relocatePreview(from key: String, to url: URL) {
        guard let idx = openTabs.firstIndex(where: { $0.virtualKey == EditorTab.markdownPreviewKeyPrefix + key }) else { return }
        let title = url.lastPathComponent
        openTabs[idx].virtualKey = EditorTab.markdownPreviewKeyPrefix + url.path
        openTabs[idx].title = L10n("editor.markdown.previewTabTitleFormat", title)
        markdownPreviewSources[openTabs[idx].id] = .init(sourceKey: url.path, sourceURL: url, sourceTitle: title)
    }
}
