import AppKit
import Combine
import QuartzCore
import SwiftUI

// MARK: - Floating Islands Layout Metrics

struct FloatingLayoutMetrics: Equatable, Sendable {
    let isCompact: Bool
    let outerPadding: CGFloat
    let islandSpacing: CGFloat
    let headerHeight: CGFloat
    let cornerRadius: CGFloat

    static func resolve(for size: CGSize, isFullScreen: Bool) -> FloatingLayoutMetrics {
        let compact = isFullScreen || size.width < 1040 || size.height < 640
        if compact {
            return FloatingLayoutMetrics(
                isCompact: true,
                outerPadding: 6,
                islandSpacing: 6,
                headerHeight: 38,
                cornerRadius: 11
            )
        }
        return FloatingLayoutMetrics(
            isCompact: false,
            outerPadding: 10,
            islandSpacing: 10,
            headerHeight: 42,
            cornerRadius: 14
        )
    }

    static let defaultHeaderHeight: CGFloat = 42
}

// MARK: - Floating Islands Glass Palette (Theme-Aware Dark & Light)

enum IslandSurfaceKind: Sendable {
    case sidebar
    case editor
    case terminal
}

@MainActor
enum IslandGlassPalette {
    static var isFloating: Bool {
        ThemeManager.shared.windowLayoutStyle == .floatingIslands
    }

    static var backdropTint: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.tabBarBackground.withAlphaComponent(0.38)
        }
        return ZedTheme.tabBarBackground.withAlphaComponent(0.28)
    }

    static func surfaceColor(for kind: IslandSurfaceKind) -> NSColor {
        switch kind {
        case .sidebar:
            return ZedTheme.sidebarBackground.withAlphaComponent(ZedTheme.isDark ? 0.62 : 0.68)
        case .editor:
            return ZedTheme.background.withAlphaComponent(ZedTheme.isDark ? 0.90 : 0.93)
        case .terminal:
            return ZedTheme.sidebarBackground.withAlphaComponent(ZedTheme.isDark ? 0.78 : 0.82)
        }
    }

    static var capsuleFill: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.activeTabBackground.withAlphaComponent(0.62)
        }
        return ZedTheme.background.withAlphaComponent(0.72)
    }

    static var softPillFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.08)
        }
        return NSColor.black.withAlphaComponent(0.05)
    }

    static var softPillHoverFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.14)
        }
        return NSColor.black.withAlphaComponent(0.09)
    }

    static var rimStroke: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.14)
        }
        return NSColor.black.withAlphaComponent(0.11)
    }

    static var innerHighlight: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.20)
        }
        return NSColor.white.withAlphaComponent(0.82)
    }

    static var hairlineSeparator: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.09)
        }
        return NSColor.black.withAlphaComponent(0.08)
    }

    static var accentSoftFill: NSColor {
        ZedTheme.cursor.withAlphaComponent(ZedTheme.isDark ? 0.22 : 0.14)
    }

    static var aiAccentTint: NSColor {
        ZedTheme.typeName
    }

    static var aiAccentSoftFill: NSColor {
        ZedTheme.typeName.withAlphaComponent(ZedTheme.isDark ? 0.18 : 0.14)
    }

    static var shadowColor: NSColor {
        NSColor.black.withAlphaComponent(ZedTheme.isDark ? 0.42 : 0.14)
    }

    static var activeTabCapsuleFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.11)
        }
        return ZedTheme.background.withAlphaComponent(0.92)
    }
}

// MARK: - AppKit Floating Island Wrapper (Clips AppKit Editor/PTY + Unclipped Shadow)

@MainActor
private final class IslandRimOverlayView: NSView {
    private let borderLayer = CAShapeLayer()
    private let highlightLayer = CAGradientLayer()
    private let highlightMask = CAShapeLayer()
    var cornerRadius: CGFloat = 14 {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        borderLayer.fillColor = nil
        borderLayer.lineWidth = 1.0
        layer?.addSublayer(borderLayer)

        highlightLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        highlightLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        highlightLayer.locations = [0.0, 0.28, 1.0]
        highlightMask.fillColor = nil
        highlightMask.lineWidth = 1.0
        highlightLayer.mask = highlightMask
        layer?.addSublayer(highlightLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func updatePalette() {
        borderLayer.strokeColor = IslandGlassPalette.rimStroke.cgColor
        highlightLayer.colors = [
            IslandGlassPalette.innerHighlight.cgColor,
            IslandGlassPalette.rimStroke.withAlphaComponent(0.08).cgColor,
            NSColor.clear.cgColor
        ]
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath(
            roundedRect: insetRect,
            cornerWidth: max(0, cornerRadius - 0.5),
            cornerHeight: max(0, cornerRadius - 0.5),
            transform: nil
        )
        borderLayer.frame = bounds
        borderLayer.path = path

        highlightLayer.frame = bounds
        highlightMask.frame = bounds
        highlightMask.path = CGPath(
            roundedRect: bounds.insetBy(dx: 1.0, dy: 1.0),
            cornerWidth: max(0, cornerRadius - 1.0),
            cornerHeight: max(0, cornerRadius - 1.0),
            transform: nil
        )
        CATransaction.commit()
    }
}

@MainActor
final class IslandHostContainerView: NSView {
    let kind: IslandSurfaceKind
    let clipView = NSView()
    private let rimView = IslandRimOverlayView()
    private var isFloating = false
    private var cornerRadius: CGFloat = 14

    init(kind: IslandSurfaceKind, childView: NSView) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        clipView.translatesAutoresizingMaskIntoConstraints = false
        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        clipView.layer?.cornerCurve = .continuous
        clipView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(clipView)

        childView.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(childView)

        rimView.translatesAutoresizingMaskIntoConstraints = false
        rimView.isHidden = true
        addSubview(rimView)

        NSLayoutConstraint.activate([
            clipView.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipView.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipView.topAnchor.constraint(equalTo: topAnchor),
            clipView.bottomAnchor.constraint(equalTo: bottomAnchor),

            childView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            childView.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            childView.topAnchor.constraint(equalTo: clipView.topAnchor),
            childView.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),

            rimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            rimView.trailingAnchor.constraint(equalTo: trailingAnchor),
            rimView.topAnchor.constraint(equalTo: topAnchor),
            rimView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyStyle(isFloating: Bool, cornerRadius: CGFloat) {
        self.isFloating = isFloating
        self.cornerRadius = cornerRadius

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isFloating {
            clipView.layer?.cornerRadius = cornerRadius
            clipView.layer?.cornerCurve = .continuous
            rimView.cornerRadius = cornerRadius
            rimView.updatePalette()
            rimView.isHidden = false
            rimView.needsLayout = true

            layer?.shadowColor = IslandGlassPalette.shadowColor.cgColor
            layer?.shadowOpacity = 1.0
            layer?.shadowRadius = ZedTheme.isDark ? 9 : 7
            layer?.shadowOffset = CGSize(width: 0, height: -2)
        } else {
            clipView.layer?.cornerRadius = 0
            rimView.isHidden = true
            layer?.shadowOpacity = 0
            layer?.shadowPath = nil
        }
        CATransaction.commit()
        updateShadowPath()
    }

    override func layout() {
        super.layout()
        updateShadowPath()
    }

    private func updateShadowPath() {
        guard isFloating, bounds.width > 1, bounds.height > 1 else {
            layer?.shadowPath = nil
            return
        }
        let path = CGPath(
            roundedRect: bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        layer?.shadowPath = path
    }
}

@MainActor
final class IslandWrapperViewController: NSViewController {
    let wrappedController: NSViewController
    let kind: IslandSurfaceKind
    private var containerView: IslandHostContainerView!

    init(kind: IslandSurfaceKind, wrapping controller: NSViewController) {
        self.kind = kind
        self.wrappedController = controller
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        addChild(wrappedController)
        let childView = wrappedController.view
        containerView = IslandHostContainerView(kind: kind, childView: childView)
        self.view = containerView
    }

    func applyStyle(isFloating: Bool, cornerRadius: CGFloat) {
        containerView?.applyStyle(isFloating: isFloating, cornerRadius: cornerRadius)
    }
}

// MARK: - Split View with Transparent Draggable Island Gap

@MainActor
final class FloatingAwareSplitView: NSSplitView {
    var isFloatingMode: Bool = false {
        didSet {
            if oldValue != isFloatingMode {
                wantsLayer = true
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.masksToBounds = !isFloatingMode
                adjustSubviews()
                needsDisplay = true
            }
        }
    }

    var floatingSpacing: CGFloat = 10 {
        didSet {
            if oldValue != floatingSpacing && isFloatingMode {
                adjustSubviews()
                needsDisplay = true
            }
        }
    }

    override var dividerThickness: CGFloat {
        isFloatingMode ? floatingSpacing : 1
    }

    override var dividerColor: NSColor {
        isFloatingMode ? .clear : ZedTheme.border
    }

    override func drawDivider(in rect: NSRect) {
        if isFloatingMode {
            return
        }
        ZedTheme.border.setFill()
        rect.fill()
    }
}

// MARK: - Floating Top Header Bar (Traffic Lights + Dynamic Capsule + Floating Actions)

struct FloatingTopHeaderBarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var taskRunner: TaskRunnerState
    @ObservedObject private var navHistory: NavigationHistory
    @ObservedObject private var themeManager = ThemeManager.shared
    let isCompact: Bool
    let headerHeight: CGFloat
    let horizontalPadding: CGFloat

    @State private var isTaskMenuHovered = false

    init(
        workspace: WorkspaceState,
        isCompact: Bool,
        headerHeight: CGFloat,
        horizontalPadding: CGFloat
    ) {
        self.workspace = workspace
        self.taskRunner = workspace.taskRunner
        self.navHistory = workspace.navigationHistory
        self.isCompact = isCompact
        self.headerHeight = headerHeight
        self.horizontalPadding = horizontalPadding
    }

    private var shouldShowWorktreeSelector: Bool {
        workspace.gitWorktrees.count > 1 || workspace.activeOverlay == .worktreeSwitcher
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let _ = themeManager.windowLayoutStyle
        GeometryReader { geo in
            let canCenterSymmetrically = geo.size.width >= 1180 && !isCompact
            ZStack {
                Color.clear
                TitlebarWindowDragArea()

                if canCenterSymmetrically {
                    HStack(spacing: 8) {
                        leftControls
                        Spacer(minLength: 8)
                        rightControls
                    }
                    .padding(.horizontal, horizontalPadding)

                    dynamicCapsule
                        .padding(.horizontal, 286)
                } else {
                    HStack(spacing: 8) {
                        leftControls
                            .layoutPriority(1)
                        Spacer(minLength: 4)
                        dynamicCapsule
                            .layoutPriority(0)
                        Spacer(minLength: 4)
                        rightControls
                            .layoutPriority(1)
                    }
                    .padding(.horizontal, horizontalPadding)
                }
            }
            .frame(width: geo.size.width, height: headerHeight)
        }
        .frame(height: headerHeight)
        .ignoresSafeArea()
    }

    private var leftControls: some View {
        HStack(spacing: 5) {
            // Reserve space for native macOS traffic lights sitting directly on the glass backdrop
            Color.clear
                .frame(width: max(62, 72 - horizontalPadding), height: 1)

            FloatingCapsuleIconButton(
                icon: "sidebar.left",
                isActive: workspace.isSidebarVisible,
                accentColor: workspace.isSidebarVisible ? ZedTheme.function : nil,
                helpText: L10n("header.sidebar.help")
            ) {
                workspace.onToggleSidebarAction?()
            }

            if !isCompact {
                HStack(spacing: 2) {
                    FloatingCapsuleIconButton(
                        icon: "chevron.left",
                        iconSize: 10,
                        size: 24,
                        isDisabled: !navHistory.canGoBack,
                        showSurface: false,
                        helpText: L10n("menu.go.back") + " (⌃-)"
                    ) {
                        workspace.navigateBack()
                    }
                    FloatingCapsuleIconButton(
                        icon: "chevron.right",
                        iconSize: 10,
                        size: 24,
                        isDisabled: !navHistory.canGoForward,
                        showSurface: false,
                        helpText: L10n("menu.go.forward") + " (⌃⇧-)"
                    ) {
                        workspace.navigateForward()
                    }
                }
            }
        }
    }

    private var dynamicCapsule: some View {
        HStack(spacing: 5) {
            // Project Selector
            DynamicCapsuleSegmentButton(
                isActive: workspace.activeOverlay == .projectSwitcher,
                helpText: workspace.hasWorkspaceOpen ? L10n("header.project.help") : L10n("menu.file.openFolder")
            ) {
                if workspace.hasWorkspaceOpen {
                    workspace.toggleOverlay(.projectSwitcher)
                } else {
                    workspace.openFolderPanel()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: workspace.hasWorkspaceOpen ? "folder.fill" : "folder.badge.plus")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    Text(workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("menu.file.openFolder"))
                        .font(themeManager.uiSwiftUIFont(size: 12, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            // Contextual Git Info
            if workspace.hasWorkspaceOpen && workspace.isGitRepository {
                Text("/")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.65))

                if shouldShowWorktreeSelector && !isCompact {
                    DynamicCapsuleSegmentButton(
                        isActive: workspace.activeOverlay == .worktreeSwitcher,
                        helpText: L10n("header.worktree.help")
                    ) {
                        workspace.toggleOverlay(.worktreeSwitcher)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.and.arrow.down.left")
                                .font(.system(size: 9.5, weight: .medium))
                            Text(workspace.currentWorktreeName)
                                .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundColor(Color(nsColor: workspace.activeOverlay == .worktreeSwitcher ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    }
                }

                DynamicCapsuleSegmentButton(
                    isActive: workspace.activeOverlay == .branchSwitcher,
                    helpText: L10n("header.branch.help")
                ) {
                    workspace.toggleOverlay(.branchSwitcher)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.function).opacity(0.9))
                        Text(workspace.gitBranch)
                            .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if workspace.gitAheadCount > 0 || workspace.gitBehindCount > 0 {
                    Button {
                        workspace.onSelectSidebarModeAction?(.git)
                    } label: {
                        HStack(spacing: 3) {
                            if workspace.gitAheadCount > 0 {
                                Text("↑\(workspace.gitAheadCount)")
                            }
                            if workspace.gitBehindCount > 0 {
                                Text("↓\(workspace.gitBehindCount)")
                            }
                        }
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(nsColor: IslandGlassPalette.accentSoftFill)))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("floating.aheadBehindHelp"))
                }
            }

            // Collapsed-sidebar diagnostics indicator
            if !workspace.isSidebarVisible && (workspace.totalErrorCount > 0 || workspace.totalWarningCount > 0) {
                Button {
                    workspace.showBottomPanel(.problems)
                } label: {
                    HStack(spacing: 4) {
                        if workspace.totalErrorCount > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 9))
                                Text("\(workspace.totalErrorCount)")
                            }
                            .foregroundColor(Color(nsColor: NSColor(hex: 0xE06C75)))
                        }
                        if workspace.totalWarningCount > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9))
                                Text("\(workspace.totalWarningCount)")
                            }
                            .foregroundColor(Color(nsColor: NSColor(hex: 0xE5C07B)))
                        }
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color(nsColor: IslandGlassPalette.softPillFill)))
                }
                .buttonStyle(.plain)
                .help(L10n("statusbar.problemsHelp"))
            }

            Rectangle()
                .fill(Color(nsColor: IslandGlassPalette.rimStroke))
                .frame(width: 1, height: 13)
                .padding(.horizontal, 2)

            // Quick Open (⌘P)
            DynamicCapsuleSegmentButton(
                isActive: workspace.activeOverlay == .quickOpen,
                helpText: L10n("header.quickOpen.help")
            ) {
                workspace.toggleOverlay(.quickOpen)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(Color(nsColor: workspace.activeOverlay == .quickOpen ? ZedTheme.function : ZedTheme.secondaryText))
            }

            // Command Palette (actual shortcut: ⌘⇧P)
            Button {
                workspace.toggleOverlay(.commandPalette)
            } label: {
                HStack(spacing: 3) {
                    Text("⌘⇧P")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                }
                .foregroundColor(Color(nsColor: workspace.activeOverlay == .commandPalette ? ZedTheme.function : ZedTheme.secondaryText))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2.5)
                .background(
                    Capsule().fill(
                        Color(nsColor: workspace.activeOverlay == .commandPalette
                            ? IslandGlassPalette.accentSoftFill
                            : IslandGlassPalette.softPillFill)
                    )
                )
            }
            .buttonStyle(.plain)
            .help(L10n("commandPalette.help"))
        }
        .padding(.horizontal, 8)
        .frame(height: isCompact ? 26 : 29)
        .background(
            Capsule()
                .fill(Color(nsColor: IslandGlassPalette.capsuleFill))
        )
        .overlay(
            Capsule()
                .stroke(
                    LinearGradient(
                        colors: [
                            Color(nsColor: IslandGlassPalette.innerHighlight),
                            Color(nsColor: IslandGlassPalette.rimStroke)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(
            color: Color(nsColor: IslandGlassPalette.shadowColor).opacity(0.65),
            radius: 7,
            y: 2
        )
    }

    private var rightControls: some View {
        HStack(spacing: 5) {
            if workspace.hasWorkspaceOpen, !taskRunner.detectedTasks.isEmpty, !isCompact {
                HStack(spacing: 1) {
                    Menu {
                        let targetTasks = taskRunner.detectedTasks.filter { $0.id.hasPrefix("spm-exec-") || $0.id.hasPrefix("spm-test-") }
                        let generalTasks = taskRunner.detectedTasks.filter { !($0.id.hasPrefix("spm-exec-") || $0.id.hasPrefix("spm-test-")) }

                        if !targetTasks.isEmpty {
                            Section(L10n("runner.swiftpmTargets")) {
                                ForEach(targetTasks) { task in
                                    Button {
                                        workspace.runTask(task)
                                    } label: {
                                        HStack {
                                            Image(systemName: task.kind == .test ? "checkmark.diamond" : "play.circle")
                                            Text("\(task.name)  (\(task.sourceLabel))")
                                            if task.id == taskRunner.selectedTask?.id {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        ForEach(generalTasks) { task in
                            Button {
                                workspace.runTask(task)
                            } label: {
                                HStack {
                                    Text("\(task.name)  (\(task.sourceLabel))")
                                    if task.id == taskRunner.selectedTask?.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(Color(nsColor: isTaskMenuHovered ? ZedTheme.primaryText : ZedTheme.mutedText))
                            .frame(width: 18, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { isTaskMenuHovered = $0 }
                    .help(L10n("runner.selectTaskHelp"))

                    if taskRunner.isRunning {
                        FloatingCapsuleIconButton(
                            icon: "stop.fill",
                            iconSize: 9.5,
                            size: 22,
                            isActive: true,
                            accentColor: ZedTheme.attribute,
                            showSurface: false,
                            helpText: L10n("runner.stopHelp")
                        ) {
                            workspace.stopRunningTask()
                        }
                    } else {
                        FloatingCapsuleIconButton(
                            icon: "play.fill",
                            iconSize: 9.5,
                            size: 22,
                            showSurface: false,
                            helpText: L10n("runner.runHelp")
                        ) {
                            workspace.runDefaultRunTask()
                        }
                    }

                    if taskRunner.detectedTasks.contains(where: { $0.kind == .test }) {
                        FloatingCapsuleIconButton(
                            icon: "checkmark.diamond",
                            iconSize: 10,
                            size: 22,
                            showSurface: false,
                            helpText: L10n("runner.testHelp")
                        ) {
                            workspace.runDefaultTestTask()
                        }
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: 27)
                .background(Capsule().fill(Color(nsColor: IslandGlassPalette.capsuleFill)))
                .overlay(Capsule().stroke(Color(nsColor: IslandGlassPalette.rimStroke), lineWidth: 1))
            }

            // Terminal Capsule Button
            FloatingActionCapsuleButton(
                icon: "terminal",
                title: isCompact ? nil : L10n("floating.terminal"),
                isActive: workspace.isTerminalVisible,
                activeColor: ZedTheme.function,
                helpText: L10n("header.terminal.help")
            ) {
                workspace.onToggleTerminalAction?()
            }

            // AI Commit Capsule Button (contextual to Git repositories)
            if workspace.hasWorkspaceOpen && workspace.isGitRepository {
                FloatingAICommitCapsuleButton(
                    workspace: workspace,
                    gitDraft: workspace.gitDraft,
                    showTitle: !isCompact
                )
            }

            // Settings Button
            FloatingCapsuleIconButton(
                icon: "gearshape",
                isActive: workspace.activeOverlay == .settings,
                accentColor: workspace.activeOverlay == .settings ? ZedTheme.function : nil,
                helpText: L10n("header.settings.help")
            ) {
                workspace.toggleOverlay(.settings)
            }
        }
    }
}

private struct FloatingAICommitCapsuleButton: View {
    @ObservedObject var workspace: WorkspaceState
    let gitDraft: GitDraftState
    let showTitle: Bool
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isGenerating = gitDraft.isGeneratingCommitMessage
        Button {
            workspace.sidebarMode = .git
            workspace.gitPanelTab = .changes
            if !workspace.isSidebarVisible {
                workspace.onSelectSidebarModeAction?(.git)
            } else {
                workspace.refreshGitMetadata()
            }
            if !isGenerating,
               !workspace.gitChanges.isEmpty,
               gitDraft.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                workspace.generateDraftCommitMessage()
            }
        } label: {
            HStack(spacing: 4.5) {
                if isGenerating {
                    ProgressView()
                        .scaleEffect(0.45)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .medium))
                }
                if showTitle {
                    Text(L10n("floating.aiCommit"))
                        .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundColor(Color(nsColor: IslandGlassPalette.aiAccentTint))
            .padding(.horizontal, showTitle ? 9.5 : 7.5)
            .frame(height: 27)
            .background(
                Capsule().fill(
                    Color(nsColor: isHovered
                        ? IslandGlassPalette.aiAccentSoftFill.withAlphaComponent(ZedTheme.isDark ? 0.28 : 0.22)
                        : IslandGlassPalette.capsuleFill)
                )
            )
            .overlay(
                Capsule().stroke(
                    Color(nsColor: IslandGlassPalette.aiAccentTint.withAlphaComponent(isHovered ? 0.45 : 0.24)),
                    lineWidth: 1
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(L10n("floating.aiCommitHelp"))
    }
}

private struct FloatingActionCapsuleButton: View {
    let icon: String
    let title: String?
    var isActive: Bool = false
    var activeColor: NSColor? = nil
    let helpText: String
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let fg: NSColor = isActive
            ? (activeColor ?? ZedTheme.primaryText)
            : (isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText)
        let bg: NSColor = isActive
            ? IslandGlassPalette.accentSoftFill
            : (isHovered ? IslandGlassPalette.softPillHoverFill : IslandGlassPalette.capsuleFill)
        let stroke: NSColor = isActive
            ? (activeColor ?? ZedTheme.cursor).withAlphaComponent(0.38)
            : IslandGlassPalette.rimStroke

        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                if let title {
                    Text(title)
                        .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundColor(Color(nsColor: fg))
            .padding(.horizontal, title == nil ? 7.5 : 9.5)
            .frame(height: 27)
            .background(Capsule().fill(Color(nsColor: bg)))
            .overlay(Capsule().stroke(Color(nsColor: stroke), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

private struct FloatingCapsuleIconButton: View {
    let icon: String
    var iconSize: CGFloat = 11
    var size: CGFloat = 27
    var isActive: Bool = false
    var isDisabled: Bool = false
    var accentColor: NSColor? = nil
    var showSurface: Bool = true
    let helpText: String
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let fg: NSColor = {
            if isDisabled { return ZedTheme.mutedText.withAlphaComponent(0.38) }
            if isActive { return accentColor ?? ZedTheme.primaryText }
            if isHovered { return ZedTheme.primaryText }
            return ZedTheme.secondaryText
        }()
        let bg: NSColor = {
            if isDisabled { return showSurface ? IslandGlassPalette.capsuleFill.withAlphaComponent(0.5) : .clear }
            if isActive { return IslandGlassPalette.accentSoftFill }
            if isHovered { return IslandGlassPalette.softPillHoverFill }
            return showSurface ? IslandGlassPalette.capsuleFill : .clear
        }()

        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundColor(Color(nsColor: fg))
                .frame(width: size, height: size)
                .background(Circle().fill(Color(nsColor: bg)))
                .overlay(
                    Circle().stroke(
                        Color(nsColor: showSurface
                            ? (isActive ? (accentColor ?? ZedTheme.cursor).withAlphaComponent(0.35) : IslandGlassPalette.rimStroke)
                            : .clear),
                        lineWidth: 1
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

private struct DynamicCapsuleSegmentButton<Label: View>: View {
    var isActive: Bool = false
    let helpText: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            label()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(
                        isActive
                            ? Color(nsColor: IslandGlassPalette.accentSoftFill)
                            : (isHovered ? Color(nsColor: IslandGlassPalette.softPillHoverFill) : Color.clear)
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

// MARK: - Floating Sidebar Segmented Switcher & Compact Footer

struct FloatingSidebarHeaderView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        HStack(spacing: 3) {
            segmentButton(
                mode: .explorer,
                icon: "folder",
                title: L10n("sidebar.tab.files"),
                showBadge: false
            )
            segmentButton(
                mode: .git,
                icon: "arrow.triangle.branch",
                title: L10n("sidebar.tab.git"),
                showBadge: !workspace.gitChanges.isEmpty
            )
            segmentButton(
                mode: .search,
                icon: "magnifyingglass",
                title: L10n("sidebar.tab.search"),
                showBadge: false
            )
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: IslandGlassPalette.softPillFill))
        )
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func segmentButton(
        mode: SidebarMode,
        icon: String,
        title: String,
        showBadge: Bool
    ) -> some View {
        let isActive = workspace.sidebarMode == mode
        return Button {
            workspace.sidebarMode = mode
            if mode == .git {
                workspace.refreshGitMetadata()
            } else if mode == .search {
                workspace.searchFocusNonce &+= 1
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
                    .font(themeManager.uiSwiftUIFont(size: 11, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                if showBadge {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.function))
                        .frame(width: 5, height: 5)
                }
            }
            .foregroundColor(Color(nsColor: isActive ? ZedTheme.primaryText : ZedTheme.secondaryText))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? Color(nsColor: IslandGlassPalette.activeTabCapsuleFill) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(isActive ? Color(nsColor: IslandGlassPalette.rimStroke) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.14), value: isActive)
    }
}

struct FloatingSidebarFooterView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var lspManager = LSPManager.shared

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.editorStatus = workspace.editorStatus
    }

    private var visibleStatusMessage: String? {
        let msg = editorStatus.statusMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty, msg != L10n("status.ready") else { return nil }
        return msg
    }

    private var hasActiveLSPForFocusedTab: Bool {
        guard let tab = workspace.focusedTab,
              let def = lspManager.serverDefinition(for: tab.language, url: tab.url) else {
            return false
        }
        return lspManager.hasActiveServer(id: def.id, workspaceRoot: workspace.rootURL)
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        HStack(spacing: 6) {
            // Diagnostics counter (clickable to open Problems panel)
            Button {
                workspace.showBottomPanel(.problems)
            } label: {
                let hasErrors = workspace.totalErrorCount > 0
                let hasWarnings = workspace.totalWarningCount > 0
                HStack(spacing: 5) {
                    HStack(spacing: 2) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(nsColor: hasErrors ? NSColor(hex: 0xE06C75) : ZedTheme.mutedText))
                        Text("\(workspace.totalErrorCount)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: hasErrors ? ZedTheme.primaryText : ZedTheme.mutedText))
                    }
                    HStack(spacing: 2) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(nsColor: hasWarnings ? NSColor(hex: 0xE5C07B) : ZedTheme.mutedText))
                        Text("\(workspace.totalWarningCount)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: hasWarnings ? ZedTheme.primaryText : ZedTheme.mutedText))
                    }
                }
            }
            .buttonStyle(.plain)
            .help(L10n("statusbar.problemsHelp"))

            Spacer(minLength: 4)

            if let msg = visibleStatusMessage {
                Text(msg)
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if themeManager.showPerformanceStats && editorStatus.lastRenderLatencyMs > 0 {
                Text(String(format: "%.1fms", editorStatus.lastRenderLatencyMs))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            } else if hasActiveLSPForFocusedTab {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.string))
                        .frame(width: 5, height: 5)
                    Text(L10n("floating.lspReady"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
            } else if workspace.hasWorkspaceOpen && !workspace.allWorkspaceFiles.isEmpty {
                Text(L10n("floating.filesCountFormat", workspace.allWorkspaceFiles.count))
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                .frame(height: 1)
        }
    }
}

// MARK: - Isolated Editor Tab Bar HUD Pill (Cursor / LSP / Encoding / Indent / Line Ending)

struct FloatingEditorTabHUDView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var lspManager = LSPManager.shared

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.editorStatus = workspace.editorStatus
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        if let tab = workspace.focusedTab {
            if tab.isMarkdownPreview {
                Text(L10n("editor.markdown.previewReadOnly"))
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color(nsColor: IslandGlassPalette.softPillFill)))
            } else {
                HStack(spacing: 4) {
                    if tab.isLargeFileMode {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8.5))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                            .help(L10n("statusbar.largeFileMode.help"))
                    }

                    Button {
                        workspace.presentGoToLine()
                    } label: {
                        Text(L10n("statusbar.cursorFormat", editorStatus.cursorLine, editorStatus.cursorColumn))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(L10n("menu.edit.goToLine"))

                    Rectangle()
                        .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                        .frame(width: 1, height: 10)

                    Menu {
                        Menu(L10n("statusbar.indent.help")) {
                            Button(L10n("statusbar.indent.spacesFormat", 2)) {
                                workspace.setIndentStyle(.spaces(2), for: tab.id)
                            }
                            Button(L10n("statusbar.indent.spacesFormat", 4)) {
                                workspace.setIndentStyle(.spaces(4), for: tab.id)
                            }
                            Button(L10n("statusbar.indent.tabsFormat", 4)) {
                                workspace.setIndentStyle(.tabs(4), for: tab.id)
                            }
                        }

                        Menu(L10n("statusbar.lineEnding.help")) {
                            Button("LF (\\n)") {
                                workspace.convertLineEnding(to: .lineFeed, for: tab.id)
                            }
                            Button("CRLF (\\r\\n)") {
                                workspace.convertLineEnding(to: .carriageReturnLineFeed, for: tab.id)
                            }
                        }

                        if tab.url != nil {
                            Menu(L10n("statusbar.encoding.reopen")) {
                                ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                    Button(item.name) {
                                        workspace.reopenTab(id: tab.id, withEncoding: item.encoding)
                                    }
                                }
                            }
                        }
                        Menu(L10n("statusbar.encoding.saveWith")) {
                            ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                Button(item.name) {
                                    workspace.saveTabWithEncoding(item.encoding, for: tab.id)
                                }
                            }
                        }

                        if lspManager.serverDefinition(for: tab.language, url: tab.url) != nil {
                            Divider()
                            Button(L10n("statusbar.lsp.help")) {
                                workspace.openSettings(section: .languageServers)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if let def = lspManager.serverDefinition(for: tab.language, url: tab.url) {
                                Circle()
                                    .fill(Color(nsColor: lspDotColor(for: def)))
                                    .frame(width: 5, height: 5)
                            }
                            Text(tab.encoding.flashDisplayName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .lineLimit(1)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L10n("floating.editorMetaHelp"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color(nsColor: IslandGlassPalette.softPillFill)))
                .overlay(Capsule().stroke(Color(nsColor: IslandGlassPalette.hairlineSeparator), lineWidth: 1))
            }
        }
    }

    private func lspDotColor(for def: LSPServerDefinition) -> NSColor {
        if lspManager.hasActiveServer(id: def.id, workspaceRoot: workspace.rootURL) {
            return ZedTheme.string
        }
        switch lspManager.status(for: def.id) {
        case .detected, .installed: return ZedTheme.function
        case .installing: return ZedTheme.typeName
        case .failed: return ZedTheme.attribute
        case .notInstalled: return ZedTheme.mutedText
        }
    }
}
