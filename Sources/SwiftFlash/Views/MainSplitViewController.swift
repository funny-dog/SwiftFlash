import AppKit
import Combine
import SwiftUI

// MARK: - Passthrough Hosting View for Workspace Overlays

final class WorkspaceOverlayContainerView<Content: View>: NSHostingView<Content> {
    weak var workspace: WorkspaceState?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let workspace, workspace.activeOverlay != .none else {
            return nil
        }
        return super.hitTest(point)
    }
}

// MARK: - Vertical Split (Editor Top + Terminal Bottom)

@MainActor
final class EditorTerminalSplitController: NSSplitViewController {
    let workspace: WorkspaceState
    let terminalManager: TerminalTabManager
    private var editorWrapper: IslandWrapperViewController!
    private var terminalWrapper: IslandWrapperViewController!
    private var terminalSplitItem: NSSplitViewItem!
    private var terminalVisibleCancellable: AnyCancellable?
    private var floatingSplitView: FloatingAwareSplitView {
        splitView as! FloatingAwareSplitView
    }

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.terminalManager = TerminalTabManager(workingDirectory: workspace.rootURL)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let customSplit = FloatingAwareSplitView()
        customSplit.wantsLayer = true
        customSplit.layer?.backgroundColor = NSColor.clear.cgColor
        self.splitView = customSplit
        self.view = customSplit
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = false
        splitView.dividerStyle = .thin

        let editorVC = NSHostingController(rootView: EditorWorkspaceView(workspace: workspace))
        editorVC.safeAreaRegions = []
        editorWrapper = IslandWrapperViewController(kind: .editor, wrapping: editorVC)
        let editorItem = NSSplitViewItem(viewController: editorWrapper)
        editorItem.minimumThickness = 220
        editorItem.holdingPriority = NSLayoutConstraint.Priority(200)

        let terminalVC = NSHostingController(
            rootView: BottomPanelView(
                workspace: workspace,
                terminalManager: terminalManager,
                taskRunner: workspace.taskRunner
            )
        )
        terminalVC.safeAreaRegions = []
        terminalWrapper = IslandWrapperViewController(kind: .terminal, wrapping: terminalVC)
        terminalSplitItem = NSSplitViewItem(viewController: terminalWrapper)
        terminalSplitItem.canCollapse = true
        terminalSplitItem.minimumThickness = 140
        terminalSplitItem.maximumThickness = 460
        terminalSplitItem.holdingPriority = NSLayoutConstraint.Priority(260)
        terminalSplitItem.isCollapsed = !workspace.isTerminalVisible

        addSplitViewItem(editorItem)
        addSplitViewItem(terminalSplitItem)

        terminalVisibleCancellable = workspace.$isTerminalVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self, let item = self.terminalSplitItem else { return }
                let shouldCollapse = !visible
                if item.isCollapsed != shouldCollapse {
                    item.isCollapsed = shouldCollapse
                }
            }
    }

    func applyLayoutStyle(isFloating: Bool, metrics: FloatingLayoutMetrics) {
        floatingSplitView.isFloatingMode = isFloating
        floatingSplitView.floatingSpacing = metrics.islandSpacing
        editorWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
        terminalWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard let terminalSplitItem else { return }
        let visible = !terminalSplitItem.isCollapsed
        if workspace.isTerminalVisible != visible {
            workspace.isTerminalVisible = visible
        }
    }

    func toggleTerminal() {
        let shouldCollapse = !terminalSplitItem.isCollapsed
        terminalSplitItem.animator().isCollapsed = shouldCollapse
        workspace.isTerminalVisible = !shouldCollapse
        if shouldCollapse {
            workspace.onFocusEditorRequested?()
        }
    }

    func showBottomPanel(tab: BottomPanelTab) {
        workspace.bottomPanelTab = tab
        if terminalSplitItem.isCollapsed {
            terminalSplitItem.animator().isCollapsed = false
            workspace.isTerminalVisible = true
        }
    }

    func createNewTerminalTab() {
        showBottomPanel(tab: .terminal)
        terminalManager.createTab(in: workspace.rootURL)
    }

    func shutdownTerminal() {
        terminalManager.shutdownAll()
    }
}

// MARK: - Horizontal Split (Sidebar Left + Editor/Terminal Right)

@MainActor
final class MainSplitViewController: NSSplitViewController {
    let workspace: WorkspaceState
    private var sidebarWrapper: IslandWrapperViewController!
    private var sidebarItem: NSSplitViewItem!
    private var rightSplitController: EditorTerminalSplitController!
    private var hasAppliedInitialLayout = false
    private var sidebarVisibleCancellable: AnyCancellable?
    private var floatingSplitView: FloatingAwareSplitView {
        splitView as! FloatingAwareSplitView
    }

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let customSplit = FloatingAwareSplitView()
        customSplit.wantsLayer = true
        customSplit.layer?.backgroundColor = NSColor.clear.cgColor
        self.splitView = customSplit
        self.view = customSplit
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let sidebarVC = NSHostingController(rootView: SidebarView(workspace: workspace))
        sidebarVC.safeAreaRegions = []
        sidebarWrapper = IslandWrapperViewController(kind: .sidebar, wrapping: sidebarVC)
        sidebarItem = NSSplitViewItem(viewController: sidebarWrapper)
        sidebarItem.canCollapse = true
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 440
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        sidebarItem.isCollapsed = !workspace.isSidebarVisible

        rightSplitController = EditorTerminalSplitController(workspace: workspace)
        let rightItem = NSSplitViewItem(viewController: rightSplitController)
        rightItem.minimumThickness = 420
        rightItem.holdingPriority = NSLayoutConstraint.Priority(200)

        addSplitViewItem(sidebarItem)
        addSplitViewItem(rightItem)

        workspace.onToggleSidebarAction = { [weak self] in
            self?.toggleSidebar()
        }
        workspace.onSelectSidebarModeAction = { [weak self] mode in
            self?.selectOrToggleSidebar(mode: mode)
        }
        workspace.onToggleTerminalAction = { [weak self] in
            self?.toggleTerminal()
        }
        workspace.onShowBottomPanelAction = { [weak self] tab in
            self?.rightSplitController.showBottomPanel(tab: tab)
        }
        workspace.onNewTerminalTabAction = { [weak self] in
            self?.rightSplitController.createNewTerminalTab()
        }

        sidebarVisibleCancellable = workspace.$isSidebarVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self, let item = self.sidebarItem else { return }
                let shouldCollapse = !visible
                if item.isCollapsed != shouldCollapse {
                    item.isCollapsed = shouldCollapse
                }
            }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !hasAppliedInitialLayout else { return }
        hasAppliedInitialLayout = true
        if splitView.arrangedSubviews.count > 1 {
            splitView.setPosition(244, ofDividerAt: 0)
        }
        if rightSplitController.splitView.arrangedSubviews.count > 1 {
            let totalH = rightSplitController.view.bounds.height
            if totalH > 360 {
                rightSplitController.splitView.setPosition(totalH - 210, ofDividerAt: 0)
            }
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard let sidebarItem else { return }
        let visible = !sidebarItem.isCollapsed
        if workspace.isSidebarVisible != visible {
            workspace.isSidebarVisible = visible
        }
    }

    func toggleSidebar() {
        let shouldCollapse = !sidebarItem.isCollapsed
        sidebarItem.animator().isCollapsed = shouldCollapse
        workspace.isSidebarVisible = !shouldCollapse
    }

    func ensureSidebarVisible(mode: SidebarMode) {
        workspace.sidebarMode = mode
        if sidebarItem.isCollapsed {
            sidebarItem.animator().isCollapsed = false
            workspace.isSidebarVisible = true
        }
        if mode == .git {
            workspace.refreshGitMetadata()
        }
    }

    func selectOrToggleSidebar(mode: SidebarMode) {
        if !sidebarItem.isCollapsed && workspace.sidebarMode == mode {
            sidebarItem.animator().isCollapsed = true
            workspace.isSidebarVisible = false
        } else {
            workspace.sidebarMode = mode
            if sidebarItem.isCollapsed {
                sidebarItem.animator().isCollapsed = false
                workspace.isSidebarVisible = true
            }
            if mode == .git {
                workspace.refreshGitMetadata()
            }
        }
    }

    func toggleTerminal() {
        rightSplitController.toggleTerminal()
    }

    func applyLayoutStyle(isFloating: Bool, metrics: FloatingLayoutMetrics) {
        floatingSplitView.isFloatingMode = isFloating
        floatingSplitView.floatingSpacing = metrics.islandSpacing
        sidebarWrapper?.applyStyle(isFloating: isFloating, cornerRadius: metrics.cornerRadius)
        rightSplitController?.applyLayoutStyle(isFloating: isFloating, metrics: metrics)
    }

    func shutdownTerminal() {
        rightSplitController?.shutdownTerminal()
    }
}

// MARK: - Root Window Content Controller (Header + SplitView + Overlays)

@MainActor
final class RootIDEViewController: NSViewController {
    let workspace: WorkspaceState
    let mainSplitController: MainSplitViewController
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
    private var lastAppliedIsFloating: Bool?
    private var themeCancellable: AnyCancellable?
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
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1320, height: 840))
        container.wantsLayer = true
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
        topHeaderView.translatesAutoresizingMaskIntoConstraints = false
        topHeaderView.clipsToBounds = true
        view.addSubview(topHeaderView)

        let initialMetrics = FloatingLayoutMetrics.resolve(for: view.bounds.size, isFullScreen: false)
        floatingHeaderView = NSHostingView(
            rootView: FloatingTopHeaderBarView(
                workspace: workspace,
                isCompact: initialMetrics.isCompact,
                headerHeight: initialMetrics.headerHeight,
                horizontalPadding: initialMetrics.outerPadding
            )
        )
        floatingHeaderView.safeAreaRegions = []
        floatingHeaderView.translatesAutoresizingMaskIntoConstraints = false
        floatingHeaderView.wantsLayer = true
        floatingHeaderView.layer?.backgroundColor = NSColor.clear.cgColor
        view.addSubview(floatingHeaderView)

        addChild(mainSplitController)
        let splitView = mainSplitController.view
        splitView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(splitView)

        statusBarView = NSHostingView(rootView: StatusBarView(workspace: workspace))
        statusBarView.safeAreaRegions = []
        statusBarView.translatesAutoresizingMaskIntoConstraints = false
        statusBarView.clipsToBounds = true
        view.addSubview(statusBarView)

        overlayContainer = WorkspaceOverlayContainerView(
            rootView: WorkspaceOverlayHostView(workspace: workspace)
        )
        overlayContainer.safeAreaRegions = []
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
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        installWindowObserversIfNeeded()
        applyLayoutAndAppearance(force: true)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard ThemeManager.shared.windowLayoutStyle == .floatingIslands else { return }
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
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let isFullScreen = view.window?.styleMask.contains(.fullScreen) ?? false
        let metrics = FloatingLayoutMetrics.resolve(for: view.bounds.size, isFullScreen: isFullScreen)

        if !force, lastAppliedIsFloating == isFloating, lastAppliedMetrics == metrics {
            return
        }
        lastAppliedIsFloating = isFloating
        lastAppliedMetrics = metrics

        visualEffectView.isHidden = !isFloating
        backdropTintView.isHidden = !isFloating
        if isFloating {
            view.layer?.backgroundColor = NSColor.clear.cgColor
            backdropTintView.layer?.backgroundColor = IslandGlassPalette.backdropTint.cgColor
        } else {
            view.layer?.backgroundColor = ZedTheme.background.cgColor
            backdropTintView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        topHeaderView.isHidden = isFloating
        classicHeaderHeightConstraint.constant = isFloating ? 0 : 38

        floatingHeaderView.isHidden = !isFloating
        floatingHeaderHeightConstraint.constant = isFloating ? metrics.headerHeight : 0
        if isFloating {
            floatingHeaderView.rootView = FloatingTopHeaderBarView(
                workspace: workspace,
                isCompact: metrics.isCompact,
                headerHeight: metrics.headerHeight,
                horizontalPadding: metrics.outerPadding
            )
        }

        statusBarView.isHidden = isFloating
        statusBarHeightConstraint.constant = isFloating ? 0 : 26

        if isFloating {
            let topGap: CGFloat = metrics.isCompact ? 3 : 4
            splitLeadingConstraint.constant = metrics.outerPadding
            splitTrailingConstraint.constant = -metrics.outerPadding
            splitTopConstraint.constant = metrics.headerHeight + topGap
            splitBottomConstraint.constant = -metrics.outerPadding
        } else {
            splitLeadingConstraint.constant = 0
            splitTrailingConstraint.constant = 0
            splitTopConstraint.constant = 38
            splitBottomConstraint.constant = 0
        }

        mainSplitController.applyLayoutStyle(isFloating: isFloating, metrics: metrics)
    }
}
