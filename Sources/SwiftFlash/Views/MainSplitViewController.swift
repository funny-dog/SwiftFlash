import AppKit
import Combine
import SwiftUI

// MARK: - Passthrough Hosting View for Workspace Overlays

final class WorkspaceOverlayContainerView<Content: View>: NSHostingView<Content> {
    weak var workspace: WorkspaceState?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let workspace, workspace.activeOverlay != .none || workspace.tabSwitcher != nil else {
            return nil
        }
        return super.hitTest(point)
    }
}

// MARK: - Vertical Split (Editor Top + Terminal Bottom)

@MainActor
final class EditorTerminalSplitController: NSViewController {
    let workspace: WorkspaceState
    let terminalManager: TerminalTabManager
    private(set) var splitContainer: IslandSplitContainerView!
    private(set) var editorWrapper: IslandWrapperViewController!
    private(set) var terminalWrapper: IslandWrapperViewController!
    private var terminalVisibleCancellable: AnyCancellable?
    private var savedBottomThickness: CGFloat = 210
    private var savedRightThickness: CGFloat = 340
    private(set) var currentDockPosition: ToolPanelDockPosition = .bottom

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.terminalManager = TerminalTabManager(workingDirectory: workspace.rootURL)
        self.workspace.terminalManagerRef = self.terminalManager
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let editorVC = NSHostingController(rootView: EditorWorkspaceView(workspace: workspace))
        editorVC.safeAreaRegions = []
        editorWrapper = IslandWrapperViewController(kind: .editor, wrapping: editorVC)
        addChild(editorWrapper)

        let terminalVC = NSHostingController(
            rootView: BottomPanelView(
                workspace: workspace,
                terminalManager: terminalManager,
                taskRunner: workspace.taskRunner
            )
        )
        terminalVC.safeAreaRegions = []
        terminalWrapper = IslandWrapperViewController(kind: .terminal, wrapping: terminalVC)
        addChild(terminalWrapper)

        splitContainer = IslandSplitContainerView(
            axis: .vertical,
            pinnedSide: .second,
            firstView: editorWrapper.view,
            secondView: terminalWrapper.view
        )
        splitContainer.firstMinThickness = 220
        splitContainer.secondMinThickness = 140
        splitContainer.secondMaxThickness = 460
        splitContainer.secondPreferredThickness = savedBottomThickness
        splitContainer.isSecondCollapsed = !workspace.isTerminalVisible
        splitContainer.onCollapseStateChanged = { [weak self] in
            guard let self else { return }
            let visible = !self.splitContainer.isSecondCollapsed
            if self.workspace.isTerminalVisible != visible {
                self.workspace.isTerminalVisible = visible
            }
        }
        self.view = splitContainer
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        terminalVisibleCancellable = workspace.$isTerminalVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self, let split = self.splitContainer else { return }
                let shouldCollapse = !visible
                if split.isSecondCollapsed != shouldCollapse {
                    split.isSecondCollapsed = shouldCollapse
                }
            }
    }

    func applyLayoutStyle(isFloating: Bool, isCompact: Bool, metrics: FloatingLayoutMetrics) {
        splitContainer?.isFloatingMode = isFloating
        splitContainer?.isCompactMode = isCompact
        splitContainer?.floatingSpacing = metrics.islandSpacing
        splitContainer?.refreshDividerAppearance()
        editorWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
        terminalWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
    }

    func applyDockPosition(_ dock: ToolPanelDockPosition) {
        guard let split = splitContainer else { return }
        if currentDockPosition != dock {
            // Save thickness of the outgoing dock orientation before switching axes.
            if currentDockPosition == .bottom {
                savedBottomThickness = split.secondPreferredThickness
            } else {
                savedRightThickness = split.secondPreferredThickness
            }
            currentDockPosition = dock
        }

        switch dock {
        case .bottom:
            split.firstMinThickness = 180
            split.secondMinThickness = 140
            split.secondMaxThickness = 480
            split.secondPreferredThickness = savedBottomThickness
            split.setAxis(.vertical)
        case .right:
            split.firstMinThickness = 280
            split.secondMinThickness = 220
            split.secondMaxThickness = 680
            split.secondPreferredThickness = savedRightThickness
            split.setAxis(.horizontal)
        }
    }

    func applyMaximized(_ maximized: Bool) {
        guard let split = splitContainer else { return }
        if maximized && split.isSecondCollapsed {
            split.isSecondCollapsed = false
        }
        split.isSecondMaximized = maximized
    }

    var currentBottomHeight: Double? {
        guard let split = splitContainer else { return nil }
        if currentDockPosition == .bottom {
            return split.isSecondCollapsed ? nil : Double(split.secondPreferredThickness)
        }
        return Double(savedBottomThickness)
    }

    var currentRightWidth: Double? {
        guard let split = splitContainer else { return nil }
        if currentDockPosition == .right {
            return split.isSecondCollapsed ? nil : Double(split.secondPreferredThickness)
        }
        return Double(savedRightThickness)
    }

    func applySavedBottomHeight(_ height: Double) {
        let clamped = max(140, min(480, CGFloat(height)))
        savedBottomThickness = clamped
        if currentDockPosition == .bottom {
            splitContainer?.secondPreferredThickness = clamped
            splitContainer?.needsLayout = true
        }
    }

    func applySavedRightWidth(_ width: Double) {
        let clamped = max(220, min(680, CGFloat(width)))
        savedRightThickness = clamped
        if currentDockPosition == .right {
            splitContainer?.secondPreferredThickness = clamped
            splitContainer?.needsLayout = true
        }
    }

    func toggleTerminal() {
        if workspace.isTerminalHostedInEditor {
            workspace.focusTerminalEditorTab()
            return
        }
        let shouldCollapse = !splitContainer.isSecondCollapsed
        if shouldCollapse && workspace.isToolPanelMaximized {
            workspace.setToolPanelMaximized(false)
        }
        splitContainer.isSecondCollapsed = shouldCollapse
        if shouldCollapse {
            workspace.onFocusEditorRequested?()
        }
    }

    func showBottomPanel(tab: BottomPanelTab) {
        if tab == .terminal && workspace.isTerminalHostedInEditor {
            workspace.focusTerminalEditorTab()
            return
        }
        workspace.bottomPanelTab = tab
        if splitContainer.isSecondCollapsed {
            splitContainer.isSecondCollapsed = false
        }
    }

    func createNewTerminalTab() {
        if workspace.isTerminalHostedInEditor {
            workspace.focusTerminalEditorTab()
        } else {
            showBottomPanel(tab: .terminal)
        }
        terminalManager.createTab(in: workspace.rootURL)
    }

    func shutdownTerminal() {
        terminalManager.shutdownAll()
    }
}

// MARK: - Horizontal Split (Sidebar Left + Editor/Terminal Right)

@MainActor
final class MainSplitViewController: NSViewController {
    let workspace: WorkspaceState
    private(set) var splitContainer: IslandSplitContainerView!
    private(set) var sidebarWrapper: IslandWrapperViewController!
    private(set) var editorAISplitContainer: IslandSplitContainerView!
    private(set) var aiSidebarWrapper: IslandWrapperViewController!
    private(set) var rightSplitController: EditorTerminalSplitController!
    private var sidebarVisibleCancellable: AnyCancellable?
    private var aiSidebarVisibleCancellable: AnyCancellable?
    private var aiChatEnabledCancellable: AnyCancellable?

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let sidebarVC = NSHostingController(rootView: SidebarView(workspace: workspace))
        sidebarVC.safeAreaRegions = []
        sidebarWrapper = IslandWrapperViewController(kind: .sidebar, wrapping: sidebarVC)
        addChild(sidebarWrapper)

        rightSplitController = EditorTerminalSplitController(workspace: workspace)
        addChild(rightSplitController)

        let aiVC = NSHostingController(rootView: AIChatView(workspace: workspace))
        aiVC.safeAreaRegions = []
        aiSidebarWrapper = IslandWrapperViewController(kind: .sidebar, wrapping: aiVC)
        addChild(aiSidebarWrapper)

        editorAISplitContainer = IslandSplitContainerView(
            axis: .horizontal,
            pinnedSide: .second,
            firstView: rightSplitController.view,
            secondView: aiSidebarWrapper.view
        )
        editorAISplitContainer.firstMinThickness = 360
        editorAISplitContainer.secondMinThickness = 260
        editorAISplitContainer.secondMaxThickness = 520
        editorAISplitContainer.secondPreferredThickness = 340
        editorAISplitContainer.isSecondCollapsed = !workspace.isAISidebarVisible
        editorAISplitContainer.onCollapseStateChanged = { [weak self] in
            guard let self else { return }
            let visible = !self.editorAISplitContainer.isSecondCollapsed
            if self.workspace.isAISidebarVisible != visible {
                self.workspace.isAISidebarVisible = visible
            }
        }

        splitContainer = IslandSplitContainerView(
            axis: .horizontal,
            firstView: sidebarWrapper.view,
            secondView: editorAISplitContainer
        )
        splitContainer.firstMinThickness = 200
        splitContainer.firstMaxThickness = 440
        splitContainer.secondMinThickness = 420
        splitContainer.firstPreferredThickness = 244
        splitContainer.isFirstCollapsed = !workspace.isSidebarVisible
        splitContainer.onCollapseStateChanged = { [weak self] in
            guard let self else { return }
            let visible = !self.splitContainer.isFirstCollapsed
            if self.workspace.isSidebarVisible != visible {
                self.workspace.isSidebarVisible = visible
            }
        }
        self.view = splitContainer
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        workspace.onToggleSidebarAction = { [weak self] in
            self?.toggleSidebar()
        }
        workspace.onSelectSidebarModeAction = { [weak self] mode in
            self?.selectOrToggleSidebar(mode: mode)
        }
        workspace.onEnsureSidebarModeAction = { [weak self] mode in
            self?.ensureSidebarVisible(mode: mode)
        }
        workspace.onToggleAISidebarAction = { [weak self] in
            self?.toggleAISidebar()
        }
        workspace.onShowAISidebarAction = { [weak self] in
            self?.showAISidebar()
        }
        workspace.onToggleTerminalAction = { [weak self] in
            self?.toggleTerminal()
        }
        workspace.onShowBottomPanelAction = { [weak self] tab in
            self?.rightSplitController.showBottomPanel(tab: tab)
        }
        workspace.onOpenTerminalAt = { [weak self] directory in
            guard let self else { return }
            if self.workspace.isTerminalHostedInEditor {
                self.workspace.focusTerminalEditorTab()
            } else {
                self.rightSplitController.showBottomPanel(tab: .terminal)
            }
            self.rightSplitController.terminalManager.createTab(in: directory)
        }
        workspace.onRunCommandInTerminal = { [weak self] command, directory in
            guard let self else { return }
            if self.workspace.isTerminalHostedInEditor {
                self.workspace.focusTerminalEditorTab()
            } else {
                self.rightSplitController.showBottomPanel(tab: .terminal)
            }
            let tab = self.rightSplitController.terminalManager.createTab(in: directory)
            tab.sendCommand(command)
        }
        workspace.onNewTerminalTabAction = { [weak self] in
            self?.rightSplitController.createNewTerminalTab()
        }
        workspace.onQuerySidebarWidth = { [weak self] in
            guard let self, let split = self.splitContainer, !split.isFirstCollapsed else { return nil }
            return Double(split.firstPreferredThickness)
        }
        workspace.onApplySidebarWidth = { [weak self] width in
            guard let split = self?.splitContainer else { return }
            split.firstPreferredThickness = max(split.firstMinThickness, min(split.firstMaxThickness, CGFloat(width)))
            split.needsLayout = true
        }
        workspace.onQueryBottomPanelHeight = { [weak self] in
            self?.rightSplitController.currentBottomHeight
        }
        workspace.onApplyBottomPanelHeight = { [weak self] height in
            self?.rightSplitController.applySavedBottomHeight(height)
        }
        workspace.onQueryToolPanelSideWidth = { [weak self] in
            self?.rightSplitController.currentRightWidth
        }
        workspace.onApplyToolPanelSideWidth = { [weak self] width in
            self?.rightSplitController.applySavedRightWidth(width)
        }
        workspace.onApplyToolPanelDock = { [weak self] dock in
            self?.rightSplitController.applyDockPosition(dock)
        }
        workspace.onApplyToolPanelMaximized = { [weak self] maximized in
            self?.rightSplitController.applyMaximized(maximized)
        }
        workspace.onExportTerminalLayout = { [weak self] in
            self?.rightSplitController.terminalManager.exportPersistedLayout()
        }
        workspace.onRestoreTerminalLayout = { [weak self] layout in
            guard let self else { return }
            self.rightSplitController.terminalManager.restoreLayout(layout, fallbackDirectory: self.workspace.rootURL)
        }

        // Workspace initialization precedes installation of these callbacks.
        if workspace.hasWorkspaceOpen,
           let saved = SessionPersistence.loadSession(for: workspace.rootURL, userDefaults: workspace.userDefaults) {
            workspace.applySavedLayout(saved)
        }

        sidebarVisibleCancellable = workspace.$isSidebarVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self, let split = self.splitContainer else { return }
                let shouldCollapse = !visible
                if split.isFirstCollapsed != shouldCollapse {
                    split.isFirstCollapsed = shouldCollapse
                }
            }

        aiSidebarVisibleCancellable = workspace.$isAISidebarVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self, let split = self.editorAISplitContainer else { return }
                let shouldCollapse = !visible
                if split.isSecondCollapsed != shouldCollapse {
                    split.isSecondCollapsed = shouldCollapse
                }
            }

        aiChatEnabledCancellable = AIAssistantSettings.shared.$chatEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self, !enabled else { return }
                if self.workspace.isAISidebarVisible {
                    self.workspace.isAISidebarVisible = false
                }
            }
    }

    func toggleSidebar() {
        splitContainer.isFirstCollapsed = !splitContainer.isFirstCollapsed
    }

    func toggleAISidebar() {
        guard AIAssistantSettings.shared.chatEnabled else {
            workspace.statusMessage = L10n("ai.chat.disabled")
            return
        }
        editorAISplitContainer.isSecondCollapsed = !editorAISplitContainer.isSecondCollapsed
    }

    func showAISidebar() {
        guard AIAssistantSettings.shared.chatEnabled else {
            workspace.statusMessage = L10n("ai.chat.disabled")
            return
        }
        if editorAISplitContainer.isSecondCollapsed {
            editorAISplitContainer.isSecondCollapsed = false
        }
    }

    func ensureSidebarVisible(mode: SidebarMode) {
        workspace.sidebarMode = mode
        if splitContainer.isFirstCollapsed {
            splitContainer.isFirstCollapsed = false
        }
        if mode == .git {
            workspace.refreshGitMetadata()
        } else if mode == .search {
            workspace.searchFocusNonce &+= 1
        }
    }

    func selectOrToggleSidebar(mode: SidebarMode) {
        if !splitContainer.isFirstCollapsed && workspace.sidebarMode == mode {
            splitContainer.isFirstCollapsed = true
        } else {
            ensureSidebarVisible(mode: mode)
        }
    }

    func toggleTerminal() {
        rightSplitController.toggleTerminal()
    }

    func applyLayoutStyle(isFloating: Bool, isCompact: Bool, metrics: FloatingLayoutMetrics) {
        splitContainer?.isFloatingMode = isFloating
        splitContainer?.isCompactMode = isCompact
        splitContainer?.floatingSpacing = metrics.islandSpacing
        splitContainer?.refreshDividerAppearance()
        sidebarWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
        editorAISplitContainer?.isFloatingMode = isFloating
        editorAISplitContainer?.isCompactMode = isCompact
        editorAISplitContainer?.floatingSpacing = metrics.islandSpacing
        editorAISplitContainer?.refreshDividerAppearance()
        aiSidebarWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
        rightSplitController?.applyLayoutStyle(isFloating: isFloating, isCompact: isCompact, metrics: metrics)
    }

    func shutdownTerminal() {
        rightSplitController?.shutdownTerminal()
    }
}

// MARK: - Root Window Content Controller (Header + SplitContainer + Overlays)

@MainActor
final class RootIDEViewController: NSViewController {
    let workspace: WorkspaceState
    let mainSplitController: MainSplitViewController
    let floatingChromeState = FloatingChromeState()
    private var visualEffectView: NSVisualEffectView!
    private var backdropTintView: NSView!
    private var topHeaderView: NSHostingView<ZedTopHeaderBarView>!
    private var floatingHeaderView: NSHostingView<FloatingTopHeaderBarView>!
    private var statusBarView: NSHostingView<StatusBarView>!
    private var overlayContainer: WorkspaceOverlayContainerView<WorkspaceOverlayHostView>!

    private var classicHeaderHeightConstraint: NSLayoutConstraint!
    private var floatingHeaderHeightConstraint: NSLayoutConstraint!
    private var statusBarHeightConstraint: NSLayoutConstraint!
    private var splitLeadingConstraint: NSLayoutConstraint!
    private var splitTrailingConstraint: NSLayoutConstraint!
    private var splitTopConstraint: NSLayoutConstraint!
    private var splitBottomConstraint: NSLayoutConstraint!

    private var lastAppliedMetrics: FloatingLayoutMetrics?
    private var lastAppliedStyle: WindowLayoutStyle?
    private var themeCancellable: AnyCancellable?
    private var overlayCancellable: AnyCancellable?
    private var windowObservers: [NSObjectProtocol] = []

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.mainSplitController = MainSplitViewController(workspace: workspace)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func shutdownObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        themeCancellable?.cancel()
        themeCancellable = nil
        overlayCancellable?.cancel()
        overlayCancellable = nil
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1320, height: 840))
        container.wantsLayer = true
        container.layer?.masksToBounds = false
        container.layer?.backgroundColor = ZedTheme.background.cgColor
        self.view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        visualEffectView = NSVisualEffectView()
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.material = .underWindowBackground
        visualEffectView.state = .active
        visualEffectView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(visualEffectView)

        backdropTintView = NSView()
        backdropTintView.wantsLayer = true
        backdropTintView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdropTintView)

        topHeaderView = NSHostingView(rootView: ZedTopHeaderBarView(workspace: workspace))
        topHeaderView.safeAreaRegions = []
        topHeaderView.sizingOptions = []
        topHeaderView.translatesAutoresizingMaskIntoConstraints = false
        topHeaderView.clipsToBounds = true
        view.addSubview(topHeaderView)

        let initialMetrics = FloatingLayoutMetrics.resolve(for: view.bounds.size, isFullScreen: false)
        floatingHeaderView = NSHostingView(
            rootView: FloatingTopHeaderBarView(
                workspace: workspace,
                chromeState: floatingChromeState,
                isCompact: initialMetrics.isCompact,
                isFullScreen: initialMetrics.isFullScreen,
                headerHeight: initialMetrics.headerHeight,
                horizontalPadding: initialMetrics.outerPadding,
                controlsOffsetY: initialMetrics.headerControlsOffsetY
            )
        )
        floatingHeaderView.safeAreaRegions = []
        floatingHeaderView.sizingOptions = []
        floatingHeaderView.translatesAutoresizingMaskIntoConstraints = false
        floatingHeaderView.wantsLayer = true
        floatingHeaderView.layer?.backgroundColor = NSColor.clear.cgColor
        floatingHeaderView.layer?.masksToBounds = false
        view.addSubview(floatingHeaderView)

        addChild(mainSplitController)
        let splitView = mainSplitController.view
        splitView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(splitView)

        statusBarView = NSHostingView(rootView: StatusBarView(workspace: workspace))
        statusBarView.safeAreaRegions = []
        statusBarView.sizingOptions = []
        statusBarView.translatesAutoresizingMaskIntoConstraints = false
        statusBarView.clipsToBounds = true
        view.addSubview(statusBarView)

        overlayContainer = WorkspaceOverlayContainerView(
            rootView: WorkspaceOverlayHostView(workspace: workspace, floatingChromeState: floatingChromeState)
        )
        overlayContainer.safeAreaRegions = []
        overlayContainer.sizingOptions = []
        overlayContainer.workspace = workspace
        overlayContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlayContainer)

        classicHeaderHeightConstraint = topHeaderView.heightAnchor.constraint(equalToConstant: 38)
        floatingHeaderHeightConstraint = floatingHeaderView.heightAnchor.constraint(equalToConstant: initialMetrics.headerHeight)
        statusBarHeightConstraint = statusBarView.heightAnchor.constraint(equalToConstant: 26)
        splitLeadingConstraint = splitView.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        splitTrailingConstraint = splitView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        splitTopConstraint = splitView.topAnchor.constraint(equalTo: view.topAnchor, constant: 38)
        splitBottomConstraint = splitView.bottomAnchor.constraint(equalTo: statusBarView.topAnchor)

        NSLayoutConstraint.activate([
            visualEffectView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            visualEffectView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            visualEffectView.topAnchor.constraint(equalTo: view.topAnchor),
            visualEffectView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            backdropTintView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropTintView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropTintView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropTintView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topHeaderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topHeaderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topHeaderView.topAnchor.constraint(equalTo: view.topAnchor),
            classicHeaderHeightConstraint,

            floatingHeaderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            floatingHeaderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            floatingHeaderView.topAnchor.constraint(equalTo: view.topAnchor),
            floatingHeaderHeightConstraint,

            splitLeadingConstraint,
            splitTrailingConstraint,
            splitTopConstraint,
            splitBottomConstraint,

            statusBarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBarView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBarView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            statusBarHeightConstraint,

            overlayContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlayContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlayContainer.topAnchor.constraint(equalTo: view.topAnchor),
            overlayContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        applyLayoutAndAppearance(force: true)

        let tm = ThemeManager.shared
        themeCancellable = Publishers.CombineLatest3(
            tm.$currentThemeID,
            tm.$activeThemePluginID,
            tm.$windowLayoutStyle
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.applyLayoutAndAppearance(force: true)
        }

        overlayCancellable = workspace.$activeOverlay
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.view.window?.resetCursorRects()
                DispatchQueue.main.async { [weak self] in
                    self?.view.window?.resetCursorRects()
                }
            }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        installWindowObserversIfNeeded()
        applyLayoutAndAppearance(force: true)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let style = ThemeManager.shared.windowLayoutStyle
        guard style == .floatingIslands || style == .compact else { return }
        applyLayoutAndAppearance(force: false)
    }

    private func installWindowObserversIfNeeded() {
        guard windowObservers.isEmpty, let window = view.window else { return }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyLayoutAndAppearance(force: true)
                }
            }
            windowObservers.append(obs)
        }
    }

    private func applyLayoutAndAppearance(force: Bool) {
        let style = ThemeManager.shared.windowLayoutStyle
        let isFloating = style == .floatingIslands
        let isCompact = style == .compact
        let isFullScreen = view.window?.styleMask.contains(.fullScreen) ?? false
        let metrics = FloatingLayoutMetrics.resolve(for: view.bounds.size, isFullScreen: isFullScreen)

        if !force, lastAppliedStyle == style, lastAppliedMetrics == metrics {
            return
        }
        let previousStyle = lastAppliedStyle
        lastAppliedStyle = style
        lastAppliedMetrics = metrics

        // Safely settle compact-only terminal/panel states before switching back to classic or floating.
        if previousStyle == .compact && style != .compact {
            workspace.settleTerminalForLayoutChange(to: style)
        } else if style == .compact && previousStyle != .compact {
            workspace.onApplyToolPanelDock?(workspace.toolPanelDockPosition)
            workspace.onApplyToolPanelMaximized?(workspace.isToolPanelMaximized)
        } else if style != .compact {
            workspace.onApplyToolPanelDock?(.bottom)
            workspace.onApplyToolPanelMaximized?(false)
        }

        floatingChromeState.headerHeight = isCompact ? 32 : metrics.headerHeight
        floatingChromeState.isFullScreen = metrics.isFullScreen
        if workspace.isWindowFullScreen != isFullScreen {
            workspace.isWindowFullScreen = isFullScreen
        }

        visualEffectView.isHidden = !isFloating
        backdropTintView.isHidden = !isFloating
        if isFloating {
            view.layer?.backgroundColor = NSColor.clear.cgColor
            backdropTintView.layer?.backgroundColor = IslandGlassPalette.backdropTint.cgColor
        } else {
            view.layer?.backgroundColor = ZedTheme.background.cgColor
            backdropTintView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        topHeaderView.isHidden = isFloating || isCompact
        classicHeaderHeightConstraint.constant = (isFloating || isCompact) ? 0 : 38

        floatingHeaderView.isHidden = !isFloating
        floatingHeaderHeightConstraint.constant = isFloating ? metrics.headerHeight : 0
        if isFloating {
            floatingHeaderView.rootView = FloatingTopHeaderBarView(
                workspace: workspace,
                chromeState: floatingChromeState,
                isCompact: metrics.isCompact,
                isFullScreen: metrics.isFullScreen,
                headerHeight: metrics.headerHeight,
                horizontalPadding: metrics.outerPadding,
                controlsOffsetY: metrics.headerControlsOffsetY
            )
        }

        statusBarView.isHidden = isFloating
        statusBarHeightConstraint.constant = isFloating ? 0 : 26

        if isFloating {
            splitLeadingConstraint.constant = metrics.outerPadding
            splitTrailingConstraint.constant = -metrics.outerPadding
            splitTopConstraint.constant = metrics.headerHeight
            splitBottomConstraint.constant = -metrics.outerPadding
        } else if isCompact {
            splitLeadingConstraint.constant = 0
            splitTrailingConstraint.constant = 0
            splitTopConstraint.constant = 0
            splitBottomConstraint.constant = 0
        } else {
            splitLeadingConstraint.constant = 0
            splitTrailingConstraint.constant = 0
            splitTopConstraint.constant = 38
            splitBottomConstraint.constant = 0
        }

        mainSplitController.applyLayoutStyle(isFloating: isFloating, isCompact: isCompact, metrics: metrics)
    }
}
