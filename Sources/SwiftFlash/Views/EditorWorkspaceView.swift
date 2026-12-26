import SwiftUI
import UniformTypeIdentifiers

struct DraggedTab: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "dev.swiftflash.tab")).visibility(.ownProcess)
    }
}

struct EditorWorkspaceView: View {
    @State private var dropTarget: UUID?
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var findState: EditorFindState
    @ObservedObject private var navHistory: NavigationHistory
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var taskRunner: TaskRunnerState
    @ObservedObject private var aiSettings = AIAssistantSettings.shared

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.findState = workspace.findState
        self.navHistory = workspace.navigationHistory
        self.editorStatus = workspace.editorStatus
        self.taskRunner = workspace.taskRunner
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        VStack(spacing: 0) {
            tabBar
                .layoutPriority(1)

            if workspace.activeTab != nil {
                if (findState.isFindBarVisible || findState.isGoToLineVisible),
                   !(workspace.focusedTab?.isTerminalToolTab == true), workspace.focusedTab?.gitHistoryScope == nil {
                    EditorFindBarView(workspace: workspace, findState: findState)
                        .layoutPriority(1)
                }

                if workspace.isSplitEditorActive {
                    HSplitView {
                        editorPaneView(pane: .primary, tab: workspace.activeTab)
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)

                        editorPaneView(pane: .secondary, tab: workspace.secondaryTab ?? workspace.activeTab)
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    editorPaneView(pane: .primary, tab: workspace.activeTab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                welcomeEmptyState
                    .dropDestination(for: ExplorerDrag.self) { items, _ in workspace.openDropped(items) }
            }
        }
        .background(isFloating ? Color.clear : Color(nsColor: ZedTheme.background))
        .sheet(item: $workspace.historyTab) { target in
            if let store = workspace.fileHistory {
                FileHistoryView(workspace: workspace, target: target, store: store)
            }
        }
        .sheet(item: $workspace.pendingRefactorPlan) { plan in
            RefactorPreviewSheetView(workspace: workspace, plan: plan)
        }
        .sheet(item: $workspace.activeLocationPicker) { picker in
            MultiLocationPickerSheetView(workspace: workspace, picker: picker)
        }
    }

    // MARK: - Primary Tab Bar

    private func tabList(isFloating: Bool, isCompact: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isFloating ? 4 : 0) {
                ForEach(workspace.openTabs) { tab in
                    let isActive = (!workspace.isSplitEditorActive && tab.id == workspace.activeTabID)
                        || (workspace.isSplitEditorActive && tab.id == workspace.focusedTabID)
                    TabItemView(
                        tab: tab,
                        title: workspace.tabLabel(tab),
                        isActive: isActive,
                        isFloating: isFloating,
                        isCompact: isCompact,
                        onSelect: {
                            if (NSApp.currentEvent?.clickCount ?? 1) >= 2, tab.isPreview {
                                workspace.promotePreviewTab(id: tab.id)
                            }
                            workspace.selectTab(id: tab.id)
                        },
                        onClose: {
                            if tab.isTerminalToolTab {
                                workspace.moveTerminalBackToPanel(showPanel: true)
                            } else {
                                workspace.closeTab(id: tab.id)
                            }
                        }
                    )
                    .help(tab.isTerminalToolTab ? L10n("terminal.tab.moveBackTooltip") : (tab.url?.path ?? tab.title))
                    .id(tab.id)
                    .draggable(DraggedTab(id: tab.id))
                    .overlay(alignment: .leading) {
                        if dropTarget == tab.id { Color(nsColor: ZedTheme.cursor).frame(width: 2) }
                    }
                    .dropDestination(for: DraggedTab.self) { items, _ in
                        guard let source = items.first else { return false }
                        workspace.moveTab(source.id, to: tab.id)
                        return true
                    } isTargeted: { hovering in
                        if hovering { dropTarget = tab.id } else if dropTarget == tab.id { dropTarget = nil }
                    }
                    .contextMenu {
                        if tab.isTerminalToolTab {
                            Button(L10n("terminal.tab.moveBackToPanelKeepSession")) {
                                workspace.moveTerminalBackToPanel(showPanel: true)
                            }
                            Divider()
                            Button(L10n("panel.dock.bottom")) {
                                workspace.setToolPanelDockPosition(.bottom)
                                workspace.moveTerminalBackToPanel(showPanel: true)
                            }
                            Button(L10n("panel.dock.right")) {
                                workspace.setToolPanelDockPosition(.right)
                                workspace.moveTerminalBackToPanel(showPanel: true)
                            }
                        } else {
                        Button(L10n(tab.isPinned ? "tab.unpin" : "tab.pin")) { workspace.togglePin(tab.id) }
                        Button(L10n("tab.context.openToSide")) {
                            workspace.openInSecondaryPane(tabID: tab.id)
                        }
                        if tab.language == .markdown && !tab.isMarkdownPreview {
                            Button(L10n("tab.context.openPreviewToSide")) {
                                workspace.openMarkdownPreview(for: tab, fullOnly: false)
                            }
                        }
                        Divider()
                        Button(L10n("tab.context.close")) {
                            workspace.closeTab(id: tab.id)
                        }
                        Button(L10n("tab.context.closeOthers")) {
                            workspace.closeOtherTabs(keeping: tab.id)
                        }
                        Button(L10n("tab.context.closeToRight")) {
                            workspace.closeTabsToRight(of: tab.id)
                        }
                        Button(L10n("tab.closeLeft")) { workspace.closeTabs(onLeft: true, of: tab.id) }
                        Button(L10n("tab.closeAll")) { workspace.closeMatchingTabs { _ in true } }
                        Button(L10n("tab.closeSaved")) { workspace.closeMatchingTabs { !$0.isDirty } }
                        Button(L10n("tab.reopen")) { workspace.reopenClosedFile() }
                        if let url = tab.url {
                            Divider()
                            if tab.virtualKey == nil {
                                CompareFileMenu(workspace: workspace, url: url)
                                Button(L10n("history.title")) { workspace.showFileHistory(for: tab) }
                            }
                            Button(L10n("file.revert")) { workspace.revertFile(tab) }
                            Button(L10n("tree.reveal")) { workspace.revealFile(url) }
                            Button(L10n("tree.copyName")) { workspace.copyFileName(url) }
                            Divider()
                            Button(L10n("explorer.context.copyPath")) {
                                workspace.copyPathToPasteboard(url, relative: false)
                            }
                            Button(L10n("explorer.context.copyRelativePath")) {
                                workspace.copyPathToPasteboard(url, relative: true)
                            }
                            Button(L10n("explorer.context.revealInFinder")) {
                                workspace.revealInFinder(url)
                            }
                        }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, isFloating ? 8 : 0)
        }
    }

    private var tabBar: some View {
        let style = themeManager.windowLayoutStyle
        let isFloating = style == .floatingIslands
        let isCompact = style == .compact
        return Group {
            if isCompact {
                compactTabBar
            } else {
                standardTabBar(isFloating: isFloating)
            }
        }
    }

    private var compactTabBar: some View {
        let navIcon = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.05, minimum: 12)
        return GeometryReader { geo in
            let w = geo.size.width
            let sidebarCollapsed = !workspace.isSidebarVisible
            let showInlineGit = sidebarCollapsed && workspace.hasWorkspaceOpen && workspace.isGitRepository && w >= 720
            let showInlineProject = sidebarCollapsed && w >= 520
            let showInlineRunTest = w >= (sidebarCollapsed ? 620 : 480)
            let showInlineTerminalAndAI = w >= (sidebarCollapsed ? 560 : 420)
            let showInlineUtilities = w >= (sidebarCollapsed ? 780 : 620)
            let showInlineBackForward = w >= (sidebarCollapsed ? 860 : 700)

            ZStack {
                Color(nsColor: ZedTheme.tabBarBackground)
                TitlebarWindowDragArea()

                HStack(spacing: 0) {
                    if sidebarCollapsed {
                        if !workspace.isWindowFullScreen {
                            Color.clear.frame(width: 72, height: 1)
                        } else {
                            Spacer().frame(width: 6)
                        }
                        ChromeGhostIconButton(
                            icon: "sidebar.left",
                            iconSize: navIcon,
                            isActive: false,
                            helpText: L10n("header.sidebar.help")
                        ) {
                            workspace.onToggleSidebarAction?()
                        }
                        .padding(.trailing, 4)
                    }

                    if showInlineBackForward {
                        HStack(spacing: 1) {
                            ChromeGhostIconButton(
                                icon: "chevron.left",
                                iconSize: navIcon - 1,
                                isDisabled: !navHistory.canGoBack,
                                helpText: L10n("menu.go.back") + " (⌃-)"
                            ) {
                                workspace.navigateBack()
                            }
                            ChromeGhostIconButton(
                                icon: "chevron.right",
                                iconSize: navIcon - 1,
                                isDisabled: !navHistory.canGoForward,
                                helpText: L10n("menu.go.forward") + " (⌃⇧-)"
                            ) {
                                workspace.navigateForward()
                            }
                        }
                        .padding(.horizontal, 4)
                    }

                    ScrollViewReader { reader in
                        tabList(isFloating: false, isCompact: true)
                            .onChange(of: workspace.focusedTabID, initial: true) { _, id in
                                if let id { reader.scrollTo(id) }
                            }
                            .onChange(of: dropTarget) { _, id in
                                if let id { reader.scrollTo(id, anchor: .center) }
                            }
                    }

                    // Compact trailing actions with overflow into More menu
                    HStack(spacing: 2) {
                        if showInlineProject {
                            Button {
                                if workspace.hasWorkspaceOpen {
                                    workspace.toggleOverlay(.projectSwitcher)
                                } else {
                                    workspace.openFolderPanel()
                                }
                            } label: {
                                Text(workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("menu.file.openFolder"))
                                    .font(themeManager.uiSwiftUIFont(size: themeManager.uiCompactFontSize, weight: .medium))
                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                            .help(workspace.hasWorkspaceOpen ? L10n("header.project.help") : L10n("menu.file.openFolder"))
                        }

                        if showInlineGit {
                            if workspace.gitWorktrees.count > 1 {
                                ChromeGhostIconButton(
                                    icon: "arrow.up.right.and.arrow.down.left",
                                    iconSize: navIcon - 1,
                                    isActive: workspace.activeOverlay == .worktreeSwitcher,
                                    helpText: L10n("header.worktree.help")
                                ) {
                                    workspace.toggleOverlay(.worktreeSwitcher)
                                }
                            }
                            Button {
                                workspace.toggleOverlay(.branchSwitcher)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.system(size: navIcon - 1, weight: .medium))
                                    Text(workspace.gitBranch)
                                        .font(themeManager.uiSwiftUIFont(size: themeManager.uiCompactFontSize, weight: .medium))
                                        .lineLimit(1)
                                        .frame(maxWidth: 96, alignment: .leading)
                                }
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                            .help(L10n("header.branch.help"))
                        }

                        if showInlineRunTest && workspace.hasWorkspaceOpen && !taskRunner.detectedTasks.isEmpty {
                            if taskRunner.isRunning {
                                ChromeGhostIconButton(
                                    icon: "stop.fill",
                                    iconSize: navIcon - 1,
                                    isActive: true,
                                    accentColor: ZedTheme.attribute,
                                    helpText: L10n("runner.stopHelp")
                                ) {
                                    workspace.stopRunningTask()
                                }
                            } else {
                                ChromeGhostIconButton(
                                    icon: "play.fill",
                                    iconSize: navIcon - 1,
                                    helpText: L10n("runner.runHelp")
                                ) {
                                    workspace.runDefaultRunTask()
                                }
                            }
                            if taskRunner.detectedTasks.contains(where: { $0.kind == .test }) {
                                ChromeGhostIconButton(
                                    icon: "checkmark.diamond",
                                    iconSize: navIcon,
                                    helpText: L10n("runner.testHelp")
                                ) {
                                    workspace.runDefaultTestTask()
                                }
                            }
                        }

                        if showInlineTerminalAndAI {
                            ChromeGhostIconButton(
                                icon: "terminal",
                                iconSize: navIcon,
                                isActive: workspace.isTerminalVisible || workspace.isTerminalHostedInEditor,
                                accentColor: (workspace.isTerminalVisible || workspace.isTerminalHostedInEditor) ? ZedTheme.function : nil,
                                helpText: L10n("header.terminal.help")
                            ) {
                                workspace.onToggleTerminalAction?()
                            }
                            if aiSettings.chatEnabled {
                                ChromeGhostIconButton(
                                    icon: "sparkles",
                                    iconSize: navIcon,
                                    isActive: workspace.isAISidebarVisible,
                                    accentColor: workspace.isAISidebarVisible ? ZedTheme.function : nil,
                                    helpText: L10n("statusbar.dock.aiHelp")
                                ) {
                                    workspace.toggleAISidebar()
                                }
                            }
                        }

                        if showInlineUtilities {
                            if let focused = workspace.focusedTab, focused.language == .markdown {
                                let isPreviewing = focused.isMarkdownPreview || workspace.hasOpenMarkdownPreview(for: focused)
                                ChromeGhostIconButton(
                                    icon: isPreviewing ? "eye.fill" : "eye",
                                    iconSize: navIcon,
                                    isActive: isPreviewing,
                                    accentColor: isPreviewing ? ZedTheme.function : nil,
                                    helpText: L10n("editor.markdown.previewHelp")
                                ) {
                                    workspace.toggleMarkdownPreview()
                                }
                            }
                            ChromeGhostIconButton(
                                icon: workspace.isSplitEditorActive ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                                iconSize: navIcon,
                                isActive: workspace.isSplitEditorActive,
                                accentColor: workspace.isSplitEditorActive ? ZedTheme.function : nil,
                                helpText: L10n("editor.split.toggleHelp")
                            ) {
                                workspace.toggleSplitEditor()
                            }
                            ChromeGhostIconButton(
                                icon: "command",
                                iconSize: navIcon - 1,
                                isActive: workspace.activeOverlay == .commandPalette,
                                helpText: L10n("commandPalette.help")
                            ) {
                                workspace.toggleOverlay(.commandPalette)
                            }
                            ChromeGhostIconButton(
                                icon: "gearshape",
                                iconSize: navIcon,
                                isActive: workspace.activeOverlay == .settings,
                                helpText: L10n("header.settings.help")
                            ) {
                                workspace.toggleOverlay(.settings)
                            }
                        }

                        TopBarUpdateButton(style: .classic(fontSize: themeManager.uiCompactFontSize))

                        compactOverflowMenu
                    }
                    .padding(.horizontal, 6)
                }
            }
            .frame(width: w, height: 32)
        }
        .frame(height: 32)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: 0.5)
        }
    }

    private var compactOverflowMenu: some View {
        Menu {
            if workspace.hasWorkspaceOpen {
                Button(L10n("menu.file.switchProject")) {
                    workspace.toggleOverlay(.projectSwitcher)
                }
                if workspace.isGitRepository {
                    Button(L10n("menu.view.switchWorktree")) {
                        workspace.toggleOverlay(.worktreeSwitcher)
                    }
                    Button(L10n("menu.view.switchBranch")) {
                        workspace.toggleOverlay(.branchSwitcher)
                    }
                }
                Divider()
            } else {
                Button(L10n("menu.file.openFolder")) {
                    workspace.openFolderPanel()
                }
                Divider()
            }

            if workspace.hasWorkspaceOpen && !taskRunner.detectedTasks.isEmpty {
                if taskRunner.isRunning {
                    Button(L10n("runner.stop")) {
                        workspace.stopRunningTask()
                    }
                } else {
                    Button(L10n("menu.run.run")) {
                        workspace.runDefaultRunTask()
                    }
                }
                if taskRunner.detectedTasks.contains(where: { $0.kind == .test }) {
                    Button(L10n("menu.run.test")) {
                        workspace.runDefaultTestTask()
                    }
                }
                Divider()
            }

            Button(L10n("menu.view.toggleTerminal")) {
                workspace.onToggleTerminalAction?()
            }
            if workspace.isTerminalHostedInEditor {
                Button(L10n("terminal.tab.moveBackToPanelKeepSession")) {
                    workspace.moveTerminalBackToPanel(showPanel: true)
                }
            } else {
                Button(L10n("terminal.tab.moveToEditor")) {
                    workspace.moveTerminalToEditorTab()
                }
            }
            Button(L10n(workspace.toolPanelDockPosition == .bottom ? "panel.dock.right" : "panel.dock.bottom")) {
                workspace.toggleToolPanelDockPosition()
            }
            Button(L10n(workspace.isToolPanelMaximized ? "panel.restore" : "panel.maximize")) {
                workspace.toggleToolPanelMaximized()
            }
            Divider()

            Button(L10n("panel.tab.problems")) {
                workspace.showBottomPanel(.problems)
            }
            Button(L10n("panel.tab.run")) {
                workspace.showBottomPanel(.run)
            }
            Button(L10n("panel.tab.references")) {
                workspace.showBottomPanel(.references)
            }
            Divider()

            if let focused = workspace.focusedTab, focused.language == .markdown {
                Button(L10n("editor.markdown.previewHelp")) {
                    workspace.toggleMarkdownPreview()
                }
            }
            Button(L10n("menu.view.toggleSplitEditor")) {
                workspace.toggleSplitEditor()
            }
            Button(L10n("menu.view.quickOpen")) {
                workspace.toggleOverlay(.quickOpen)
            }
            Button(L10n("commandPalette.title")) {
                workspace.toggleOverlay(.commandPalette)
            }
            if aiSettings.chatEnabled {
                Button(L10n("statusbar.dock.aiHelp")) {
                    workspace.toggleAISidebar()
                }
            }
            Divider()
            Button(L10n("menu.go.back")) {
                workspace.navigateBack()
            }
            .disabled(!navHistory.canGoBack)
            Button(L10n("menu.go.forward")) {
                workspace.navigateForward()
            }
            .disabled(!navHistory.canGoForward)
            Divider()
            Button(L10n("menu.app.settings")) {
                workspace.toggleOverlay(.settings)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.05, minimum: 13)))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n("compact.moreActions"))
    }

    private func standardTabBar(isFloating: Bool) -> some View {
        HStack(spacing: isFloating ? 6 : 0) {
            if !isFloating {
                let navIcon = ThemeManager.iconSize(forFontSize: themeManager.uiHeaderFontSize, ratio: 0.92, minimum: 11)
                HStack(spacing: 1) {
                    ChromeGhostIconButton(
                        icon: "arrow.left",
                        iconSize: navIcon,
                        isDisabled: !navHistory.canGoBack,
                        helpText: L10n("menu.go.back") + " (⌃-)"
                    ) {
                        workspace.navigateBack()
                    }
                    ChromeGhostIconButton(
                        icon: "arrow.right",
                        iconSize: navIcon,
                        isDisabled: !navHistory.canGoForward,
                        helpText: L10n("menu.go.forward") + " (⌃⇧-)"
                    ) {
                        workspace.navigateForward()
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 32)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color(nsColor: ZedTheme.border).opacity(0.65))
                        .frame(width: 1)
                }
            }

            ScrollViewReader { reader in
                tabList(isFloating: isFloating, isCompact: false)
                    .onChange(of: workspace.focusedTabID, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                    .onChange(of: dropTarget) { _, id in
                        if let id { reader.scrollTo(id, anchor: .center) }
                    }
            }

            if !workspace.openTabs.isEmpty {
                HStack(spacing: isFloating ? 4 : 2) {
                    if isFloating {
                        FloatingEditorTabHUDView(workspace: workspace)
                    }

                    if let focused = workspace.focusedTab, focused.language == .markdown {
                        let isPreviewing = focused.isMarkdownPreview || workspace.hasOpenMarkdownPreview(for: focused)
                        ChromeGhostIconButton(
                            icon: isPreviewing ? "eye.fill" : "eye",
                            isActive: isPreviewing,
                            accentColor: isPreviewing ? ZedTheme.function : nil,
                            helpText: L10n("editor.markdown.previewHelp")
                        ) {
                            workspace.toggleMarkdownPreview()
                        }
                    }

                    ChromeGhostIconButton(
                        icon: workspace.isSplitEditorActive ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                        isActive: workspace.isSplitEditorActive,
                        accentColor: workspace.isSplitEditorActive ? ZedTheme.function : nil,
                        helpText: L10n("editor.split.toggleHelp")
                    ) {
                        workspace.toggleSplitEditor()
                    }
                }
                .padding(.horizontal, isFloating ? 8 : 6)
            }
        }
        .frame(height: isFloating ? 38 : 32)
        .background(isFloating ? Color.clear : Color(nsColor: ZedTheme.tabBarBackground))
        .background(alignment: .bottom) {
            if !isFloating {
                ChromeHairline()
            }
        }
        .overlay(alignment: .bottom) {
            if isFloating {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            }
        }
    }

    // MARK: - Single / Split Editor Pane

    @ViewBuilder
    private func editorPaneView(pane: EditorPane, tab: EditorTab?) -> some View {
        let isFocusedPane = !workspace.isSplitEditorActive || workspace.focusedEditorPane == pane

        VStack(spacing: 0) {
            if workspace.isSplitEditorActive {
                splitPaneHeader(pane: pane, tab: tab, isFocused: isFocusedPane)
                    .layoutPriority(1)
            }

            if let tab {
                if let scope = tab.gitHistoryScope {
                    GitHistoryView(workspace: workspace, scope: scope)
                        .id(tab.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else if tab.isTerminalToolTab {
                    if let manager = workspace.terminalManagerRef {
                        IntegratedTerminalView(workspace: workspace, manager: manager, isHostedInEditor: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    } else {
                        Spacer()
                    }
                } else {
                if themeManager.windowLayoutStyle != .compact && themeManager.showBreadcrumbs && !tab.isMarkdownPreview && !tab.isPinnedSearchResult {
                    InteractiveBreadcrumbBarView(
                        workspace: workspace,
                        tab: tab,
                        pane: pane,
                        isFocusedPane: isFocusedPane
                    )
                    .layoutPriority(1)
                }

                if tab.hasExternalConflict {
                    externalConflictBanner(for: tab)
                        .layoutPriority(1)
                }

                if tab.virtualKey == nil && (tab.content.contains("<<<<<<<") || tab.content.contains(">>>>>>>")) {
                    MergeConflictBannerView(workspace: workspace, tab: tab, pane: pane)
                        .layoutPriority(1)
                }

                if tab.isMarkdownPreview {
                    MarkdownPreviewView(workspace: workspace, tab: tab, pane: pane)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else if tab.isPinnedSearchResult {
                    PinnedSearchResultsView(workspace: workspace, tab: tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else if tab.isStreamingReadOnly {
                    LargeFileReadOnlyView(workspace: workspace, tab: tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else if tab.virtualKey != nil && tab.language == .diff {
                    GitDiffViewerView(workspace: workspace, tab: tab, pane: pane)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    HighPerformanceEditorRepresentable(workspace: workspace, activeTab: tab, pane: pane)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                }
            } else {
                Spacer()
            }
        }
        .dropDestination(for: ExplorerDrag.self) { items, _ in
            guard let id = items.first?.tabID else { return workspace.openDropped(items, pane: pane) }
            guard workspace.openTabs.contains(where: { $0.id == id }) else { return false }
            if pane == .secondary || !workspace.isSplitEditorActive {
                workspace.openInSecondaryPane(tabID: id)
            } else {
                workspace.selectTab(id: id, in: pane)
            }
            return true
        }
        .overlay(alignment: .top) {
            if workspace.isSplitEditorActive && isFocusedPane {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.cursor).opacity(0.85))
                    .frame(height: 1.5)
            }
        }
    }

    private func splitPaneHeader(pane: EditorPane, tab: EditorTab?, isFocused: Bool) -> some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(workspace.openTabs) { item in
                    Button {
                        workspace.selectTab(id: item.id, in: pane)
                    } label: {
                        HStack {
                            Text(item.title)
                            if item.id == tab?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                let paneFont = themeManager.uiCompactFontSize
                let paneIcon = ThemeManager.iconSize(forFontSize: paneFont, ratio: 1.08, minimum: 12)
                HStack(spacing: 5) {
                    if let tab {
                        Image(systemName: tab.isTerminalToolTab ? "terminal.fill" : (tab.isMarkdownPreview ? "eye" : (tab.isPinnedSearchResult ? "pin" : tab.language.iconName)))
                            .font(.system(size: paneIcon))
                            .foregroundColor(Color(nsColor: (tab.isTerminalToolTab || tab.isMarkdownPreview || tab.isPinnedSearchResult) ? ZedTheme.function : tab.language.iconColor))
                        Text(tab.title)
                            .font(themeManager.uiSwiftUIFont(size: paneFont, weight: isFocused ? .semibold : .regular))
                            .italic(tab.isPreview)
                            .foregroundColor(Color(nsColor: isFocused ? ZedTheme.primaryText : ZedTheme.secondaryText))
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: paneFont, ratio: 0.82, minimum: 10), weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer()

            ChromeGhostIconButton(
                icon: "xmark",
                iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 0.95, minimum: 11),
                helpText: L10n("editor.split.closePaneHelp")
            ) {
                workspace.closeSplitPane(pane)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? (isFocused ? Color(nsColor: IslandGlassPalette.softPillFill) : Color.clear)
                : Color(nsColor: isFocused ? ZedTheme.background : ZedTheme.tabBarBackground)
        )
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: themeManager.windowLayoutStyle == .floatingIslands ? 0.25 : 0.45)
        }
        .onTapGesture {
            workspace.focusPane(pane)
        }
    }

    private func externalConflictBanner(for tab: EditorTab) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13.5))
                .foregroundColor(Color(nsColor: ZedTheme.typeName))

            Text(L10n("editor.externalConflict.message", tab.title))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(0)

            Spacer(minLength: 4)

            Button {
                workspace.compareExternalConflict(tabID: tab.id)
            } label: {
                Text(L10n("editor.externalConflict.compare"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.function).opacity(0.14)))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.function).opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                workspace.reloadConflictedTab(id: tab.id)
            } label: {
                Text(L10n("editor.externalConflict.reload"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.pillText))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                workspace.keepLocalChangesForTab(id: tab.id)
            } label: {
                Text(L10n("editor.externalConflict.keepLocal"))
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: ZedTheme.activeTabBackground))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: ZedTheme.typeName).opacity(0.6))
                .frame(height: 1)
        }
    }

    // MARK: - Welcome Empty State

    private var welcomeEmptyState: some View {
        let recentProjects = Array(workspace.recentProjects.prefix(5))
        return VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 12) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.function).opacity(0.9))

                Text("SwiftFlash")
                    .font(themeManager.uiSwiftUIFont(size: 22, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))

                Text(L10n("editor.welcome.openWorkspaceHint"))
                    .font(themeManager.uiSwiftUIFont(size: 12.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }

            WelcomeOpenButton(shortcut: shortcuts.display(forTitle: L10n("file.open")) ?? "⌘O") {
                workspace.openFilesPanel()
            }
            .padding(.top, 20)

            if !recentProjects.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n("editor.welcome.recentProjects"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)

                    ForEach(recentProjects, id: \.standardized.path) { url in
                        WelcomeRecentProjectRow(url: url) {
                            workspace.switchProject(to: url)
                        }
                    }
                }
                .frame(width: 360)
                .padding(.top, 28)
            }

            HStack(spacing: 18) {
                inlineShortcutHint(L10n("commandPalette.title").replacingOccurrences(of: "...", with: ""), shortcut: shortcuts.display(forTitle: L10n("commandPalette.title")) ?? "⌘⇧P")
                inlineShortcutHint(L10n("editor.welcome.quickOpen"), shortcut: shortcuts.display(forTitle: L10n("menu.view.quickOpen")) ?? "⌘P")
                inlineShortcutHint(L10n("editor.welcome.toggleTerminal"), shortcut: shortcuts.display(forTitle: L10n("menu.view.toggleTerminal")) ?? "⌘J")
                inlineShortcutHint(L10n("editor.welcome.settings"), shortcut: shortcuts.display(forTitle: L10n("menu.app.settings")) ?? "⌘,")
            }
            .padding(.top, recentProjects.isEmpty ? 34 : 26)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func inlineShortcutHint(_ label: String, shortcut: String) -> some View {
        HStack(spacing: 5) {
            Text(shortcut)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.65))
                )
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                .lineLimit(1)
        }
    }
}

private struct InteractiveBreadcrumbBarView: View {
    private enum PopoverAnchor: Equatable {
        case directory(String)
        case ellipsis
    }

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    let tab: EditorTab
    let pane: EditorPane
    let isFocusedPane: Bool

    @State private var activeAnchor: PopoverAnchor? = nil

    init(workspace: WorkspaceState, tab: EditorTab, pane: EditorPane, isFocusedPane: Bool) {
        self.workspace = workspace
        self.editorStatus = workspace.editorStatus
        self.tab = tab
        self.pane = pane
        self.isFocusedPane = isFocusedPane
    }

    private func popoverBinding(for anchor: PopoverAnchor) -> Binding<Bool> {
        Binding(
            get: { activeAnchor == anchor },
            set: { isPresented in
                if !isPresented && activeAnchor == anchor {
                    activeAnchor = nil
                }
            }
        )
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let crumbFont = themeManager.uiCompactFontSize
        let crumbChevron = ThemeManager.iconSize(forFontSize: crumbFont, ratio: 0.82, minimum: 10)
        let showScrollToStart = isFocusedPane && !workspace.effectiveWordWrap && editorStatus.isHorizontallyScrolled
        let activeSymbol: LSPDocumentSymbol? = (isFocusedPane && tab.virtualKey == nil) ? workspace.currentBreadcrumbSymbol : nil
        let pathModel = BreadcrumbPathModel.build(
            for: tab,
            workspaceRoot: workspace.rootURL,
            hasWorkspaceOpen: workspace.hasWorkspaceOpen
        )

        GeometryReader { geo in
            HStack(spacing: 4) {
                if let pathModel {
                    let nsFont = themeManager.uiNSFont(size: crumbFont)
                    let monoFont = NSFont.monospacedSystemFont(ofSize: crumbFont, weight: .medium)
                    let symbolReserve: CGFloat = {
                        guard let sym = activeSymbol else { return 0 }
                        let symW = ceil((sym.name as NSString).size(withAttributes: [.font: monoFont]).width)
                        return min(180, symW + 44)
                    }()
                    let trailingReserve: CGFloat = (showScrollToStart ? 30 : 0) + symbolReserve + 32
                    let availableForPath = max(80, geo.size.width - trailingReserve)
                    let layout = BreadcrumbLayoutCalculator.resolve(
                        model: pathModel,
                        availableWidth: availableForPath,
                        measureText: { text in
                            (text as NSString).size(withAttributes: [.font: nsFont]).width
                        },
                        segmentHorizontalPadding: 10,
                        chevronWidth: crumbChevron + 8,
                        ellipsisWidth: 24
                    )

                    if layout.hasCollapsedDirectories {
                        BreadcrumbPathButton(
                            title: "…",
                            isEmphasized: false,
                            isActivePopover: activeAnchor == .ellipsis,
                            fontSize: crumbFont,
                            helpText: L10n("breadcrumb.ellipsisHelp")
                        ) {
                            activeAnchor = (activeAnchor == .ellipsis) ? nil : .ellipsis
                        }
                        .fixedSize()
                        .layoutPriority(2.5)
                        .popover(isPresented: popoverBinding(for: .ellipsis), arrowEdge: .bottom) {
                            BreadcrumbEllipsisPopoverView(
                                workspace: workspace,
                                collapsedDirectories: layout.collapsedDirectories,
                                activeFileURL: tab.url,
                                targetPane: pane,
                                onDismiss: { activeAnchor = nil }
                            )
                        }

                        breadcrumbChevron(size: crumbChevron)
                    }

                    ForEach(Array(layout.visibleDirectories.enumerated()), id: \.element.id) { idx, segment in
                        let isNearestParent = (idx == layout.visibleDirectories.count - 1)
                        let anchor = PopoverAnchor.directory(segment.id)
                        BreadcrumbPathButton(
                            title: segment.name,
                            isEmphasized: false,
                            isActivePopover: activeAnchor == anchor,
                            fontSize: crumbFont,
                            truncationMode: .tail,
                            helpText: L10n("breadcrumb.directoryHelp")
                        ) {
                            activeAnchor = (activeAnchor == anchor) ? nil : anchor
                        }
                        .layoutPriority(isNearestParent ? 1 : 0.4)
                        .popover(isPresented: popoverBinding(for: anchor), arrowEdge: .bottom) {
                            BreadcrumbDirectoryBrowserPopoverView(
                                workspace: workspace,
                                initialDirectoryURL: segment.url,
                                activeFileURL: tab.url,
                                targetPane: pane,
                                onDismiss: { activeAnchor = nil }
                            )
                        }

                        breadcrumbChevron(size: crumbChevron)
                    }

                    BreadcrumbPathButton(
                        title: layout.file.name,
                        isEmphasized: true,
                        isActivePopover: false,
                        fontSize: crumbFont,
                        truncationMode: .middle,
                        helpText: L10n("breadcrumb.fileOutlineHelp")
                    ) {
                        activeAnchor = nil
                        workspace.openSymbolOutline(forPane: pane)
                    }
                    .layoutPriority(2)
                } else if tab.virtualKey != nil {
                    // Virtual tabs without a real file path display a non-interactive label only.
                    Text(tab.title)
                        .font(themeManager.uiSwiftUIFont(size: crumbFont))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    // Untitled buffer (no directory path on disk): allow opening outline if not in large-file mode.
                    BreadcrumbPathButton(
                        title: tab.title,
                        isEmphasized: true,
                        isActivePopover: false,
                        fontSize: crumbFont,
                        truncationMode: .middle,
                        helpText: L10n("breadcrumb.fileOutlineHelp")
                    ) {
                        activeAnchor = nil
                        workspace.openSymbolOutline(forPane: pane)
                    }
                    .layoutPriority(2)
                }

                if let sym = activeSymbol {
                    breadcrumbChevron(size: crumbChevron)

                    BreadcrumbSymbolButton(symbol: sym) {
                        activeAnchor = nil
                        workspace.openSymbolOutline(forPane: pane)
                    }
                    .layoutPriority(0.3)
                }

                Spacer(minLength: 4)

                if showScrollToStart {
                    ChromeGhostIconButton(
                        icon: "arrow.left.to.line",
                        iconSize: ThemeManager.iconSize(forFontSize: crumbFont, ratio: 1.0, minimum: 11),
                        accentColor: ZedTheme.function,
                        helpText: L10n("editor.scrollToLineStart.help")
                    ) {
                        workspace.scrollFocusedEditorToLineStart()
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(width: geo.size.width, height: 22, alignment: .leading)
        }
        .frame(height: 22)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color.clear
                : Color(nsColor: ZedTheme.background)
        )
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: themeManager.windowLayoutStyle == .floatingIslands ? 0.2 : 0.35)
        }
        .onChange(of: tab.id) { _, _ in
            activeAnchor = nil
        }
        .onChange(of: tab.url?.standardized.path) { _, _ in
            activeAnchor = nil
        }
    }

    private func breadcrumbChevron(size: CGFloat) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
            .fixedSize()
    }
}

struct BreadcrumbPathButton: View {
    let title: String
    let isEmphasized: Bool
    let isActivePopover: Bool
    let fontSize: CGFloat
    var truncationMode: Text.TruncationMode = .tail
    let helpText: String
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            Text(title)
                .font(themeManager.uiSwiftUIFont(size: fontSize, weight: isEmphasized ? .medium : .regular))
                .foregroundColor(
                    Color(nsColor: (isHovered || isActivePopover)
                        ? ZedTheme.primaryText
                        : (isEmphasized ? ZedTheme.secondaryText : ZedTheme.mutedText))
                )
                .lineLimit(1)
                .truncationMode(truncationMode)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(
                            isActivePopover
                                ? Color(nsColor: ZedTheme.activeTabBackground)
                                : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.75) : Color.clear)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

struct BreadcrumbEllipsisPopoverView: View {
    @ObservedObject var workspace: WorkspaceState
    let collapsedDirectories: [BreadcrumbPathSegment]
    let activeFileURL: URL?
    let targetPane: EditorPane
    let onDismiss: () -> Void

    @State private var browsedDirectoryURL: URL? = nil

    var body: some View {
        if let dirURL = browsedDirectoryURL {
            BreadcrumbDirectoryBrowserPopoverView(
                workspace: workspace,
                initialDirectoryURL: dirURL,
                activeFileURL: activeFileURL,
                targetPane: targetPane,
                onBackToCollapsedList: { browsedDirectoryURL = nil },
                onDismiss: onDismiss
            )
        } else {
            let uiFont = ThemeManager.shared.uiCompactFontSize
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Text(L10n("breadcrumb.collapsedParentsTitle"))
                        .font(ThemeManager.shared.uiSwiftUIFont(size: max(10.5, uiFont), weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)

                ChromeHairline(opacity: 0.5)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(collapsedDirectories.enumerated()), id: \.element.id) { idx, seg in
                            BreadcrumbPopoverRowButton(
                                iconName: "folder.fill",
                                iconColor: ZedTheme.function,
                                title: seg.name,
                                isDirectory: true,
                                isCurrentPath: true,
                                indentLevel: min(idx, 4),
                                fontSize: uiFont
                            ) {
                                browsedDirectoryURL = seg.url
                            }
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: 240)
            }
            .frame(width: 250)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
        }
    }
}

struct BreadcrumbDirectoryBrowserPopoverView: View {
    @ObservedObject var workspace: WorkspaceState
    let initialDirectoryURL: URL
    let activeFileURL: URL?
    let targetPane: EditorPane
    var onBackToCollapsedList: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var directoryStack: [URL] = []

    private var currentDirectoryURL: URL {
        directoryStack.last ?? initialDirectoryURL
    }

    private var canNavigateBack: Bool {
        directoryStack.count > 1 || onBackToCollapsedList != nil
    }

    private var headerPathLabel: String {
        let std = currentDirectoryURL.standardized
        let rootStd = workspace.rootURL.standardized
        if std.path == rootStd.path {
            return rootStd.lastPathComponent
        }
        if std.path.hasPrefix(rootStd.path + "/") {
            return String(std.path.dropFirst(rootStd.path.count + 1))
        }
        return std.lastPathComponent
    }

    var body: some View {
        let uiFont = ThemeManager.shared.uiCompactFontSize
        let entries = workspace.breadcrumbChildren(of: currentDirectoryURL, activeFileURL: activeFileURL)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                if canNavigateBack {
                    Button {
                        if directoryStack.count > 1 {
                            directoryStack.removeLast()
                        } else {
                            onBackToCollapsedList?()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n("breadcrumb.parentFolderHelp"))
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }

                Text(headerPathLabel)
                    .font(ThemeManager.shared.uiSwiftUIFont(size: max(10.5, uiFont), weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)
                    .truncationMode(.head)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            ChromeHairline(opacity: 0.5)

            if entries.isEmpty {
                Text(L10n("breadcrumb.emptyFolder"))
                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFont))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(entries) { entry in
                                BreadcrumbPopoverRowButton(
                                    iconName: entry.isDirectory ? "folder" : entry.language.iconName,
                                    iconColor: entry.isDirectory ? ZedTheme.function : entry.language.iconColor,
                                    title: entry.name,
                                    isDirectory: entry.isDirectory,
                                    isCurrentPath: entry.isCurrentPath,
                                    indentLevel: 0,
                                    fontSize: uiFont
                                ) {
                                    if entry.isDirectory {
                                        directoryStack.append(entry.url)
                                    } else {
                                        onDismiss()
                                        workspace.openFile(url: entry.url, targetPane: targetPane)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 280)
                    .onAppear {
                        if let current = entries.first(where: \.isCurrentPath) {
                            DispatchQueue.main.async {
                                proxy.scrollTo(current.id, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: currentDirectoryURL) { _, _ in
                        let updated = workspace.breadcrumbChildren(of: currentDirectoryURL, activeFileURL: activeFileURL)
                        if let current = updated.first(where: \.isCurrentPath) {
                            DispatchQueue.main.async {
                                proxy.scrollTo(current.id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 270)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .onAppear {
            if directoryStack.isEmpty {
                directoryStack = [initialDirectoryURL]
            }
        }
    }
}

private struct BreadcrumbPopoverRowButton: View {
    let iconName: String
    let iconColor: NSColor
    let title: String
    let isDirectory: Bool
    let isCurrentPath: Bool
    let indentLevel: Int
    let fontSize: CGFloat
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if indentLevel > 0 {
                    Spacer().frame(width: CGFloat(indentLevel) * 10)
                }

                Image(systemName: iconName)
                    .font(.system(size: ThemeManager.iconSize(forFontSize: fontSize, ratio: 1.05, minimum: 11)))
                    .foregroundColor(Color(nsColor: iconColor))
                    .frame(width: 14)

                Text(title)
                    .font(ThemeManager.shared.uiSwiftUIFont(size: fontSize, weight: isCurrentPath ? .semibold : .regular))
                    .foregroundColor(Color(nsColor: (isCurrentPath || isHovered) ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if isCurrentPath {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.cursor))
                        .frame(width: 5, height: 5)
                }

                if isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        isHovered
                            ? Color(nsColor: ZedTheme.hoverBackground)
                            : (isCurrentPath ? Color(nsColor: ZedTheme.activeLineBackground).opacity(0.85) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct BreadcrumbSymbolButton: View {
    let symbol: LSPDocumentSymbol
    let action: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            HStack(spacing: 4) {
                let crumbFont = themeManager.uiCompactFontSize
                Image(systemName: symbol.kind.iconName)
                    .font(.system(size: ThemeManager.iconSize(forFontSize: crumbFont, ratio: 1.05, minimum: 11), weight: .semibold))
                    .foregroundColor(Color(nsColor: NSColor(hex: symbol.kind.badgeColorHex)).opacity(0.85))
                Text(symbol.name)
                    .font(.system(size: crumbFont, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.75) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(L10n("symbols.breadcrumbHelp"))
    }
}

private struct WelcomeOpenButton: View {
    let shortcut: String
    let action: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                Text(L10n("file.open"))
                    .font(.system(size: 12.5, weight: .medium))
                Text(shortcut)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: isHovered ? ZedTheme.hoverBackground : ZedTheme.hoverBackground.withAlphaComponent(0.65)))
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct WelcomeRecentProjectRow: View {
    let url: URL
    let action: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 13.5))
                    .foregroundColor(Color(nsColor: isHovered ? ZedTheme.function : ZedTheme.mutedText))
                Text(url.lastPathComponent)
                    .font(themeManager.uiSwiftUIFont(size: 12.5, weight: .medium))
                    .foregroundColor(Color(nsColor: isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(switcherAbbreviatedPath(url.deletingLastPathComponent()))
                    .font(themeManager.uiSwiftUIFont(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.75) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct TabItemView: View {
    let tab: EditorTab
    let title: String
    let isActive: Bool
    var isFloating: Bool = false
    var isCompact: Bool = false
    let onSelect: () -> Void
    let onClose: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let tabFont = themeManager.uiHeaderFontSize
        let tabIcon = ThemeManager.iconSize(forFontSize: tabFont, ratio: 1.08, minimum: 13)
        let closeIcon = ThemeManager.iconSize(forFontSize: tabFont, ratio: 0.82, minimum: 10)
        HStack(spacing: 6) {
            Image(systemName: tab.isTerminalToolTab ? "terminal.fill" : (tab.isMarkdownPreview ? "eye" : (tab.isPinnedSearchResult ? "pin" : tab.language.iconName)))
                .font(.system(size: tabIcon))
                .foregroundColor(Color(nsColor: (tab.isTerminalToolTab || tab.isMarkdownPreview || tab.isPinnedSearchResult) ? ZedTheme.function : tab.language.iconColor).opacity(isActive ? 0.95 : 0.55))

            if tab.isPinned { Image(systemName: "pin.fill").font(.system(size: 10)).accessibilityLabel(L10n("tab.pin")) }
            Text(title)
                .font(themeManager.uiSwiftUIFont(size: tabFont, weight: isActive ? .medium : .regular))
                .italic(tab.isPreview)
                .foregroundColor(Color(nsColor: isActive ? ZedTheme.primaryText : (isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText)))
                .opacity(tab.isPreview && !isActive ? 0.82 : 1.0)
                .lineLimit(1)
                .accessibilityHint(tab.isPreview ? L10n("tab.preview.hint") : "")

            Button(action: onClose) {
                if tab.isDirty && !isHovered && !tab.isTerminalToolTab {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.typeName))
                        .frame(width: 6.5, height: 6.5)
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: closeIcon, weight: .semibold))
                        .foregroundColor(Color(nsColor: isHovered ? ZedTheme.primaryText : ZedTheme.mutedText))
                        .opacity(isActive || isHovered || tab.isTerminalToolTab ? 1 : 0)
                }
            }
            .buttonStyle(.plain)
            .frame(width: max(16, closeIcon + 5), height: max(16, closeIcon + 5))
            .help(tab.isTerminalToolTab ? L10n("terminal.tab.moveBackTooltip") : L10n("tab.context.close"))
        }
        .padding(.horizontal, isFloating ? 10 : 11)
        .frame(height: isFloating ? 26 : 32)
        .background {
            if isFloating {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(
                        isActive
                            ? Color(nsColor: IslandGlassPalette.activeTabCapsuleFill)
                            : (isHovered ? Color(nsColor: IslandGlassPalette.softPillFill) : Color.clear)
                    )
            } else {
                isActive
                    ? Color(nsColor: ZedTheme.background)
                    : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(isCompact ? 0.35 : 0.55) : Color.clear)
            }
        }
        .overlay {
            if isFloating && isActive {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .stroke(Color(nsColor: IslandGlassPalette.rimStroke), lineWidth: 1)
            }
        }
        .overlay(alignment: .bottom) {
            if !isFloating {
                Rectangle()
                    .fill(Color(nsColor: isActive ? ZedTheme.background : ZedTheme.border).opacity(isCompact && !isActive ? 0.45 : 1.0))
                    .frame(height: 1)
            }
        }
        .overlay(alignment: .trailing) {
            if !isFloating {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.border).opacity(isCompact ? 0.38 : (isActive ? 0.85 : 0.55)))
                    .frame(width: 1)
            }
        }
        .contentShape(isFloating ? AnyShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous)) : AnyShape(Rectangle()))
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onTapGesture(perform: onSelect)
    }
}

struct CompareFileMenu: View {
    let workspace: WorkspaceState
    let url: URL

    var body: some View {
        Menu(L10n("compare.with")) {
            Button(L10n("compare.pick")) { workspace.chooseFilesToCompare(first: url) }
            Divider()
            ForEach(workspace.openTabs) { tab in
                if let other = tab.url, tab.virtualKey == nil, other != url {
                    Button(workspace.tabLabel(tab)) { workspace.compareFiles(url, other) }
                }
            }
        }
    }
}
