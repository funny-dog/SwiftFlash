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

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.findState = workspace.findState
        self.navHistory = workspace.navigationHistory
        self.editorStatus = workspace.editorStatus
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        VStack(spacing: 0) {
            tabBar
                .layoutPriority(1)

            if workspace.activeTab != nil {
                if findState.isFindBarVisible || findState.isGoToLineVisible {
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

    private func tabList(isFloating: Bool) -> some View {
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
                        onSelect: {
                            workspace.selectTab(id: tab.id)
                        },
                        onClose: {
                            workspace.closeTab(id: tab.id)
                        }
                    )
                    .help(tab.url?.path ?? tab.title)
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
                Spacer(minLength: 0)
            }
            .padding(.leading, isFloating ? 8 : 0)
        }
    }

    private var tabBar: some View {
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        return HStack(spacing: isFloating ? 6 : 0) {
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
                tabList(isFloating: isFloating)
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
                if themeManager.showBreadcrumbs && !tab.isMarkdownPreview {
                    breadcrumbBar(for: tab, isFocusedPane: isFocusedPane)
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
                        Image(systemName: tab.isMarkdownPreview ? "eye" : tab.language.iconName)
                            .font(.system(size: paneIcon))
                            .foregroundColor(Color(nsColor: tab.isMarkdownPreview ? ZedTheme.function : tab.language.iconColor))
                        Text(tab.title)
                            .font(themeManager.uiSwiftUIFont(size: paneFont, weight: isFocused ? .semibold : .regular))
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

            Spacer()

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

    private func breadcrumbBar(for tab: EditorTab, isFocusedPane: Bool) -> some View {
        let crumbFont = themeManager.uiCompactFontSize
        let crumbChevron = ThemeManager.iconSize(forFontSize: crumbFont, ratio: 0.82, minimum: 10)
        return HStack(spacing: 5) {
            let rel = tab.virtualKey != nil ? tab.title : workspace.relativePath(for: tab.url)
            let parts = rel.split(separator: "/").map(String.init)
            ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                if idx > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: crumbChevron, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
                }
                Text(part)
                    .font(themeManager.uiSwiftUIFont(size: crumbFont))
                    .foregroundColor(
                        Color(nsColor: idx == parts.count - 1 ? ZedTheme.secondaryText : ZedTheme.mutedText)
                    )
                    .lineLimit(1)
            }

            if isFocusedPane, let sym = workspace.currentBreadcrumbSymbol {
                Image(systemName: "chevron.right")
                    .font(.system(size: crumbChevron, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))

                BreadcrumbSymbolButton(symbol: sym) {
                    workspace.toggleOverlay(.symbolOutline)
                }
            }

            Spacer()

            if isFocusedPane && !workspace.effectiveWordWrap && editorStatus.isHorizontallyScrolled {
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
        .frame(height: 22)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color.clear
                : Color(nsColor: ZedTheme.background)
        )
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: themeManager.windowLayoutStyle == .floatingIslands ? 0.2 : 0.35)
        }
    }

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
            Image(systemName: tab.isMarkdownPreview ? "eye" : tab.language.iconName)
                .font(.system(size: tabIcon))
                .foregroundColor(Color(nsColor: tab.isMarkdownPreview ? ZedTheme.function : tab.language.iconColor).opacity(isActive ? 0.95 : 0.55))

            if tab.isPinned { Image(systemName: "pin.fill").font(.system(size: 10)).accessibilityLabel(L10n("tab.pin")) }
            Text(title)
                .font(themeManager.uiSwiftUIFont(size: tabFont, weight: isActive ? .medium : .regular))
                .foregroundColor(Color(nsColor: isActive ? ZedTheme.primaryText : (isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText)))
                .lineLimit(1)

            Button(action: onClose) {
                if tab.isDirty && !isHovered {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.typeName))
                        .frame(width: 6.5, height: 6.5)
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: closeIcon, weight: .semibold))
                        .foregroundColor(Color(nsColor: isHovered ? ZedTheme.primaryText : ZedTheme.mutedText))
                        .opacity(isActive || isHovered ? 1 : 0)
                }
            }
            .buttonStyle(.plain)
            .frame(width: max(16, closeIcon + 5), height: max(16, closeIcon + 5))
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
                    : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.55) : Color.clear)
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
                    .fill(Color(nsColor: isActive ? ZedTheme.background : ZedTheme.border))
                    .frame(height: 1)
            }
        }
        .overlay(alignment: .trailing) {
            if !isFloating {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.border).opacity(isActive ? 0.85 : 0.55))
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
