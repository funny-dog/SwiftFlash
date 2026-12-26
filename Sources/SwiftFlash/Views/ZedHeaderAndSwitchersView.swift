import AppKit
import SwiftUI

// MARK: - Window Drag Support for Full-Size Content Titlebar

struct TitlebarWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DraggableTitlebarNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DraggableTitlebarNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

// MARK: - Zed Top Header Bar

struct ZedTopHeaderBarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var taskRunner: TaskRunnerState
    @ObservedObject private var navHistory: NavigationHistory
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var aiSettings = AIAssistantSettings.shared
    @State private var isTaskMenuHovered = false

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.taskRunner = workspace.taskRunner
        self.navHistory = workspace.navigationHistory
    }

    private var shouldShowWorktreeSelector: Bool {
        workspace.gitWorktrees.count > 1 || workspace.activeOverlay == .worktreeSwitcher
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        ZStack {
            Color(nsColor: ZedTheme.tabBarBackground)
                .ignoresSafeArea()
            TitlebarWindowDragArea()

            HStack(spacing: 6) {
                // Reserve space for macOS traffic lights (close/minimize/zoom)
                Color.clear
                    .frame(width: 72, height: 1)

                let headerFont = themeManager.uiHeaderFontSize
                let headerIcon = ThemeManager.iconSize(forFontSize: headerFont, ratio: 1.08, minimum: 13)
                let headerChevron = ThemeManager.iconSize(forFontSize: headerFont, ratio: 0.85, minimum: 10)

                // Back / Forward Navigation History (classic layout places these at the leading edge of the tab bar)
                if themeManager.windowLayoutStyle != .classic {
                    HStack(spacing: 2) {
                        ChromeGhostIconButton(
                            icon: "chevron.left",
                            iconSize: headerIcon,
                            isDisabled: !navHistory.canGoBack,
                            helpText: L10n("menu.go.back") + " (⌃-)"
                        ) {
                            workspace.navigateBack()
                        }

                        ChromeGhostIconButton(
                            icon: "chevron.right",
                            iconSize: headerIcon,
                            isDisabled: !navHistory.canGoForward,
                            helpText: L10n("menu.go.forward") + " (⌃⇧-)"
                        ) {
                            workspace.navigateForward()
                        }
                    }
                }

                // Project Selector
                ChromeGhostPillButton(
                    isActive: workspace.activeOverlay == .projectSwitcher,
                    subtleFill: true,
                    helpText: workspace.hasWorkspaceOpen ? L10n("header.project.help") : L10n("menu.file.openFolder")
                ) {
                    if workspace.hasWorkspaceOpen {
                        workspace.toggleOverlay(.projectSwitcher)
                    } else {
                        workspace.openFolderPanel()
                    }
                } label: {
                    Text(workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("menu.file.openFolder"))
                        .font(themeManager.uiSwiftUIFont(size: headerFont, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                }

                // Contextual Git Controls (only when workspace is a Git repository)
                if workspace.hasWorkspaceOpen && workspace.isGitRepository {
                    if shouldShowWorktreeSelector {
                        ChromeGhostPillButton(
                            isActive: workspace.activeOverlay == .worktreeSwitcher,
                            helpText: L10n("header.worktree.help")
                        ) {
                            workspace.toggleOverlay(.worktreeSwitcher)
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "arrow.up.right.and.arrow.down.left")
                                    .font(.system(size: max(12, headerIcon - 1), weight: .medium))
                                Text(workspace.currentWorktreeName)
                                    .font(themeManager.uiSwiftUIFont(size: headerFont, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundColor(
                                Color(nsColor: workspace.activeOverlay == .worktreeSwitcher ? ZedTheme.primaryText : ZedTheme.secondaryText)
                            )
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                        }
                    }

                    Text("/")
                        .font(.system(size: headerFont))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.75))

                    ChromeGhostPillButton(
                        isActive: workspace.activeOverlay == .branchSwitcher,
                        helpText: L10n("header.branch.help")
                    ) {
                        workspace.toggleOverlay(.branchSwitcher)
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: headerIcon, weight: .medium))
                            Text(workspace.gitBranch)
                                .font(themeManager.uiSwiftUIFont(size: headerFont, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundColor(
                            Color(nsColor: workspace.activeOverlay == .branchSwitcher ? ZedTheme.primaryText : ZedTheme.secondaryText)
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                    }
                }

                Spacer(minLength: 16)

                // Run / Test Task Controls
                if workspace.hasWorkspaceOpen, !taskRunner.detectedTasks.isEmpty {
                    HStack(spacing: 3) {
                        Menu {
                            HeaderTaskMenuContent(
                                detectedTasks: taskRunner.detectedTasks,
                                selectedTaskID: taskRunner.selectedTask?.id,
                                onRunTask: { workspace.runTask($0) }
                            )
                        } label: {
                            HStack(spacing: 4) {
                                Text(taskRunner.selectedTask?.name ?? L10n("runner.run"))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(Color(nsColor: isTaskMenuHovered ? ZedTheme.primaryText : ZedTheme.secondaryText))
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: headerChevron, weight: .bold))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(isTaskMenuHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.85) : Color.clear)
                            )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .onHover { isTaskMenuHovered = $0 }
                        .animation(.easeOut(duration: 0.12), value: isTaskMenuHovered)
                        .help(L10n("runner.selectTaskHelp"))

                        if taskRunner.isRunning {
                            ChromeGhostIconButton(
                                icon: "stop.fill",
                                iconSize: headerIcon - 1,
                                isActive: true,
                                helpText: L10n("runner.stopHelp")
                            ) {
                                workspace.stopRunningTask()
                            }
                        } else {
                            ChromeGhostIconButton(
                                icon: "play.fill",
                                iconSize: headerIcon - 1,
                                helpText: L10n("runner.runHelp")
                            ) {
                                workspace.runDefaultRunTask()
                            }
                        }

                        if taskRunner.detectedTasks.contains(where: { $0.kind == .test }) {
                            ChromeGhostIconButton(
                                icon: "checkmark.diamond",
                                iconSize: headerIcon,
                                helpText: L10n("runner.testHelp")
                            ) {
                                workspace.runDefaultTestTask()
                            }
                        }
                    }

                    ChromeHairline(axis: .vertical)
                        .frame(height: 12)
                        .padding(.horizontal, 2)
                }

                // Right Utility Controls (Borderless Ghost Icons)
                HStack(spacing: 3) {
                    ChromeGhostIconButton(
                        icon: "magnifyingglass",
                        isActive: workspace.activeOverlay == .quickOpen,
                        helpText: L10n("header.quickOpen.help")
                    ) {
                        workspace.toggleOverlay(.quickOpen)
                    }

                    ChromeGhostIconButton(
                        icon: "command",
                        isActive: workspace.activeOverlay == .commandPalette,
                        helpText: L10n("commandPalette.help")
                    ) {
                        workspace.toggleOverlay(.commandPalette)
                    }

                    ChromeGhostIconButton(
                        icon: "sidebar.left",
                        isActive: workspace.isSidebarVisible,
                        helpText: L10n("header.sidebar.help")
                    ) {
                        workspace.onToggleSidebarAction?()
                    }

                    ChromeGhostIconButton(
                        icon: "terminal",
                        isActive: workspace.isTerminalVisible,
                        helpText: L10n("header.terminal.help")
                    ) {
                        workspace.onToggleTerminalAction?()
                    }

                    if aiSettings.chatEnabled {
                        ChromeGhostIconButton(
                            icon: "sparkles",
                            isActive: workspace.isAISidebarVisible,
                            helpText: L10n("statusbar.dock.aiHelp")
                        ) {
                            workspace.toggleAISidebar()
                        }
                    }

                    ChromeGhostIconButton(
                        icon: "gearshape",
                        isActive: workspace.activeOverlay == .settings,
                        helpText: L10n("header.settings.help")
                    ) {
                        workspace.toggleOverlay(.settings)
                    }

                    TopBarUpdateButton(style: .classic(fontSize: headerFont))
                }
            }
            .padding(.trailing, 10)
        }
        .frame(height: 38)
        .ignoresSafeArea()
        .overlay(alignment: .bottom) {
            ChromeHairline()
        }
    }
}

struct HeaderTaskMenuPartition: Equatable {
    let targetTasks: [ProjectTask]
    let generalTasks: [ProjectTask]

    static func partition(_ tasks: [ProjectTask]) -> HeaderTaskMenuPartition {
        let isSwiftPMTarget: (ProjectTask) -> Bool = { task in
            task.id.hasPrefix("spm-exec-") || task.id.hasPrefix("spm-test-")
        }
        return HeaderTaskMenuPartition(
            targetTasks: tasks.filter(isSwiftPMTarget),
            generalTasks: tasks.filter { !isSwiftPMTarget($0) }
        )
    }
}

struct HeaderTaskMenuContent: View {
    let detectedTasks: [ProjectTask]
    let selectedTaskID: String?
    let onRunTask: (ProjectTask) -> Void

    var body: some View {
        let partitioned = HeaderTaskMenuPartition.partition(detectedTasks)

        if !partitioned.targetTasks.isEmpty {
            Section(L10n("runner.swiftpmTargets")) {
                ForEach(partitioned.targetTasks) { task in
                    Button {
                        onRunTask(task)
                    } label: {
                        HStack {
                            Image(systemName: task.kind == .test ? "checkmark.diamond" : "play.circle")
                            Text("\(task.name)  (\(task.sourceLabel))")
                            if task.id == selectedTaskID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }

        ForEach(partitioned.generalTasks) { task in
            Button {
                onRunTask(task)
            } label: {
                HStack {
                    Text("\(task.name)  (\(task.sourceLabel))")
                    if task.id == selectedTaskID {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
    }
}

// MARK: - Unified Overlay Host

struct WorkspaceOverlayHostView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject var floatingChromeState: FloatingChromeState

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Group {
            if let switcherState = workspace.tabSwitcher, workspace.activeOverlay == .none {
                TabSwitcherOverlayView(workspace: workspace, state: switcherState)
            } else {
            switch workspace.activeOverlay {
            case .none:
                Color.clear
                    .allowsHitTesting(false)

            case .quickOpen:
                QuickOpenModalView(workspace: workspace)

            case .commandPalette:
                CommandPaletteModalView(workspace: workspace)

            case .symbolOutline:
                SymbolOutlineModalView(workspace: workspace, isWorkspaceMode: false)

            case .workspaceSymbols:
                SymbolOutlineModalView(workspace: workspace, isWorkspaceMode: true)

            case .navigationHistory:
                NavigationHistoryModalView(workspace: workspace)

            case .bookmarks:
                BookmarksModalView(workspace: workspace)

            case .projectSwitcher:
                dropdownHost(
                    leadingPadding: themeManager.windowLayoutStyle == .compact
                        ? (workspace.isSidebarVisible ? 8 : 74)
                        : 74,
                    width: 340,
                    compactTopOffset: workspace.isSidebarVisible ? 62 : 34
                ) {
                    ZedProjectSwitcherView(workspace: workspace)
                }

            case .worktreeSwitcher:
                dropdownHost(
                    leadingPadding: themeManager.windowLayoutStyle == .compact
                        ? (workspace.isSidebarVisible ? 12 : 120)
                        : 170,
                    width: 380,
                    compactTopOffset: workspace.isSidebarVisible ? 62 : 34
                ) {
                    ZedWorktreeSwitcherView(workspace: workspace)
                }

            case .branchSwitcher:
                dropdownHost(
                    leadingPadding: themeManager.windowLayoutStyle == .compact
                        ? 16
                        : (workspace.gitWorktrees.count > 1 ? 245 : 175),
                    width: 360,
                    compactTopOffset: 34,
                    compactAnchorBottomRight: themeManager.windowLayoutStyle == .compact && workspace.isSidebarVisible
                ) {
                    ZedBranchSwitcherView(workspace: workspace)
                }

            case .settings:
                GeometryReader { geo in
                    ZStack {
                        Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                            .ignoresSafeArea()
                            .onTapGesture {
                                workspace.dismissOverlay()
                            }

                        ThemeAndFontSettingsModalView(workspace: workspace)
                            .frame(
                                width: min(840, max(620, geo.size.width - 48)),
                                height: min(620, max(440, geo.size.height - 48))
                            )
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            }
        }
    }

    private func dropdownHost<Content: View>(
        leadingPadding: CGFloat,
        width: CGFloat,
        compactTopOffset: CGFloat = 34,
        compactAnchorBottomRight: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let style = themeManager.windowLayoutStyle
        let isFloating = style == .floatingIslands
        let isCompact = style == .compact
        let innerContent = content()
        return GeometryReader { geo in
            let safeTop = isFloating ? floatingChromeState.headerHeight + 2 : (isCompact ? compactTopOffset : 39)
            let resolvedWidth = min(width, max(240, geo.size.width - 16))
            let targetCenterX = floatingChromeState.capsuleMidX ?? (geo.size.width / 2)
            let clampedLeading: CGFloat = {
                if isFloating {
                    return min(max(8, targetCenterX - resolvedWidth / 2), max(8, geo.size.width - resolvedWidth - 8))
                }
                if isCompact && compactAnchorBottomRight {
                    return max(8, geo.size.width - resolvedWidth - 12)
                }
                return min(leadingPadding, max(8, geo.size.width - resolvedWidth - 8))
            }()
            ZStack(alignment: compactAnchorBottomRight && isCompact ? .bottomLeading : .topLeading) {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .cursor(.arrow)
                    .onTapGesture {
                        workspace.dismissOverlay()
                    }

                innerContent
                    .frame(width: resolvedWidth)
                    .background {
                        Group {
                            if isFloating {
                                ZStack {
                                    FloatingBackdropBlurView(material: .popover, blendingMode: .withinWindow)
                                    Color(nsColor: IslandGlassPalette.popoverTint)
                                }
                            } else {
                                Color(nsColor: ZedTheme.sidebarBackground)
                            }
                        }
                        .cursor(.arrow)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: isFloating ? 12 : (isCompact ? 8 : 10), style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: isFloating ? 12 : (isCompact ? 8 : 10), style: .continuous)
                            .stroke(
                                Color(nsColor: isFloating ? IslandGlassPalette.rimStroke : ZedTheme.border.withAlphaComponent(isCompact ? 0.65 : 0.8)),
                                lineWidth: 1
                            )
                    )
                    .shadow(color: .black.opacity(ZedTheme.isDark ? (isCompact ? 0.28 : 0.45) : (isCompact ? 0.12 : 0.18)), radius: isCompact ? 10 : 18, y: isCompact ? 4 : 8)
                    .padding(.top, (compactAnchorBottomRight && isCompact) ? 0 : safeTop)
                    .padding(.bottom, (compactAnchorBottomRight && isCompact) ? 30 : 0)
                    .padding(.leading, clampedLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: compactAnchorBottomRight && isCompact ? .bottomLeading : .topLeading)
        }
    }
}
