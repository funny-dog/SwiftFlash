import AppKit
import Combine
import QuartzCore
import SwiftUI

// MARK: - Floating Islands Layout Metrics

struct FloatingLayoutMetrics: Equatable, Sendable {
    let isCompact: Bool
    let isFullScreen: Bool
    let outerPadding: CGFloat
    let islandSpacing: CGFloat
    let headerHeight: CGFloat
    let cornerRadius: CGFloat

    /// Keep top bar controls vertically centered across windowed, compact, and full-screen sizes.
    var headerControlsOffsetY: CGFloat { 0 }

    static func resolve(for size: CGSize, isFullScreen: Bool) -> FloatingLayoutMetrics {
        let compact = isFullScreen || size.width < 1040 || size.height < 640
        if compact {
            return FloatingLayoutMetrics(
                isCompact: true,
                isFullScreen: isFullScreen,
                outerPadding: 6,
                islandSpacing: 6,
                headerHeight: 36,
                cornerRadius: 11
            )
        }
        return FloatingLayoutMetrics(
            isCompact: false,
            isFullScreen: false,
            outerPadding: 10,
            islandSpacing: 10,
            headerHeight: 40,
            cornerRadius: 14
        )
    }

    static let defaultHeaderHeight: CGFloat = 40
}

@MainActor
final class FloatingChromeState: ObservableObject {
    @Published var headerHeight: CGFloat = FloatingLayoutMetrics.defaultHeaderHeight
    @Published var isFullScreen: Bool = false
    @Published var capsuleMidX: CGFloat? = nil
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
            return ZedTheme.tabBarBackground.withAlphaComponent(0.36)
        }
        return ZedTheme.tabBarBackground.withAlphaComponent(0.24)
    }

    static func surfaceColor(for kind: IslandSurfaceKind) -> NSColor {
        switch kind {
        case .sidebar:
            return ZedTheme.sidebarBackground.withAlphaComponent(ZedTheme.isDark ? 0.68 : 0.72)
        case .editor:
            return ZedTheme.background.withAlphaComponent(ZedTheme.isDark ? 0.90 : 0.93)
        case .terminal:
            return ZedTheme.sidebarBackground.withAlphaComponent(ZedTheme.isDark ? 0.82 : 0.86)
        }
    }

    static var popoverTint: NSColor {
        ZedTheme.sidebarBackground.withAlphaComponent(ZedTheme.isDark ? 0.76 : 0.84)
    }

    static var capsuleFill: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.activeTabBackground.withAlphaComponent(0.78)
        }
        return ZedTheme.background.withAlphaComponent(0.84)
    }

    static var activeCapsuleFill: NSColor {
        let base = ZedTheme.isDark ? ZedTheme.activeTabBackground : ZedTheme.background
        let blended = base.blended(withFraction: ZedTheme.isDark ? 0.24 : 0.14, of: ZedTheme.function) ?? base
        return blended.withAlphaComponent(ZedTheme.isDark ? 0.84 : 0.90)
    }

    static var softPillFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.08)
        }
        return NSColor.black.withAlphaComponent(0.055)
    }

    static var softPillHoverFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.15)
        }
        return NSColor.black.withAlphaComponent(0.10)
    }

    static var rimStroke: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.14)
        }
        return NSColor.black.withAlphaComponent(0.11)
    }

    static var innerHighlight: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.22)
        }
        return NSColor.white.withAlphaComponent(0.85)
    }

    static var hairlineSeparator: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.09)
        }
        return NSColor.black.withAlphaComponent(0.08)
    }

    static var accentSoftFill: NSColor {
        ZedTheme.cursor.withAlphaComponent(ZedTheme.isDark ? 0.26 : 0.16)
    }

    static var shadowColor: NSColor {
        NSColor.black.withAlphaComponent(ZedTheme.isDark ? 0.42 : 0.16)
    }

    static var activeTabCapsuleFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.12)
        }
        return ZedTheme.background.withAlphaComponent(0.94)
    }
}

// MARK: - Reusable Frosted Blur View for Popovers/Dropdowns

struct FloatingBackdropBlurView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

// MARK: - AppKit Floating Island Wrapper (Continuous Surface + Clip + Rim + Shadow)

@MainActor
private final class IslandRimOverlayView: NSView {
    private let borderLayer = CALayer()
    private let highlightLayer = CAGradientLayer()
    private let highlightMask = CALayer()
    var cornerRadius: CGFloat = 14 {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        borderLayer.backgroundColor = nil
        borderLayer.borderWidth = 1.0
        borderLayer.cornerCurve = .continuous
        layer?.addSublayer(borderLayer)

        highlightLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        highlightLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        highlightLayer.locations = [0.0, 0.28, 1.0]

        highlightMask.backgroundColor = nil
        highlightMask.borderWidth = 1.0
        highlightMask.borderColor = NSColor.white.cgColor
        highlightMask.cornerCurve = .continuous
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
        borderLayer.borderColor = IslandGlassPalette.rimStroke.cgColor
        highlightLayer.colors = [
            IslandGlassPalette.innerHighlight.cgColor,
            IslandGlassPalette.rimStroke.withAlphaComponent(0.08).cgColor,
            NSColor.clear.cgColor
        ]
    }

    override func layout() {
        super.layout()
        guard bounds.width > 2, bounds.height > 2 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        borderLayer.cornerRadius = cornerRadius
        borderLayer.cornerCurve = .continuous

        highlightLayer.frame = bounds
        let innerRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        highlightMask.frame = innerRect
        highlightMask.cornerRadius = max(0, cornerRadius - 1.0)
        highlightMask.cornerCurve = .continuous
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
        layer?.cornerCurve = .continuous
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
            let surface = IslandGlassPalette.surfaceColor(for: kind)
            layer?.cornerRadius = cornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = surface.cgColor
            layer?.masksToBounds = false
            layer?.shadowColor = IslandGlassPalette.shadowColor.cgColor
            layer?.shadowOpacity = 1.0
            layer?.shadowRadius = ZedTheme.isDark ? 6 : 5
            layer?.shadowOffset = CGSize(width: 0, height: -1.5)
            layer?.shadowPath = nil

            clipView.layer?.cornerRadius = cornerRadius
            clipView.layer?.cornerCurve = .continuous
            clipView.layer?.backgroundColor = NSColor.clear.cgColor

            rimView.cornerRadius = cornerRadius
            rimView.updatePalette()
            rimView.isHidden = false
            rimView.needsLayout = true
        } else {
            layer?.cornerRadius = 0
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.shadowOpacity = 0
            layer?.shadowPath = nil

            clipView.layer?.cornerRadius = 0
            clipView.layer?.backgroundColor = NSColor.clear.cgColor
            rimView.isHidden = true
        }
        CATransaction.commit()
    }
}

@MainActor
final class IslandWrapperViewController: NSViewController {
    let wrappedController: NSViewController
    let kind: IslandSurfaceKind
    private(set) var containerView: IslandHostContainerView!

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

// MARK: - Unclipped Draggable Split Container (Real 10px / 6px Gaps & Unclipped Shadows)

@MainActor
final class IslandDividerHandleView: NSView {
    var isVerticalSplit: Bool { // true = left|right divider, false = top|bottom divider
        didSet {
            if oldValue != isVerticalSplit {
                updateTrackingAreas()
                window?.invalidateCursorRects(for: self)
            }
        }
    }
    var isFloatingMode: Bool = false {
        didSet { updateDividerColor() }
    }
    var isCompactMode: Bool = false {
        didSet { updateDividerColor() }
    }
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragEnded: (() -> Void)?

    private var dragStartLocation: NSPoint?
    private var cursorTrackingArea: NSTrackingArea?
    private var isDragging = false

    private var resizeCursor: NSCursor {
        isVerticalSplit ? .resizeLeftRight : .resizeUpDown
    }

    var interactiveHitRect: NSRect {
        let pad: CGFloat = isFloatingMode ? 1 : 3
        return bounds.insetBy(
            dx: isVerticalSplit ? -pad : 0,
            dy: isVerticalSplit ? 0 : -pad
        )
    }

    init(isVerticalSplit: Bool) {
        self.isVerticalSplit = isVerticalSplit
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        updateDividerColor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateDividerColor() {
        if isFloatingMode {
            layer?.backgroundColor = NSColor.clear.cgColor
        } else if isCompactMode {
            layer?.backgroundColor = ZedTheme.border.withAlphaComponent(0.55).cgColor
        } else {
            layer?.backgroundColor = ZedTheme.border.cgColor
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let localPoint = convert(point, from: superview)
        return interactiveHitRect.contains(localPoint) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea {
            removeTrackingArea(cursorTrackingArea)
            self.cursorTrackingArea = nil
        }
        guard !isHidden, bounds.width > 0, bounds.height > 0 else { return }
        let area = NSTrackingArea(
            rect: interactiveHitRect,
            options: [.cursorUpdate, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    private func isPointerUnoccluded(at windowLocation: NSPoint) -> Bool {
        guard let contentView = window?.contentView else { return false }
        let ptInContent = contentView.convert(windowLocation, from: nil)
        return contentView.hitTest(ptInContent) === self
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: resizeCursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        if isDragging || isPointerUnoccluded(at: event.locationInWindow) {
            resizeCursor.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if isDragging || isPointerUnoccluded(at: event.locationInWindow) {
            resizeCursor.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if isDragging || isPointerUnoccluded(at: event.locationInWindow) {
            resizeCursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        if let contentView = window?.contentView {
            let hit = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil))
            if hit === self || hit is FlashTextView || hit is IslandDividerHandleView {
                return
            }
        }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        dragStartLocation = event.locationInWindow
        if !isDragging {
            isDragging = true
            resizeCursor.push()
        }
        onDragBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartLocation else { return }
        let current = event.locationInWindow
        let delta = isVerticalSplit ? (current.x - start.x) : (current.y - start.y)
        onDragDelta?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartLocation = nil
        if isDragging {
            isDragging = false
            NSCursor.pop()
        }
        onDragEnded?()
    }
}

@MainActor
final class IslandSplitContainerView: NSView {
    enum Axis {
        case horizontal // firstView = left, secondView = right
        case vertical   // firstView = top (flex), secondView = bottom (fixed/draggable)
    }

    enum PinnedSide {
        case first
        case second
    }

    private(set) var axis: Axis
    let pinnedSide: PinnedSide
    let firstView: NSView
    let secondView: NSView
    let dividerView: IslandDividerHandleView

    var isCompactMode: Bool = false {
        didSet {
            if oldValue != isCompactMode {
                dividerView.isCompactMode = isCompactMode
            }
        }
    }

    var isSecondMaximized: Bool = false {
        didSet {
            guard oldValue != isSecondMaximized else { return }
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    func setAxis(_ newAxis: Axis) {
        guard axis != newAxis else { return }
        axis = newAxis
        dividerView.isVerticalSplit = (newAxis == .horizontal)
        needsLayout = true
        layoutSubtreeIfNeeded()
        dividerView.updateTrackingAreas()
        window?.invalidateCursorRects(for: dividerView)
    }

    var isFloatingMode: Bool = false {
        didSet {
            if oldValue != isFloatingMode {
                dividerView.isFloatingMode = isFloatingMode
                needsLayout = true
                layoutSubtreeIfNeeded()
                dividerView.updateTrackingAreas()
                window?.invalidateCursorRects(for: dividerView)
            }
        }
    }

    var floatingSpacing: CGFloat = 10 {
        didSet {
            if oldValue != floatingSpacing {
                needsLayout = true
                if isFloatingMode {
                    layoutSubtreeIfNeeded()
                    dividerView.updateTrackingAreas()
                    window?.invalidateCursorRects(for: dividerView)
                }
            }
        }
    }

    var isFirstCollapsed: Bool = false {
        didSet {
            guard pinnedSide == .first, oldValue != isFirstCollapsed else { return }
            firstView.isHidden = isFirstCollapsed
            dividerView.isHidden = isFirstCollapsed
            needsLayout = true
            layoutSubtreeIfNeeded()
            onCollapseStateChanged?()
        }
    }

    var isSecondCollapsed: Bool = false {
        didSet {
            guard pinnedSide == .second, oldValue != isSecondCollapsed else { return }
            secondView.isHidden = isSecondCollapsed
            dividerView.isHidden = isSecondCollapsed
            needsLayout = true
            layoutSubtreeIfNeeded()
            onCollapseStateChanged?()
        }
    }

    var firstMinThickness: CGFloat = 200
    var firstMaxThickness: CGFloat = 440
    var secondMinThickness: CGFloat = 140
    var secondMaxThickness: CGFloat = 460
    var firstPreferredThickness: CGFloat = 244 {
        didSet { needsLayout = true }
    }
    var secondPreferredThickness: CGFloat = 210 {
        didSet { needsLayout = true }
    }

    var onCollapseStateChanged: (() -> Void)?
    private var dragStartThickness: CGFloat = 0

    var dividerThickness: CGFloat {
        isFloatingMode ? floatingSpacing : 1
    }

    var dividerColor: NSColor {
        isFloatingMode ? .clear : ZedTheme.border
    }

    init(axis: Axis, pinnedSide: PinnedSide? = nil, firstView: NSView, secondView: NSView) {
        self.axis = axis
        self.pinnedSide = pinnedSide ?? (axis == .horizontal ? .first : .second)
        self.firstView = firstView
        self.secondView = secondView
        self.dividerView = IslandDividerHandleView(isVerticalSplit: axis == .horizontal)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(firstView)
        addSubview(secondView)
        addSubview(dividerView)

        dividerView.onDragBegan = { [weak self] in
            guard let self else { return }
            switch self.axis {
            case .horizontal:
                self.dragStartThickness = self.pinnedSide == .first
                    ? self.firstView.frame.width
                    : self.secondView.frame.width
            case .vertical:
                self.dragStartThickness = self.secondView.frame.height
            }
        }
        dividerView.onDragDelta = { [weak self] delta in
            guard let self else { return }
            switch self.axis {
            case .horizontal:
                if self.pinnedSide == .first {
                    let maxAllowed = min(self.firstMaxThickness, max(self.firstMinThickness, self.bounds.width - self.dividerThickness - self.secondMinThickness))
                    let next = min(max(self.dragStartThickness + delta, self.firstMinThickness), maxAllowed)
                    self.firstPreferredThickness = round(next)
                } else {
                    let maxAllowed = min(self.secondMaxThickness, max(self.secondMinThickness, self.bounds.width - self.dividerThickness - self.firstMinThickness))
                    let next = min(max(self.dragStartThickness - delta, self.secondMinThickness), maxAllowed)
                    self.secondPreferredThickness = round(next)
                }
                self.layoutSubtreeIfNeeded()
            case .vertical:
                // Dragging divider UP (positive delta in non-flipped AppKit coords) increases bottom panel height.
                let maxAllowed = min(self.secondMaxThickness, max(self.secondMinThickness, self.bounds.height - self.dividerThickness - self.firstMinThickness))
                let next = min(max(self.dragStartThickness + delta, self.secondMinThickness), maxAllowed)
                self.secondPreferredThickness = round(next)
                self.layoutSubtreeIfNeeded()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        if pinnedSide == .second && isSecondMaximized && !isSecondCollapsed {
            firstView.isHidden = true
            dividerView.isHidden = true
            secondView.isHidden = false
            secondView.frame = bounds
            return
        }
        firstView.isHidden = (pinnedSide == .first && isFirstCollapsed)

        let gap = dividerThickness
        switch axis {
        case .horizontal:
            if pinnedSide == .first {
                if isFirstCollapsed {
                    firstView.isHidden = true
                    dividerView.isHidden = true
                    secondView.frame = bounds
                } else {
                    firstView.isHidden = false
                    dividerView.isHidden = false
                    let maxFirst = max(firstMinThickness, w - gap - secondMinThickness)
                    let clampedFirst = min(max(firstPreferredThickness, firstMinThickness), min(firstMaxThickness, maxFirst))
                    let firstW = min(clampedFirst, max(0, w - gap))
                    firstView.frame = NSRect(x: 0, y: 0, width: firstW, height: h)
                    dividerView.frame = NSRect(x: firstW, y: 0, width: gap, height: h)
                    secondView.frame = NSRect(x: firstW + gap, y: 0, width: max(0, w - firstW - gap), height: h)
                }
            } else {
                if isSecondCollapsed {
                    secondView.isHidden = true
                    dividerView.isHidden = true
                    firstView.frame = bounds
                } else {
                    secondView.isHidden = false
                    dividerView.isHidden = false
                    let maxSecond = max(secondMinThickness, w - gap - firstMinThickness)
                    let clampedSecond = min(max(secondPreferredThickness, secondMinThickness), min(secondMaxThickness, maxSecond))
                    let secondW = min(clampedSecond, max(0, w - gap))
                    let firstW = max(0, w - secondW - gap)
                    firstView.frame = NSRect(x: 0, y: 0, width: firstW, height: h)
                    dividerView.frame = NSRect(x: firstW, y: 0, width: gap, height: h)
                    secondView.frame = NSRect(x: firstW + gap, y: 0, width: secondW, height: h)
                }
            }
        case .vertical:
            if isSecondCollapsed {
                secondView.isHidden = true
                dividerView.isHidden = true
                firstView.frame = bounds
            } else {
                secondView.isHidden = false
                dividerView.isHidden = false
                let maxSecond = max(secondMinThickness, h - gap - firstMinThickness)
                let clampedSecond = min(max(secondPreferredThickness, secondMinThickness), min(secondMaxThickness, maxSecond))
                let secondH = min(clampedSecond, max(0, h - gap))
                // AppKit default non-flipped coordinates: y = 0 is bottom.
                secondView.frame = NSRect(x: 0, y: 0, width: w, height: secondH)
                dividerView.frame = NSRect(x: 0, y: secondH, width: w, height: gap)
                firstView.frame = NSRect(x: 0, y: secondH + gap, width: w, height: max(0, h - secondH - gap))
            }
        }
        dividerView.updateTrackingAreas()
        window?.invalidateCursorRects(for: dividerView)
    }

    func refreshDividerAppearance() {
        dividerView.updateDividerColor()
    }
}

// MARK: - Preference Keys for Dynamic Header Measurement

private struct LeftControlsWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct RightControlsWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct CapsuleMidXKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

// MARK: - Floating Top Header Bar (Traffic Lights + Dynamic Capsule + Floating Actions)

struct FloatingTopHeaderBarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var taskRunner: TaskRunnerState
    @ObservedObject private var navHistory: NavigationHistory
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var aiSettings = AIAssistantSettings.shared
    @ObservedObject var chromeState: FloatingChromeState
    let isCompact: Bool
    let isFullScreen: Bool
    let headerHeight: CGFloat
    let horizontalPadding: CGFloat
    let controlsOffsetY: CGFloat

    @State private var isTaskMenuHovered = false
    @State private var measuredLeftWidth: CGFloat = 156
    @State private var measuredRightWidth: CGFloat = 296

    init(
        workspace: WorkspaceState,
        chromeState: FloatingChromeState,
        isCompact: Bool,
        isFullScreen: Bool,
        headerHeight: CGFloat,
        horizontalPadding: CGFloat,
        controlsOffsetY: CGFloat
    ) {
        self.workspace = workspace
        self.chromeState = chromeState
        self.taskRunner = workspace.taskRunner
        self.navHistory = workspace.navigationHistory
        self.isCompact = isCompact
        self.isFullScreen = isFullScreen
        self.headerHeight = headerHeight
        self.horizontalPadding = horizontalPadding
        self.controlsOffsetY = controlsOffsetY
    }

    private var shouldShowWorktreeSelector: Bool {
        workspace.gitWorktrees.count > 1 || workspace.activeOverlay == .worktreeSwitcher
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let _ = themeManager.windowLayoutStyle
        GeometryReader { geo in
            let sideClearance = max(measuredLeftWidth, measuredRightWidth) + horizontalPadding + 12
            let canCenterSymmetrically = !isCompact && geo.size.width >= sideClearance * 2 + 280
            ZStack {
                Color.clear
                TitlebarWindowDragArea()

                if canCenterSymmetrically {
                    HStack(spacing: 8) {
                        leftControls
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(key: LeftControlsWidthKey.self, value: proxy.size.width)
                                }
                            )
                        Spacer(minLength: 8)
                        rightControls
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(key: RightControlsWidthKey.self, value: proxy.size.width)
                                }
                            )
                    }
                    .padding(.horizontal, horizontalPadding)
                    .offset(y: controlsOffsetY)

                    dynamicCapsule
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: CapsuleMidXKey.self,
                                    value: proxy.frame(in: .named("FloatingHeaderSpace")).midX
                                )
                            }
                        )
                        .padding(.horizontal, sideClearance)
                        .offset(y: controlsOffsetY)
                } else {
                    HStack(spacing: 8) {
                        leftControls
                            .layoutPriority(1)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(key: LeftControlsWidthKey.self, value: proxy.size.width)
                                }
                            )
                        Spacer(minLength: 4)
                        dynamicCapsule
                            .layoutPriority(0)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: CapsuleMidXKey.self,
                                        value: proxy.frame(in: .named("FloatingHeaderSpace")).midX
                                    )
                                }
                            )
                        Spacer(minLength: 4)
                        rightControls
                            .layoutPriority(1)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(key: RightControlsWidthKey.self, value: proxy.size.width)
                                }
                            )
                    }
                    .padding(.horizontal, horizontalPadding)
                    .offset(y: controlsOffsetY)
                }
            }
            .coordinateSpace(name: "FloatingHeaderSpace")
            .frame(width: geo.size.width, height: headerHeight)
            .onPreferenceChange(LeftControlsWidthKey.self) { value in
                if value > 0, abs(value - measuredLeftWidth) > 0.5 {
                    measuredLeftWidth = value
                }
            }
            .onPreferenceChange(RightControlsWidthKey.self) { value in
                if value > 0, abs(value - measuredRightWidth) > 0.5 {
                    measuredRightWidth = value
                }
            }
            .onPreferenceChange(CapsuleMidXKey.self) { midX in
                guard midX > 0 else { return }
                if let current = chromeState.capsuleMidX, abs(current - midX) <= 0.5 {
                    return
                }
                DispatchQueue.main.async {
                    chromeState.capsuleMidX = midX
                }
            }
        }
        .frame(height: headerHeight)
        .ignoresSafeArea()
    }

    private var headerFontSize: CGFloat { themeManager.uiHeaderFontSize }
    private var headerIconSize: CGFloat { ThemeManager.iconSize(forFontSize: headerFontSize, ratio: 1.08, minimum: 13) }
    private var standaloneIconSize: CGFloat { ThemeManager.iconSize(forFontSize: headerFontSize, ratio: 1.15, minimum: 14) }
    private var headerChevronSize: CGFloat { ThemeManager.iconSize(forFontSize: headerFontSize, ratio: 0.85, minimum: 10) }
    private var headerCapsuleHeight: CGFloat { isCompact ? 28 : 30 }

    private var leftControls: some View {
        HStack(spacing: 5) {
            if !isFullScreen {
                // Reserve space for native macOS traffic lights sitting directly on the glass backdrop
                Color.clear
                    .frame(width: max(66, 78 - horizontalPadding), height: 1)
            }

            FloatingCapsuleIconButton(
                icon: "sidebar.left",
                iconSize: standaloneIconSize,
                size: headerCapsuleHeight,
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
                        iconSize: headerIconSize,
                        size: 28,
                        isDisabled: !navHistory.canGoBack,
                        showSurface: false,
                        helpText: L10n("menu.go.back") + " (⌃-)"
                    ) {
                        workspace.navigateBack()
                    }
                    FloatingCapsuleIconButton(
                        icon: "chevron.right",
                        iconSize: headerIconSize,
                        size: 28,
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
        let metaFont = themeManager.uiMetaFontSize
        let diagIconSize = ThemeManager.iconSize(forFontSize: metaFont, ratio: 1.12, minimum: 12)
        return HStack(spacing: 6) {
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
                HStack(spacing: 5.5) {
                    Image(systemName: workspace.hasWorkspaceOpen ? "folder.fill" : "folder.badge.plus")
                        .font(.system(size: headerIconSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    Text(workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("menu.file.openFolder"))
                        .font(themeManager.uiSwiftUIFont(size: headerFontSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            // Contextual Git Info
            if workspace.hasWorkspaceOpen && workspace.isGitRepository {
                Text("/")
                    .font(.system(size: headerFontSize))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.65))

                if shouldShowWorktreeSelector && !isCompact {
                    DynamicCapsuleSegmentButton(
                        isActive: workspace.activeOverlay == .worktreeSwitcher,
                        helpText: L10n("header.worktree.help")
                    ) {
                        workspace.toggleOverlay(.worktreeSwitcher)
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "arrow.up.right.and.arrow.down.left")
                                .font(.system(size: max(12, headerIconSize - 1), weight: .medium))
                            Text(workspace.currentWorktreeName)
                                .font(themeManager.uiSwiftUIFont(size: headerFontSize - 0.5, weight: .medium))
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
                    HStack(spacing: 4.5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: headerIconSize, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.function).opacity(0.95))
                        Text(workspace.gitBranch)
                            .font(themeManager.uiSwiftUIFont(size: headerFontSize - 0.5, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText).opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if workspace.gitAheadCount > 0 || workspace.gitBehindCount > 0 {
                    Button {
                        workspace.ensureGitPanelVisible()
                    } label: {
                        HStack(spacing: 3) {
                            if workspace.gitAheadCount > 0 {
                                Text("↑\(workspace.gitAheadCount)")
                            }
                            if workspace.gitBehindCount > 0 {
                                Text("↓\(workspace.gitBehindCount)")
                            }
                        }
                        .font(.system(size: max(10.5, metaFont - 0.5), weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(nsColor: IslandGlassPalette.accentSoftFill)))
                    }
                    .buttonStyle(.plain)
                    .help({
                        if let target = workspace.gitPushTarget?.displayTarget {
                            return "\(workspace.gitBranch) → \(target) — \(L10n("floating.aheadBehindHelp"))"
                        }
                        return L10n("floating.aheadBehindHelp")
                    }())
                }
            }

            // Collapsed-sidebar diagnostics indicator
            if !workspace.isSidebarVisible && (workspace.totalErrorCount > 0 || workspace.totalWarningCount > 0) {
                Button {
                    workspace.showBottomPanel(.problems)
                } label: {
                    HStack(spacing: 4.5) {
                        if workspace.totalErrorCount > 0 {
                            HStack(spacing: 2.5) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: diagIconSize))
                                Text("\(workspace.totalErrorCount)")
                            }
                            .foregroundColor(Color(nsColor: NSColor(hex: 0xE06C75)))
                        }
                        if workspace.totalWarningCount > 0 {
                            HStack(spacing: 2.5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: diagIconSize))
                                Text("\(workspace.totalWarningCount)")
                            }
                            .foregroundColor(Color(nsColor: NSColor(hex: 0xE5C07B)))
                        }
                    }
                    .font(.system(size: max(10.5, metaFont - 0.5), weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color(nsColor: IslandGlassPalette.softPillFill)))
                }
                .buttonStyle(.plain)
                .help(L10n("statusbar.problemsHelp"))
            }

            Rectangle()
                .fill(Color(nsColor: IslandGlassPalette.rimStroke))
                .frame(width: 1, height: 14)
                .padding(.horizontal, 2)

            // Quick Open (⌘P)
            DynamicCapsuleSegmentButton(
                isActive: workspace.activeOverlay == .quickOpen,
                helpText: L10n("header.quickOpen.help")
            ) {
                workspace.toggleOverlay(.quickOpen)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: headerIconSize, weight: .medium))
                    .foregroundColor(Color(nsColor: workspace.activeOverlay == .quickOpen ? ZedTheme.function : ZedTheme.secondaryText))
            }

            // Command Palette (actual shortcut: ⌘⇧P)
            Button {
                workspace.toggleOverlay(.commandPalette)
            } label: {
                Text("⌘⇧P")
                    .font(.system(size: max(10.5, metaFont - 0.5), weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: workspace.activeOverlay == .commandPalette ? ZedTheme.function : ZedTheme.secondaryText))
                    .padding(.horizontal, 7)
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
        .padding(.horizontal, 9)
        .frame(height: headerCapsuleHeight)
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
            color: Color(nsColor: IslandGlassPalette.shadowColor).opacity(0.6),
            radius: 5,
            y: 1.5
        )
    }

    private var rightControls: some View {
        HStack(spacing: 5) {
            if workspace.hasWorkspaceOpen, !taskRunner.detectedTasks.isEmpty, !isCompact {
                HStack(spacing: 1) {
                    Menu {
                        HeaderTaskMenuContent(
                            detectedTasks: taskRunner.detectedTasks,
                            selectedTaskID: taskRunner.selectedTask?.id,
                            onRunTask: { workspace.runTask($0) }
                        )
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: headerChevronSize, weight: .bold))
                            .foregroundColor(Color(nsColor: isTaskMenuHovered ? ZedTheme.primaryText : ZedTheme.secondaryText))
                            .frame(width: 20, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { isTaskMenuHovered = $0 }
                    .help(L10n("runner.selectTaskHelp"))

                    if taskRunner.isRunning {
                        FloatingCapsuleIconButton(
                            icon: "stop.fill",
                            iconSize: headerIconSize - 1,
                            size: 26,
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
                            iconSize: headerIconSize - 1,
                            size: 26,
                            showSurface: false,
                            helpText: L10n("runner.runHelp")
                        ) {
                            workspace.runDefaultRunTask()
                        }
                    }

                    if taskRunner.detectedTasks.contains(where: { $0.kind == .test }) {
                        FloatingCapsuleIconButton(
                            icon: "checkmark.diamond",
                            iconSize: headerIconSize,
                            size: 26,
                            showSurface: false,
                            helpText: L10n("runner.testHelp")
                        ) {
                            workspace.runDefaultTestTask()
                        }
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: headerCapsuleHeight)
                .background(Capsule().fill(Color(nsColor: IslandGlassPalette.capsuleFill)))
                .overlay(Capsule().stroke(Color(nsColor: IslandGlassPalette.rimStroke), lineWidth: 1))
            }

            // Terminal Capsule Button
            FloatingActionCapsuleButton(
                icon: "terminal",
                title: isCompact ? nil : L10n("floating.terminal"),
                fontSize: headerFontSize,
                height: headerCapsuleHeight,
                isActive: workspace.isTerminalVisible,
                activeColor: ZedTheme.function,
                helpText: L10n("header.terminal.help")
            ) {
                workspace.onToggleTerminalAction?()
            }

            if aiSettings.chatEnabled {
                FloatingCapsuleIconButton(
                    icon: "sparkles",
                    iconSize: standaloneIconSize,
                    size: headerCapsuleHeight,
                    isActive: workspace.isAISidebarVisible,
                    accentColor: workspace.isAISidebarVisible ? ZedTheme.function : nil,
                    helpText: L10n("statusbar.dock.aiHelp")
                ) {
                    workspace.toggleAISidebar()
                }
            }

            // Settings Button
            FloatingCapsuleIconButton(
                icon: "gearshape",
                iconSize: standaloneIconSize,
                size: headerCapsuleHeight,
                isActive: workspace.activeOverlay == .settings,
                accentColor: workspace.activeOverlay == .settings ? ZedTheme.function : nil,
                helpText: L10n("header.settings.help")
            ) {
                workspace.toggleOverlay(.settings)
            }

            TopBarUpdateButton(
                style: .floatingIslands(height: headerCapsuleHeight, fontSize: headerFontSize)
            )
        }
    }
}

private struct FloatingActionCapsuleButton: View {
    let icon: String
    let title: String?
    var fontSize: CGFloat = 12.5
    var height: CGFloat = 30
    var isActive: Bool = false
    var activeColor: NSColor? = nil
    let helpText: String
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let iconSize = ThemeManager.iconSize(forFontSize: fontSize, ratio: 1.08, minimum: 13)
        let iconColor: NSColor = isActive
            ? (activeColor ?? ZedTheme.primaryText)
            : (isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText)
        let labelColor: NSColor = isActive || isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText
        let bg: NSColor = isActive
            ? IslandGlassPalette.activeCapsuleFill
            : (isHovered ? (IslandGlassPalette.capsuleFill.blended(withFraction: 0.14, of: ZedTheme.primaryText)?.withAlphaComponent(ZedTheme.isDark ? 0.84 : 0.90) ?? IslandGlassPalette.capsuleFill) : IslandGlassPalette.capsuleFill)
        let stroke: NSColor = isActive
            ? (activeColor ?? ZedTheme.cursor).withAlphaComponent(0.55)
            : IslandGlassPalette.rimStroke

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundColor(Color(nsColor: iconColor))
                if let title {
                    Text(title)
                        .font(themeManager.uiSwiftUIFont(size: fontSize - 0.5, weight: .medium))
                        .foregroundColor(Color(nsColor: labelColor))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, title == nil ? 8 : 10.5)
            .frame(height: height)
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
    var iconSize: CGFloat = 13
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
            if isDisabled { return ZedTheme.mutedText.withAlphaComponent(0.55) }
            if isActive { return accentColor ?? ZedTheme.primaryText }
            if isHovered { return ZedTheme.primaryText }
            return ZedTheme.secondaryText
        }()
        let bg: NSColor = {
            if isDisabled { return showSurface ? IslandGlassPalette.capsuleFill.withAlphaComponent(0.6) : .clear }
            if isActive { return IslandGlassPalette.activeCapsuleFill }
            if isHovered { return showSurface ? ((ZedTheme.isDark ? ZedTheme.activeTabBackground : ZedTheme.background).blended(withFraction: 0.14, of: ZedTheme.primaryText)?.withAlphaComponent(ZedTheme.isDark ? 0.84 : 0.90) ?? IslandGlassPalette.capsuleFill) : IslandGlassPalette.softPillHoverFill }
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
                            ? (isActive ? (accentColor ?? ZedTheme.cursor).withAlphaComponent(0.55) : IslandGlassPalette.rimStroke)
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

struct CompactSidebarHeaderView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared

    private var shouldShowWorktreeSelector: Bool {
        workspace.gitWorktrees.count > 1 || workspace.activeOverlay == .worktreeSwitcher
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let headerIcon = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 13)
        VStack(spacing: 0) {
            // Row 1: Traffic lights safe space + sidebar toggle + Files/Git/Search switchers
            ZStack {
                Color(nsColor: ZedTheme.tabBarBackground)
                TitlebarWindowDragArea()

                HStack(spacing: 2) {
                    if !workspace.isWindowFullScreen {
                        Color.clear
                            .frame(width: 72, height: 1)
                    } else {
                        Spacer().frame(width: 6)
                    }

                    ChromeGhostIconButton(
                        icon: "sidebar.left",
                        iconSize: headerIcon,
                        isActive: workspace.isSidebarVisible,
                        helpText: L10n("header.sidebar.help")
                    ) {
                        workspace.onToggleSidebarAction?()
                    }

                    Spacer(minLength: 2)

                    compactModeButton(
                        mode: .explorer,
                        icon: "folder",
                        helpText: L10n("statusbar.dock.explorerHelp"),
                        showBadge: false
                    )
                    compactModeButton(
                        mode: .git,
                        icon: "arrow.triangle.branch",
                        helpText: L10n("statusbar.dock.gitHelp"),
                        showBadge: !workspace.gitChanges.isEmpty
                    )
                    compactModeButton(
                        mode: .search,
                        icon: "magnifyingglass",
                        helpText: L10n("statusbar.dock.searchHelp"),
                        showBadge: false
                    )
                }
                .padding(.trailing, 6)
            }
            .frame(height: 32)
            .overlay(alignment: .bottom) {
                ChromeHairline(opacity: 0.45)
            }

            // Row 2: Project switcher (+ subtle worktree switcher when multiple worktrees exist)
            HStack(spacing: 4) {
                Button {
                    if workspace.hasWorkspaceOpen {
                        workspace.toggleOverlay(.projectSwitcher)
                    } else {
                        workspace.openFolderPanel()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: workspace.hasWorkspaceOpen ? "folder.fill" : "folder.badge.plus")
                            .font(.system(size: max(11, headerIcon - 1), weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.function))
                        Text(workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("menu.file.openFolder"))
                            .font(themeManager.uiSwiftUIFont(size: themeManager.uiCompactFontSize, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(workspace.hasWorkspaceOpen ? L10n("header.project.help") : L10n("menu.file.openFolder"))

                Spacer(minLength: 2)

                if workspace.hasWorkspaceOpen && workspace.isGitRepository && shouldShowWorktreeSelector {
                    Button {
                        workspace.toggleOverlay(.worktreeSwitcher)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.and.arrow.down.left")
                                .font(.system(size: 9.5, weight: .medium))
                            Text(workspace.currentWorktreeName)
                                .font(themeManager.uiSwiftUIFont(size: max(10, themeManager.uiMetaFontSize), weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundColor(Color(nsColor: workspace.activeOverlay == .worktreeSwitcher ? ZedTheme.function : ZedTheme.mutedText))
                        .frame(maxWidth: 88, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .help(L10n("header.worktree.help"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .overlay(alignment: .bottom) {
                ChromeHairline(opacity: 0.45)
            }
        }
    }

    private func compactModeButton(
        mode: SidebarMode,
        icon: String,
        helpText: String,
        showBadge: Bool
    ) -> some View {
        let isActive = workspace.sidebarMode == mode
        let iconSize = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.05, minimum: 12)
        return Button {
            workspace.sidebarMode = mode
            if mode == .git {
                workspace.refreshGitMetadata()
            } else if mode == .search {
                workspace.searchFocusNonce &+= 1
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: isActive ? .semibold : .regular))
                    .foregroundColor(Color(nsColor: isActive ? ZedTheme.function : ZedTheme.secondaryText))
                    .frame(width: 24, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isActive ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.65) : Color.clear)
                    )
                    .contentShape(Rectangle())
                if showBadge {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.function))
                        .frame(width: 4.5, height: 4.5)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}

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
        let segFont = themeManager.uiCompactFontSize
        let segIcon = ThemeManager.iconSize(forFontSize: segFont, ratio: 1.08, minimum: 12)
        return Button {
            workspace.sidebarMode = mode
            if mode == .git {
                workspace.refreshGitMetadata()
            } else if mode == .search {
                workspace.searchFocusNonce &+= 1
            }
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: segIcon, weight: .medium))
                Text(title)
                    .font(themeManager.uiSwiftUIFont(size: segFont, weight: isActive ? .semibold : .medium))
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
                let metaFont = themeManager.uiMetaFontSize
                let metaIcon = ThemeManager.iconSize(forFontSize: metaFont, ratio: 1.08, minimum: 12)
                HStack(spacing: 6) {
                    HStack(spacing: 2.5) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: metaIcon))
                            .foregroundColor(Color(nsColor: hasErrors ? NSColor(hex: 0xE06C75) : ZedTheme.mutedText))
                        Text("\(workspace.totalErrorCount)")
                            .font(.system(size: metaFont, design: .monospaced))
                            .foregroundColor(Color(nsColor: hasErrors ? ZedTheme.primaryText : ZedTheme.mutedText))
                    }
                    HStack(spacing: 2.5) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: metaIcon))
                            .foregroundColor(Color(nsColor: hasWarnings ? NSColor(hex: 0xE5C07B) : ZedTheme.mutedText))
                        Text("\(workspace.totalWarningCount)")
                            .font(.system(size: metaFont, design: .monospaced))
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
            if tab.isMarkdownPreview || tab.isPinnedSearchResult {
                Text(L10n(tab.isPinnedSearchResult ? "search.pinned.readOnlyBadge" : "editor.markdown.previewReadOnly"))
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color(nsColor: IslandGlassPalette.softPillFill)))
            } else {
                HStack(spacing: 4) {
                    if tab.isReadOnlyOnDisk {
                        Image(systemName: "lock.fill")
                            .help(L10n("statusbar.readOnly"))
                            .accessibilityLabel(Text(L10n("statusbar.readOnly")))
                    }
                    if tab.isLargeFileMode {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.0, minimum: 11)))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                            .help(L10n("statusbar.largeFileMode.help"))
                    }

                    let effectiveWrap = workspace.effectiveWordWrap
                    let wrapLocked = workspace.hasWorkspaceOpen && workspace.projectSettings.wordWrap != nil
                    if !effectiveWrap && editorStatus.isHorizontallyScrolled {
                        Button {
                            workspace.scrollFocusedEditorToLineStart()
                        } label: {
                            Image(systemName: "arrow.left.to.line")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.function))
                        }
                        .buttonStyle(.plain)
                        .help(L10n("editor.scrollToLineStart.help"))
                    }
                    Button {
                        if !wrapLocked {
                            themeManager.editing.wrap.toggle()
                        }
                    } label: {
                        Image(systemName: "text.word.spacing")
                            .font(.system(size: 10.5, weight: effectiveWrap ? .semibold : .regular))
                            .foregroundColor(Color(nsColor: effectiveWrap ? ZedTheme.function : (wrapLocked ? ZedTheme.mutedText : ZedTheme.secondaryText)))
                    }
                    .buttonStyle(.plain)
                    .help(wrapLocked
                        ? L10n("statusbar.wrap.lockedHelp")
                        : L10n(effectiveWrap ? "statusbar.wrap.onHelp" : "statusbar.wrap.offHelp"))

                    Button {
                        workspace.presentGoToLine()
                    } label: {
                        Text(editorStatus.selectedUnits > 0
                            ? L10n("statusbar.selection", editorStatus.selectedUnits, editorStatus.selectedLines)
                            : L10n("statusbar.cursorFormat", editorStatus.cursorLine, editorStatus.cursorColumn))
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

                        Button {
                            if !wrapLocked {
                                themeManager.editing.wrap.toggle()
                            }
                        } label: {
                            HStack {
                                Text(L10n("editing.wrap"))
                                if effectiveWrap {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .disabled(wrapLocked)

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
