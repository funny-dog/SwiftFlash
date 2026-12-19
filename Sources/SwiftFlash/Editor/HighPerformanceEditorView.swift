import AppKit
@preconcurrency import CodeEditTextView
import Combine
import SwiftUI

private final class EditorResourceBag: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?

    func addObserver(_ token: NSObjectProtocol) {
        lock.lock()
        observers.append(token)
        lock.unlock()
    }

    func setKeyMonitor(_ monitor: Any?) {
        lock.lock()
        let previous = keyMonitor
        keyMonitor = monitor
        lock.unlock()
        if let previous {
            NSEvent.removeMonitor(previous)
        }
    }

    func teardown() {
        if Thread.isMainThread {
            teardownOnMain()
        } else {
            DispatchQueue.main.async { [self] in
                teardownOnMain()
            }
        }
    }

    private func teardownOnMain() {
        lock.lock()
        let currentObservers = observers
        let currentMonitor = keyMonitor
        observers.removeAll()
        keyMonitor = nil
        lock.unlock()

        if let currentMonitor {
            NSEvent.removeMonitor(currentMonitor)
        }
        for obs in currentObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

// MARK: - LSP Hover Popup State & View

@MainActor
final class HoverPopupState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var markdownText: String = ""

    func show(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismiss()
            return
        }
        markdownText = trimmed
        isVisible = true
    }

    func dismiss() {
        isVisible = false
        markdownText = ""
    }
}

struct HoverPopupView: View {
    @ObservedObject var state: HoverPopupState
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        ScrollView {
            Text(renderedHoverText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(maxWidth: 460, maxHeight: 220)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
        .shadow(color: .black.opacity(ZedTheme.isDark ? 0.48 : 0.2), radius: 14, y: 6)
    }

    private var renderedHoverText: String {
        // Strip markdown fenced code markers cleanly so hover reads crisply in monospace.
        state.markdownText
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Bracket Matching, Code Folding & Invisible Characters Primitives

enum BracketMatcher {
    private static let openToClose: [unichar: unichar] = [
        0x0028: 0x0029, // ( )
        0x005B: 0x005D, // [ ]
        0x007B: 0x007D  // { }
    ]
    private static let closeToOpen: [unichar: unichar] = [
        0x0029: 0x0028,
        0x005D: 0x005B,
        0x007D: 0x007B
    ]

    /// Finds the matching bracket pair adjacent to `cursorOffset`, skipping string literals and comments.
    static func matchingPair(in text: NSString, cursorOffset: Int) -> (NSRange, NSRange)? {
        let len = text.length
        guard len >= 2 else { return nil }

        let candidates: [Int] = [cursorOffset - 1, cursorOffset].filter { $0 >= 0 && $0 < len }
        var targetPos: Int?
        var targetChar: unichar = 0
        for pos in candidates {
            let ch = text.character(at: pos)
            if openToClose[ch] != nil || closeToOpen[ch] != nil {
                targetPos = pos
                targetChar = ch
                break
            }
        }
        guard let anchorPos = targetPos else { return nil }

        // Single forward lexical scan over a bounded window handles strings, `//` line comments,
        // and `/* ... */` block comments accurately in both forward and backward matching directions.
        let windowStart = max(0, anchorPos - 120_000)
        let windowEnd = min(len, anchorPos + 120_000)

        var stack: [(char: unichar, pos: Int)] = []
        var i = windowStart
        var inString: unichar = 0
        var inLineComment = false
        var inBlockComment = false
        var anchorWasInsideCode = false

        while i < windowEnd {
            let c = text.character(at: i)
            if c == 0x000A {
                inLineComment = false
                if inString != 0 { inString = 0 }
                i += 1
                continue
            }
            if inLineComment {
                i += 1
                continue
            }
            if inBlockComment {
                if c == 0x002A && i + 1 < windowEnd && text.character(at: i + 1) == 0x002F {
                    inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if inString != 0 {
                if c == 0x005C {
                    i += 2
                    continue
                }
                if c == inString {
                    inString = 0
                }
                i += 1
                continue
            }

            if c == 0x002F && i + 1 < windowEnd {
                let next = text.character(at: i + 1)
                if next == 0x002F {
                    inLineComment = true
                    i += 2
                    continue
                } else if next == 0x002A {
                    inBlockComment = true
                    i += 2
                    continue
                }
            }
            if c == 0x0022 || c == 0x0027 {
                inString = c
                i += 1
                continue
            }

            if openToClose[c] != nil {
                if i == anchorPos { anchorWasInsideCode = true }
                stack.append((c, i))
            } else if let expectedOpen = closeToOpen[c] {
                if i == anchorPos { anchorWasInsideCode = true }
                // Pop matching opener
                var matchedOpenPos: Int?
                while let top = stack.popLast() {
                    if top.char == expectedOpen {
                        matchedOpenPos = top.pos
                        break
                    }
                }
                if let openPos = matchedOpenPos {
                    if openPos == anchorPos || i == anchorPos {
                        return (NSRange(location: openPos, length: 1), NSRange(location: i, length: 1))
                    }
                } else if i == anchorPos {
                    return nil
                }
            }
            i += 1
        }
        _ = (targetChar, anchorWasInsideCode)
        return nil
    }
}

enum CodeFoldEngine {
    struct FoldRange: Equatable, Sendable {
        let startLine: Int
        let endLine: Int
        let foldCharacterRange: NSRange
    }

    /// Computes multi-line brace-delimited foldable regions in O(N) while skipping strings and comments.
    static func computeFoldableRanges(in text: NSString, maxLength: Int = 500_000) -> [FoldRange] {
        let len = min(text.length, maxLength)
        guard len > 2 else { return [] }

        var stack: [(line: Int, offset: Int)] = []
        var results: [FoldRange] = []
        var line = 0
        var i = 0
        var inString: unichar = 0
        var inLineComment = false
        var inBlockComment = false

        while i < len {
            let c = text.character(at: i)
            if c == 0x000A {
                line += 1
                inLineComment = false
                if inString != 0 { inString = 0 }
                i += 1
                continue
            }
            if inLineComment {
                i += 1
                continue
            }
            if inBlockComment {
                if c == 0x002A && i + 1 < len && text.character(at: i + 1) == 0x002F {
                    inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if inString != 0 {
                if c == 0x005C {
                    i += 2
                    continue
                }
                if c == inString {
                    inString = 0
                }
                i += 1
                continue
            }

            if c == 0x002F && i + 1 < len {
                let next = text.character(at: i + 1)
                if next == 0x002F {
                    inLineComment = true
                    i += 2
                    continue
                } else if next == 0x002A {
                    inBlockComment = true
                    i += 2
                    continue
                }
            }
            if c == 0x0022 || c == 0x0027 {
                inString = c
                i += 1
                continue
            }

            if c == 0x007B { // '{'
                stack.append((line, i))
            } else if c == 0x007D, let open = stack.popLast() { // '}'
                if line > open.line && i > open.offset + 1 {
                    results.append(
                        FoldRange(
                            startLine: open.line,
                            endLine: line,
                            foldCharacterRange: NSRange(location: open.offset + 1, length: i - open.offset - 1)
                        )
                    )
                }
            }
            i += 1
        }
        return results.sorted { $0.startLine < $1.startLine }
    }
}

@MainActor
final class FlashInvisibleCharactersDelegate: @preconcurrency InvisibleCharactersDelegate {
    var isEnabled: Bool = false {
        didSet {
            if oldValue != isEnabled {
                needsCacheClear = true
            }
        }
    }
    private var needsCacheClear = false

    let triggerCharacters: Set<UInt16> = [0x0020, 0x0009, 0x000A, 0x000D]

    func markNeedsRefresh() {
        needsCacheClear = true
    }

    func invisibleStyleShouldClearCache() -> Bool {
        if needsCacheClear {
            needsCacheClear = false
            return true
        }
        return false
    }

    func invisibleStyle(for character: UInt16, at range: NSRange, lineRange: NSRange) -> InvisibleCharacterStyle? {
        guard isEnabled else { return nil }
        let color = ZedTheme.comment.withAlphaComponent(0.55)
        let font = ThemeManager.shared.editorFont
        switch character {
        case 0x0020: // Space
            return .replace(replacementCharacter: "·", color: color, font: font)
        case 0x0009: // Tab
            return .replace(replacementCharacter: "→", color: color, font: font)
        case 0x000A: // LF
            return .replace(replacementCharacter: "¬", color: color, font: font)
        default:
            return nil
        }
    }
}

final class FoldPlaceholderAttachment: TextAttachment {
    let startLine: Int
    var width: CGFloat { 28 }
    var isSelected: Bool = false

    init(startLine: Int) {
        self.startLine = startLine
    }

    func draw(in context: CGContext, rect: NSRect) {
        context.saveGState()
        let pillRect = rect.insetBy(dx: 2, dy: max(1, rect.height * 0.14))
        let radius = min(4.0, pillRect.height / 2.0)
        let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        let fillColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.28)
            : NSColor.secondaryLabelColor.withAlphaComponent(0.16)
        let strokeColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.8)
            : NSColor.secondaryLabelColor.withAlphaComponent(0.45)

        context.setFillColor(fillColor.cgColor)
        context.addPath(path)
        context.fillPath()

        context.setStrokeColor(strokeColor.cgColor)
        context.setLineWidth(0.75)
        context.addPath(path)
        context.strokePath()

        // Draw three crisp ellipsis dots centered in the pill
        let dotR: CGFloat = 1.25
        let cy = pillRect.midY
        let cx = pillRect.midX
        context.setFillColor(NSColor.labelColor.withAlphaComponent(0.75).cgColor)
        for dx in [-4.5, 0.0, 4.5] as [CGFloat] {
            let dotRect = CGRect(x: cx + dx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)
            context.fillEllipse(in: dotRect)
        }
        context.restoreGState()
    }

    func attachmentAction() -> TextAttachmentAction {
        .discard
    }
}

// MARK: - Container View (Gutter + ScrollView + FlashTextView + Incremental Async Highlighter)

@MainActor
final class HighPerformanceEditorContainerView: NSView, TextViewDelegate, TextAttachmentManagerDelegate {
    let pane: EditorPane
    let gutterView = EditorGutterView()
    let scrollView = NSScrollView()
    let textView: FlashTextView

    weak var workspace: WorkspaceState?

    private let guides = IndentGuideView()
    private var currentTabID: UUID?
    private var currentTabURL: URL?
    private var currentReloadRevision: Int = 0
    private var currentLanguage: CodeLanguage = .swift
    private var isProgrammaticUpdate = false
    private var highlightRevision: Int = 0
    private var needsHighlightAfterIME = false
    private var highlightTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    private var completionRevision: Int = 0
    private var hoverRevision: Int = 0
    private var lastHoverOffset: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var pendingCompletionInsertedString: String?
    private var gutterWidthConstraint: NSLayoutConstraint?
    private let resourceBag = EditorResourceBag()
    private var themeCancellables: Set<AnyCancellable> = []
    private var tabUndoManagers: [UUID: CEUndoManager] = [:]
    private var undoRevisions: [UUID: Int] = [:]
    private let invisibleCharactersDelegate = FlashInvisibleCharactersDelegate()
    private var foldableRanges: [CodeFoldEngine.FoldRange] = []
    private var foldComputeTask: Task<Void, Never>?
    private var detectedSwiftTests: [SwiftTestTargetDescriptor] = []
    private var gitDiffHunks: [GitDiffHunk] = []
    private var gitDiffTask: Task<Void, Never>?
    private var pendingIncrementalChange: LSPContentChangeEvent?
    private var activeCodeActionMenuTargets: [CodeActionMenuTarget] = []
    private var highlightedRanges = IndexSet()
    private var lexicalCheckpoints = LexicalCheckpointTable()
    private var isLargeFileMode: Bool = false
    private var semanticTokensTask: Task<Void, Never>?
    /// Exposed counter for unit tests verifying 0 storage writes when scrolling over already-highlighted lines.
    private(set) var viewportHighlightApplyCount: Int = 0

    let completionState = CompletionState()
    private var completionHostingView: NSHostingView<CompletionPopupView>?

    let hoverState = HoverPopupState()
    private var hoverHostingView: NSHostingView<HoverPopupView>?

    private var editorFont: NSFont {
        ThemeManager.shared.editorFont
    }

    init(workspace: WorkspaceState, pane: EditorPane = .primary) {
        self.workspace = workspace
        self.pane = pane
        let initialFont = ThemeManager.shared.editorFont
        let initialLineHeight = ThemeManager.shared.lineHeightMultiplier
        self.textView = FlashTextView(
            string: "",
            font: initialFont,
            textColor: ZedTheme.plainText,
            lineHeightMultiplier: initialLineHeight,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        super.init(frame: .zero)
        self.textView.delegate = self
        self.textView.layoutManager.attachments.delegate = self
        self.invisibleCharactersDelegate.isEnabled = ThemeManager.shared.showInvisibleCharacters
        self.textView.layoutManager.invisibleCharacterDelegate = self.invisibleCharactersDelegate
        self.gutterView.updateFontSize(ThemeManager.shared.editorFontSize)
        self.gutterView.onToggleFoldLine = { [weak self] lineIndex in
            self?.toggleFold(atLine: lineIndex)
        }
        self.gutterView.onRunTestAtLine = { [weak self] lineIndex in
            self?.runSwiftTest(atLine: lineIndex)
        }
        self.gutterView.onClickGitDiffLine = { [weak self] lineIndex, pointInGutter in
            self?.presentGitHunkMenu(forLine: lineIndex, atPointInGutter: pointInGutter)
        }
        setupUI()
        setupObservers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        highlightTask?.cancel()
        completionTask?.cancel()
        hoverTask?.cancel()
        foldComputeTask?.cancel()
        gitDiffTask?.cancel()
        semanticTokensTask?.cancel()
        resourceBag.teardown()
    }

    func teardown() {
        highlightTask?.cancel()
        completionTask?.cancel()
        hoverTask?.cancel()
        foldComputeTask?.cancel()
        gitDiffTask?.cancel()
        semanticTokensTask?.cancel()
        resourceBag.teardown()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard workspace?.activeOverlay == OverlayPanelMode.none,
              !completionState.isVisible else {
            return
        }
        let ptInContainer = convert(event.locationInWindow, from: nil)
        if let hoverView = hoverHostingView, !hoverView.isHidden, hoverView.frame.contains(ptInContainer) {
            return
        }
        let pt = textView.convert(event.locationInWindow, from: nil)
        guard textView.bounds.contains(pt),
              let offset = textView.layoutManager.textOffsetAtPoint(pt) else {
            dismissHover()
            return
        }
        if abs(offset - lastHoverOffset) <= 1 && hoverState.isVisible {
            return
        }
        scheduleHover(atOffset: offset)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        dismissHover()
    }

    private func setupUI() {
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        wantsLayer = true
        clipsToBounds = true
        layer?.isOpaque = !isFloating
        layer?.backgroundColor = (isFloating ? NSColor.clear : ZedTheme.background).cgColor

        textView.edgeInsets = HorizontalEdgeInsets(left: 12, right: 24)
        textView.overscrollAmount = 0.35
        textView.selectionManager.insertionPointColor = ZedTheme.cursor
        textView.selectionManager.selectionBackgroundColor = ZedTheme.selectionBackground
        textView.selectionManager.selectedLineBackgroundColor = ZedTheme.activeLineBackground
        textView.selectionManager.highlightSelectedLine = true

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = !isFloating
        scrollView.contentView.drawsBackground = !isFloating
        scrollView.backgroundColor = isFloating ? .clear : ZedTheme.background
        scrollView.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 20, right: 0)
        scrollView.documentView = textView

        gutterView.translatesAutoresizingMaskIntoConstraints = false
        gutterView.wantsLayer = true
        gutterView.layer?.isOpaque = !isFloating
        gutterView.layer?.backgroundColor = NSColor.clear.cgColor
        gutterView.textView = textView
        gutterView.scrollView = scrollView

        addSubview(gutterView)
        addSubview(scrollView)
        guides.editor = textView
        guides.isHidden = true
        guides.translatesAutoresizingMaskIntoConstraints = false
        addSubview(guides)
        NSLayoutConstraint.activate([guides.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            guides.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor), guides.topAnchor.constraint(equalTo: scrollView.topAnchor),
            guides.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)])

        let widthConstraint = gutterView.widthAnchor.constraint(equalToConstant: 58)
        self.gutterWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            gutterView.leadingAnchor.constraint(equalTo: leadingAnchor),
            gutterView.topAnchor.constraint(equalTo: topAnchor),
            gutterView.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthConstraint,

            scrollView.leadingAnchor.constraint(equalTo: gutterView.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let popup = CompletionPopupView(state: completionState) { [weak self] item in
            self?.acceptCompletion(item)
        }
        let hosting = NSHostingView(rootView: popup)
        hosting.wantsLayer = true
        hosting.layer?.zPosition = 500
        hosting.sizingOptions = []
        hosting.isHidden = true
        addSubview(hosting, positioned: .above, relativeTo: scrollView)
        self.completionHostingView = hosting

        let hoverHosting = NSHostingView(rootView: HoverPopupView(state: hoverState))
        hoverHosting.wantsLayer = true
        hoverHosting.layer?.zPosition = 490
        hoverHosting.sizingOptions = []
        hoverHosting.isHidden = true
        addSubview(hoverHosting, positioned: .above, relativeTo: scrollView)
        self.hoverHostingView = hoverHosting
    }

    private func setupObservers() {
        scrollView.contentView.postsBoundsChangedNotifications = true

        let textDidChangeObs = NotificationCenter.default.addObserver(
            forName: TextView.textDidChangeNotification,
            object: textView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.guides.needsDisplay = true
                self.updateGutterWidthIfNeeded()
                if self.needsHighlightAfterIME && !self.textView.hasMarkedText() {
                    self.needsHighlightAfterIME = false
                    self.scheduleViewportHighlight(debounceMs: 12)
                }
                if let inserted = self.pendingCompletionInsertedString {
                    self.pendingCompletionInsertedString = nil
                    self.textView.layoutManager.layoutLines()
                    self.handleTypingForCompletion(insertedString: inserted)
                }
            }
        }
        resourceBag.addObserver(textDidChangeObs)

        let scrollObs = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gutterView.needsDisplay = true
                self.guides.needsDisplay = true
                // Stored in non-@Published tab view state so scrolling causes zero SwiftUI redraws.
                if let tabID = self.currentTabID {
                    self.workspace?.updateTabScroll(tabID: tabID, y: self.scrollView.documentVisibleRect.origin.y)
                }
                self.scheduleViewportHighlight(debounceMs: 12)
                if self.workspace?.findState.isFindBarVisible == true {
                    self.updateFindEmphases()
                }
                if self.completionState.isVisible {
                    self.completionState.dismiss()
                    self.completionHostingView?.isHidden = true
                }
                if self.hoverState.isVisible {
                    self.dismissHover()
                }
            }
        }
        resourceBag.addObserver(scrollObs)

        let selObs = NotificationCenter.default.addObserver(
            forName: TextSelectionManager.selectionChangedNotification,
            object: textView.selectionManager,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateCursorStatus()
                if self.needsHighlightAfterIME && !self.textView.hasMarkedText() {
                    self.needsHighlightAfterIME = false
                    self.scheduleViewportHighlight(debounceMs: 12)
                }
            }
        }
        resourceBag.addObserver(selObs)

        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self,
                  self.workspace?.activeOverlay == OverlayPanelMode.none,
                  let window = self.window,
                  event.window === window else {
                return event
            }

            if event.type == .leftMouseDown {
                let ptInContainer = self.convert(event.locationInWindow, from: nil)
                let isInsideContainer = self.bounds.contains(ptInContainer)
                if isInsideContainer {
                    if self.workspace?.focusedEditorPane != self.pane {
                        self.workspace?.focusPane(self.pane)
                    }
                }
                if let hosting = self.completionHostingView, !hosting.isHidden {
                    if !hosting.frame.contains(ptInContainer) {
                        self.dismissCompletion()
                    }
                }
                if let hoverHost = self.hoverHostingView, !hoverHost.isHidden {
                    if !hoverHost.frame.contains(ptInContainer) {
                        self.dismissHover()
                    }
                }
                if isInsideContainer {
                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    let ptInClip = self.scrollView.contentView.convert(event.locationInWindow, from: nil)
                    if flags.contains(.command),
                       event.clickCount == 1,
                       self.scrollView.contentView.bounds.contains(ptInClip) {
                        let pt = self.textView.convert(event.locationInWindow, from: nil)
                        if self.textView.bounds.contains(pt),
                           let offset = self.textView.layoutManager.textOffsetAtPoint(pt) {
                            DispatchQueue.main.async { [weak self] in
                                guard let self else { return }
                                if self.displayedTab?.virtualKey != nil && self.displayedTab?.language == .diff {
                                    self.jumpFromVirtualDiff(atOffset: offset)
                                } else {
                                    self.goToDefinition(atOffset: offset)
                                }
                            }
                        }
                    }
                }
                return event
            }

            guard window.firstResponder === self.textView,
                  !self.textView.hasMarkedText() else {
                return event
            }

            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if self.hoverState.isVisible && Int(event.keyCode) == 53 {
                self.dismissHover()
                return nil
            }
            if self.hoverState.isVisible {
                self.dismissHover()
            }

            // Completion popup navigation & acceptance
            if self.completionState.isVisible {
                switch Int(event.keyCode) {
                case 126: // Up
                    self.completionState.moveUp()
                    return nil
                case 125: // Down
                    self.completionState.moveDown()
                    return nil
                case 53: // ESC
                    self.dismissCompletion()
                    return nil
                case 123, 124, 115, 119, 116, 121: // Left, Right, Home, End, PageUp, PageDown
                    self.dismissCompletion()
                case 48, 36: // Tab or Return
                    if modifiers.isDisjoint(with: [.command, .control, .option]) {
                        if let item = self.completionState.selectedItem {
                            self.acceptCompletion(item)
                            return nil
                        }
                    }
                default:
                    break
                }
            }

            // The main menu owns configurable shortcuts. Keep the alternate completion trigger.
            if Int(event.keyCode) == 53 && modifiers == [.option] {
                self.triggerCompletion(forceShow: true)
                return nil
            }

            // Option+Up (126) / Option+Down (125): Move lines; Option+Shift+Up/Down: Duplicate lines
            if Int(event.keyCode) == 126 || Int(event.keyCode) == 125 {
                let isUp = (Int(event.keyCode) == 126)
                if modifiers == [.option] {
                    self.textView.moveSelectedLines(up: isUp)
                    return nil
                }
                if modifiers == [.option, .shift] {
                    self.textView.duplicateSelectedLines(up: isUp)
                    return nil
                }
            }

            // Cmd+Enter / Cmd+Shift+Enter: Insert line below / above
            if Int(event.keyCode) == 36 {
                if modifiers == [.command] {
                    self.textView.insertLine(above: false)
                    return nil
                }
                if modifiers == [.command, .shift] {
                    self.textView.insertLine(above: true)
                    return nil
                }
            }

            // Option+Cmd+[ (33) Fold block | Option+Cmd+] (30) Unfold block
            if modifiers == [.option, .command] {
                if Int(event.keyCode) == 33 {
                    self.foldAtCursor()
                    return nil
                }
                if Int(event.keyCode) == 30 {
                    self.unfoldAtCursor()
                    return nil
                }
            }

            // Tab (48) & Shift+Tab
            if Int(event.keyCode) == 48 && !modifiers.contains(.command) && !modifiers.contains(.control) && !modifiers.contains(.option) {
                if modifiers.contains(.shift) {
                    self.textView.handleSmartBacktab()
                } else {
                    self.textView.handleSmartTab()
                }
                return nil
            }
            // Return / Enter (36)
            if Int(event.keyCode) == 36 && modifiers.isDisjoint(with: [.command, .control, .option, .shift]) {
                if self.displayedTab?.virtualKey != nil && self.displayedTab?.language == .diff {
                    let offset = self.textView.selectionManager.textSelections.first?.range.location ?? 0
                    self.jumpFromVirtualDiff(atOffset: offset)
                    return nil
                }
                if self.textView.handleSmartNewline() {
                    return nil
                }
            }
            // Auto-pairs
            if ThemeManager.shared.editing.autoPairs && self.textView.handleAutoPairEvent(event) {
                return nil
            }
            return event
        }
        resourceBag.setKeyMonitor(monitor)

        let tm = ThemeManager.shared
        Publishers.Merge6(
            tm.$currentThemeID.dropFirst().map { _ in () },
            tm.$activeThemePluginID.dropFirst().map { _ in () },
            tm.$editorFontFamily.dropFirst().map { _ in () },
            tm.$editorFontSize.dropFirst().map { _ in () },
            tm.$lineHeightMultiplier.dropFirst().map { _ in () },
            tm.$windowLayoutStyle.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(16), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.applyThemeAndFont()
        }
        .store(in: &themeCancellables)

        tm.$editing.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateEditingOptions() }
            .store(in: &themeCancellables)

        tm.$showInvisibleCharacters.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                self.invisibleCharactersDelegate.isEnabled = enabled
                self.textView.layoutManager.setNeedsLayout()
                self.textView.layoutManager.layoutLines()
                self.textView.needsDisplay = true
            }
            .store(in: &themeCancellables)
    }

    private func updateGutterWidthIfNeeded() {
        let lineCount = max(1, textView.layoutManager.lineCount)
        let targetWidth = gutterView.requiredWidth(forLineCount: lineCount)
        if let constraint = gutterWidthConstraint, abs(constraint.constant - targetWidth) >= 2 {
            constraint.constant = targetWidth
        }
    }

    func applyThemeAndFont() {
        let newFont = ThemeManager.shared.editorFont
        let newLineHeight = ThemeManager.shared.lineHeightMultiplier
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands

        layer?.isOpaque = !isFloating
        layer?.backgroundColor = (isFloating ? NSColor.clear : ZedTheme.background).cgColor
        scrollView.drawsBackground = !isFloating
        scrollView.contentView.drawsBackground = !isFloating
        scrollView.backgroundColor = isFloating ? .clear : ZedTheme.background
        gutterView.layer?.isOpaque = !isFloating
        gutterView.layer?.backgroundColor = NSColor.clear.cgColor
        gutterView.needsDisplay = true

        textView.typingAttributes = [
            .font: newFont,
            .foregroundColor: ZedTheme.plainText
        ]
        textView.font = newFont
        textView.textColor = ZedTheme.plainText
        textView.lineHeight = newLineHeight

        textView.selectionManager.insertionPointColor = ZedTheme.cursor
        textView.selectionManager.selectionBackgroundColor = ZedTheme.selectionBackground
        textView.selectionManager.selectedLineBackgroundColor = ZedTheme.activeLineBackground

        if let storage = textView.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttribute(.font, value: newFont, range: fullRange)
            storage.addAttribute(.foregroundColor, value: ZedTheme.plainText, range: fullRange)
            storage.endEditing()
        }

        textView.layoutManager.renderDelegate = textView.layoutManager.renderDelegate
        invisibleCharactersDelegate.markNeedsRefresh()
        textView.layoutManager.setNeedsLayout()
        textView.updateFrameIfNeeded()
        textView.layoutManager.layoutLines()
        textView.needsLayout = true
        textView.needsDisplay = true

        gutterView.updateFontSize(ThemeManager.shared.editorFontSize)
        gutterView.invalidateLineNumberCache()
        updateGutterWidthIfNeeded()
        gutterView.needsDisplay = true
        highlightedRanges.removeAll()
        scheduleViewportHighlight(debounceMs: 0)
    }

    private var displayedTab: EditorTab? {
        guard let workspace, let currentTabID else { return nil }
        return workspace.openTabs.first { $0.id == currentTabID }
    }

    func syncExternalBufferChange(tabID: UUID, newContent: String) {
        guard currentTabID == tabID else { return }
        let oldContent = textView.string
        guard oldContent != newContent else { return }
        let savedSel = textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        isProgrammaticUpdate = true
        // Apply minimal incremental UTF-16 diff instead of setText so undo stack & layout stay intact.
        let oldNS = oldContent as NSString
        let newNS = newContent as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length
        let minLen = min(oldLen, newLen)
        var prefix = 0
        while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix) &&
            oldNS.character(at: oldLen - 1 - suffix) == newNS.character(at: newLen - 1 - suffix) {
            suffix += 1
        }
        let replaceRange = NSRange(location: prefix, length: max(0, oldLen - prefix - suffix))
        let insertRange = NSRange(location: prefix, length: max(0, newLen - prefix - suffix))
        let replacementSlice = newNS.substring(with: insertRange)

        textView._undoManager?.disable()
        textView.replaceCharacters(in: replaceRange, with: replacementSlice, skipUpdateSelection: true)
        textView._undoManager?.enable()

        clampAllEmphasesToStorageLength()
        let safeLoc = min(savedSel.location, textView.textStorage.length)
        let safeLen = min(savedSel.length, max(0, textView.textStorage.length - safeLoc))
        textView.selectionManager.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
        isProgrammaticUpdate = false
        if workspace?.findState.isFindBarVisible == true,
           (workspace?.isSplitEditorActive != true || workspace?.focusedEditorPane == pane) {
            workspace?.recomputeFindMatches()
        }
        gutterView.needsDisplay = true
        invalidateHighlightCache(fromUTF16Offset: replaceRange.location)
        scheduleViewportHighlight(debounceMs: 12)
    }

    private func updateEditingOptions() {
        let options = ThemeManager.shared.editing
        guides.isHidden = !options.guides || isLargeFileMode
        guides.needsDisplay = true
        let wrap = options.wrap && !isLargeFileMode
        guard textView.wrapLines != wrap else { return }
        textView.wrapLines = wrap
        scrollView.hasHorizontalScroller = !wrap
        if wrap {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.contentView.bounds.minY))
        }
        textView.layoutManager.setNeedsLayout()
        textView.updateFrameIfNeeded()
        textView.layoutManager.layoutLines()
        gutterView.needsDisplay = true
    }

    func applySaveCleanup(id: UUID, content: String) -> Bool {
        guard currentTabID == id, textView.isEditable else { return false }
        let positions = textView.selectionManager.textSelections.map {
            (lspPosition(for: $0.range.location), lspPosition(for: NSMaxRange($0.range)))
        }
        let origin = scrollView.contentView.bounds.origin
        textView._undoManager?.beginUndoGrouping()
        replaceEntireDocument(with: content)
        textView._undoManager?.endUndoGrouping()
        let text = content as NSString
        func offset(_ position: LSPPosition?) -> Int {
            guard let position, let line = textView.layoutManager.textLineForIndex(position.line) else { return text.length }
            var end = min(text.length, NSMaxRange(line.range))
            while end > line.range.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
            return min(line.range.location + position.character, end)
        }
        textView.selectionManager.setSelectedRanges(positions.map {
            let start = offset($0.0)
            return NSRange(location: start, length: max(0, offset($0.1) - start))
        })
        scrollView.contentView.scroll(to: origin)
        return true
    }

    func syncWithTab(_ tab: EditorTab?) {
        guard let tab else {
            if let oldID = currentTabID, let existingUndo = textView._undoManager {
                tabUndoManagers[oldID] = existingUndo
            }
            currentTabID = nil
            currentTabURL = nil
            currentReloadRevision = 0
            return
        }

        defer {
            textView.layoutManager.detectedLineEnding = tab.lineEnding
            updateEditingOptions()
        }
        let isReadOnly = (tab.virtualKey != nil)
        if textView.isEditable == isReadOnly {
            textView.isEditable = !isReadOnly
        }
        if textView.indentStyle != tab.indentStyle {
            textView.indentStyle = tab.indentStyle
        }

        if currentTabID == tab.id, currentTabURL != tab.url, textView.string.utf8.elementsEqual(tab.content.utf8) {
            // A rename can invalidate highlighting without invalidating the editor’s undo stack.
            currentReloadRevision = tab.externalReloadRevision
            undoRevisions[tab.id] = tab.externalReloadRevision
        }
        let isSameTabExternalReload = (currentTabID == tab.id) && (currentReloadRevision != tab.externalReloadRevision)
        let tabChanged = (currentTabID != tab.id) || isSameTabExternalReload
        let languageChanged = (currentLanguage != tab.language)

        if tabChanged {
            if let oldID = currentTabID, oldID != tab.id, let existingUndo = textView._undoManager {
                tabUndoManagers[oldID] = existingUndo
            }
            currentTabID = tab.id
            currentTabURL = tab.url
            currentReloadRevision = tab.externalReloadRevision
            currentLanguage = tab.language
            isLargeFileMode = tab.isLargeFileMode
            semanticTokensTask?.cancel()
            isProgrammaticUpdate = true
            textView.currentLanguage = tab.language
            textView.customLineCommentPrefix = CustomLanguageRegistry.shared.config(forURL: tab.url)?.lineComment
            textView.typingAttributes = [
                .font: editorFont,
                .foregroundColor: ZedTheme.plainText
            ]
            textView.emphasisManager?.removeAllEmphases()
            textView.layoutManager.attachments.removeAll()
            gutterView.foldedLineStarts = []
            textView.setText(tab.content, clearUndoStack: false)
            if undoRevisions[tab.id] != tab.externalReloadRevision {
                tabUndoManagers[tab.id]?.clearStack()
            }
            undoRevisions[tab.id] = tab.externalReloadRevision
            let manager = tabUndoManagers[tab.id] ?? CEUndoManager()
            tabUndoManagers[tab.id] = manager
            textView.setUndoManager(manager)
            if let openIDs = workspace?.openTabs.map(\.id) {
                let validIDs = Set(openIDs)
                tabUndoManagers = tabUndoManagers.filter { validIDs.contains($0.key) }
                undoRevisions = undoRevisions.filter { validIDs.contains($0.key) }
            }
            textView.updateFrameIfNeeded()

            if let jumpLine = tab.pendingJumpLine {
                jumpToLine(jumpLine, column: tab.pendingJumpColumn)
                workspace?.clearPendingJump(for: tab.id)
            } else {
                let savedRange = workspace?.selectedRange(for: tab.id) ?? NSRange(location: 0, length: 0)
                let safeLoc = min(savedRange.location, textView.textStorage.length)
                let safeLen = min(savedRange.length, max(0, textView.textStorage.length - safeLoc))
                textView.selectionManager.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
                let targetY = workspace?.scrollOffsetY(for: tab.id) ?? -scrollView.contentInsets.top
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }

            isProgrammaticUpdate = false
            dismissCompletion()
            dismissHover()
            if workspace?.findState.isFindBarVisible == true,
               (workspace?.isSplitEditorActive != true || workspace?.focusedEditorPane == pane) {
                let cursor = textView.selectionManager.textSelections.first?.range.location ?? 0
                workspace?.findState.recomputeMatches(in: tab.content, tabID: tab.id, contentVersion: tab.contentVersion, cursorLocation: cursor)
            }
            refreshDiagnosticsOverlay()
            applyOverlayAttributes()
            updateGutterWidthIfNeeded()
            gutterView.needsDisplay = true
            updateCursorStatus()
            highlightedRanges.removeAll()
            foldableRanges = []
            detectedSwiftTests = []
            gutterView.foldableLineStarts = []
            gutterView.runnableTestLines = []
            if !isLargeFileMode {
                let nsContent = tab.content as NSString
                lexicalCheckpoints = LexicalCheckpointTable.build(for: nsContent, language: tab.language)
                scheduleFoldableRangesRecompute(debounceMs: 0)
                scheduleGitDiffHunksRefresh(debounceMs: 40)
                scheduleViewportHighlight(debounceMs: 0)
            } else {
                lexicalCheckpoints = LexicalCheckpointTable()
                gutterView.foldedLineStarts = []
                gutterView.runnableTestLines = []
                gutterView.gitDiffLines = [:]
            }
            if workspace?.focusedEditorPane == pane || workspace?.isSplitEditorActive != true {
                focusEditor()
            }
        } else {
            if currentTabURL != tab.url {
                currentTabURL = tab.url
                textView.customLineCommentPrefix = CustomLanguageRegistry.shared.config(forURL: tab.url)?.lineComment
                scheduleGitDiffHunksRefresh()
            }
            if isLargeFileMode != tab.isLargeFileMode {
                isLargeFileMode = tab.isLargeFileMode
            }
            if languageChanged {
                currentLanguage = tab.language
                textView.currentLanguage = tab.language
                highlightedRanges.removeAll()
                if !isLargeFileMode, let str = textView.textStorage?.string {
                    lexicalCheckpoints = LexicalCheckpointTable.build(for: str as NSString, language: tab.language)
                    scheduleViewportHighlight(debounceMs: 0)
                }
            }
            if let pendingLine = tab.pendingJumpLine {
                jumpToLine(pendingLine, column: tab.pendingJumpColumn)
                workspace?.clearPendingJump(for: tab.id)
                if workspace?.focusedEditorPane == pane || workspace?.isSplitEditorActive != true {
                    focusEditor()
                }
            }
        }
    }

    func focusEditor() {
        window?.makeFirstResponder(textView)
    }

    func jumpToLine(_ lineNumber: Int, column: Int? = nil) {
        let zeroBased = max(0, lineNumber - 1)
        if let linePos = textView.layoutManager.textLineForIndex(zeroBased) {
            let lineEnd = linePos.range.location + linePos.range.length
            let colOffset = max(0, (column ?? 1) - 1)
            let clampedOffset = min(linePos.range.location + colOffset, max(linePos.range.location, lineEnd))
            let targetRange = NSRange(location: min(clampedOffset, textView.textStorage.length), length: 0)
            textView.selectionManager.setSelectedRange(targetRange)
            textView.scrollToRange(targetRange, center: true)
            gutterView.activeLineIndex = zeroBased
            gutterView.needsDisplay = true
        }
    }

    func highlightAndScroll(to range: NSRange) {
        guard let storage = textView.textStorage else { return }
        let safeLoc = min(range.location, storage.length)
        let safeLen = min(range.length, max(0, storage.length - safeLoc))
        let clamped = NSRange(location: safeLoc, length: safeLen)
        textView.selectionManager.setSelectedRange(clamped)
        textView.scrollToRange(clamped, center: true)
        applyOverlayAttributes()
    }

    func replaceRange(_ range: NSRange, with replacement: String) {
        guard textView.isEditable, let storage = textView.textStorage, range.max <= storage.length else { return }
        unfoldOverlapping(range)
        textView.replaceCharacters(in: range, with: replacement)
    }

    func replaceEntireDocument(with newText: String) {
        guard textView.isEditable, let storage = textView.textStorage else { return }
        unfoldAll()
        textView.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: newText)
    }

    // MARK: - Code Folding & TextAttachmentManagerDelegate

    nonisolated func textAttachmentDidAdd(_ attachment: any TextAttachment, for range: NSRange) {
        Task { @MainActor [weak self] in
            self?.syncFoldedLinesToGutter()
        }
    }

    nonisolated func textAttachmentDidRemove(_ attachment: any TextAttachment, for range: NSRange) {
        Task { @MainActor [weak self] in
            self?.syncFoldedLinesToGutter()
        }
    }

    private func syncFoldedLinesToGutter() {
        var folded: Set<Int> = []
        for item in textView.layoutManager.attachments.allAttachments {
            if let placeholder = item.attachment as? FoldPlaceholderAttachment {
                folded.insert(placeholder.startLine)
            } else if let line = textView.layoutManager.textLineForOffset(item.range.location) {
                folded.insert(line.index)
            }
        }
        gutterView.foldedLineStarts = folded
        gutterView.needsDisplay = true
    }

    private func scheduleFoldableRangesRecompute(debounceMs: UInt64) {
        foldComputeTask?.cancel()
        guard !isLargeFileMode, let expectedTabID = currentTabID else { return }
        foldComputeTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            let snapshot: (text: String, language: CodeLanguage)? = await MainActor.run { [weak self] in
                guard let self, self.currentTabID == expectedTabID, let str = self.textView.textStorage?.string else {
                    return nil
                }
                return (str, self.textView.currentLanguage)
            }
            guard let snapshot, !Task.isCancelled else { return }
            let computed = await Task.detached(priority: .utility) { () -> ([CodeFoldEngine.FoldRange], [SwiftTestTargetDescriptor]) in
                let folds = CodeFoldEngine.computeFoldableRanges(in: snapshot.text as NSString)
                let tests = snapshot.language == .swift
                    ? ProjectTaskDetector.detectSwiftTests(in: snapshot.text)
                    : []
                return (folds, tests)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentTabID == expectedTabID else { return }
                self.foldableRanges = computed.0
                self.detectedSwiftTests = computed.1
                self.gutterView.foldableLineStarts = Set(computed.0.map(\.startLine))
                self.gutterView.runnableTestLines = Set(computed.1.map(\.lineIndex))
                self.syncFoldedLinesToGutter()
            }
        }
    }

    func runSwiftTest(atLine lineIndex: Int) {
        guard let workspace,
              let descriptor = detectedSwiftTests.first(where: { $0.lineIndex == lineIndex }) else {
            return
        }
        let task = ProjectTask(
            id: "swift-test-single-\(descriptor.filterExpression)",
            name: "Test \(descriptor.displayName)",
            command: descriptor.command,
            kind: .test,
            sourceLabel: "Swift Test"
        )
        workspace.runTask(task)
    }

    func runSwiftTestAtCursor() {
        guard let workspace else { return }
        if detectedSwiftTests.isEmpty, textView.currentLanguage == .swift, let text = textView.textStorage?.string {
            detectedSwiftTests = ProjectTaskDetector.detectSwiftTests(in: text)
        }
        let curLine = gutterView.activeLineIndex
        let candidate = detectedSwiftTests.last(where: { $0.lineIndex <= curLine }) ?? detectedSwiftTests.first
        guard let descriptor = candidate else {
            workspace.statusMessage = L10n("runner.noSwiftTestAtCursor")
            return
        }
        runSwiftTest(atLine: descriptor.lineIndex)
    }

    // MARK: - Gutter Git Diff Hunks & Virtual Diff Jump

    func scheduleGitDiffHunksRefresh(debounceMs: UInt64 = 180) {
        gitDiffTask?.cancel()
        guard let workspace,
              let repoTop = workspace.verifiedGitRepoTopLevel(),
              let tab = displayedTab,
              tab.virtualKey == nil,
              let fileURL = tab.url else {
            gitDiffHunks = []
            gutterView.gitDiffLines = [:]
            return
        }
        let expectedTabID = tab.id
        let expectedRootPath = workspace.rootURL.standardized.path
        let expectedContext = workspace.gitContextID

        gitDiffTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            let hunks = await Task.detached(priority: .utility) {
                GitService.fetchFileDiffHunks(for: fileURL, repoTopLevel: repoTop)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.currentTabID == expectedTabID,
                      let ws = self.workspace,
                      ws.rootURL.standardized.path == expectedRootPath,
                      ws.gitContextID == expectedContext,
                      ws.verifiedGitRepoTopLevel()?.path == repoTop.path else { return }
                self.gitDiffHunks = hunks
                var lineMap: [Int: GitGutterLineKind] = [:]
                for hunk in hunks {
                    for lineIdx in hunk.affectedNewLineIndices {
                        lineMap[lineIdx] = hunk.kind
                    }
                }
                self.gutterView.gitDiffLines = lineMap
            }
        }
    }

    private func presentGitHunkMenu(forLine lineIndex: Int, atPointInGutter point: NSPoint) {
        guard let workspace,
              let repoTop = workspace.verifiedGitRepoTopLevel(),
              let tab = displayedTab,
              tab.virtualKey == nil,
              let fileURL = tab.url,
              let hunk = gitDiffHunks.first(where: { $0.affectedNewLineIndices.contains(lineIndex) }) else {
            return
        }
        let stdTop = repoTop.resolvingSymlinksInPath().standardized.path
        let stdFile = fileURL.resolvingSymlinksInPath().standardized.path
        let prefix = stdTop.hasSuffix("/") ? stdTop : stdTop + "/"
        guard stdFile.hasPrefix(prefix) else { return }
        let relPath = String(stdFile.dropFirst(prefix.count))
        let expectedRoot = workspace.rootURL.standardized.path
        let expectedContext = workspace.gitContextID

        let menu = NSMenu(title: L10n("git.hunk.menuTitle"))
        activeCodeActionMenuTargets.removeAll()

        let stageTarget = CodeActionMenuTarget { [weak self, weak workspace] in
            Task { @MainActor [weak self, weak workspace] in
                guard let workspace,
                      workspace.rootURL.standardized.path == expectedRoot,
                      workspace.gitContextID == expectedContext,
                      workspace.verifiedGitRepoTopLevel()?.path == repoTop.path else { return }
                let res = await Task.detached(priority: .userInitiated) {
                    GitService.stageHunk(hunk, relativePath: relPath, in: repoTop)
                }.value
                guard workspace.rootURL.standardized.path == expectedRoot,
                      workspace.gitContextID == expectedContext,
                      workspace.verifiedGitRepoTopLevel()?.path == repoTop.path else { return }
                if res.exitCode == 0 {
                    workspace.statusMessage = L10n("git.hunk.staged")
                    workspace.refreshGitMetadata()
                    self?.scheduleGitDiffHunksRefresh(debounceMs: 30)
                } else {
                    let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    workspace.statusMessage = msg == "stale hunk"
                        ? L10n("git.hunk.stale")
                        : (msg.isEmpty ? L10n("status.gitOpFailed") : msg)
                    self?.scheduleGitDiffHunksRefresh(debounceMs: 30)
                }
            }
        }
        activeCodeActionMenuTargets.append(stageTarget)
        let stageItem = NSMenuItem(title: L10n("git.hunk.stage"), action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        stageItem.target = stageTarget
        menu.addItem(stageItem)

        let revertTarget = CodeActionMenuTarget { [weak self, weak workspace] in
            guard let workspace else { return }
            workspace.revertGitHunkSafely(hunk: hunk, forTabID: tab.id, fileURL: fileURL) { [weak self] _ in
                self?.scheduleGitDiffHunksRefresh(debounceMs: 30)
            }
        }
        activeCodeActionMenuTargets.append(revertTarget)
        let revertItem = NSMenuItem(title: L10n("git.hunk.revert"), action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        revertItem.target = revertTarget
        menu.addItem(revertItem)

        let ptInSelf = gutterView.convert(point, to: self)
        menu.popUp(positioning: nil, at: ptInSelf, in: self)
    }

    private func jumpFromVirtualDiff(atOffset offset: Int) {
        guard let workspace,
              let storage = textView.textStorage else { return }
        let lineIdx = textView.layoutManager.textLineForOffset(min(offset, storage.length))?.index ?? 0
        guard let repoTop = workspace.verifiedGitRepoTopLevel() else {
            workspace.statusMessage = L10n("status.gitNotReady")
            return
        }
        guard let loc = GitService.parseDiffSourceLocation(
            in: storage.string,
            atLineIndex: lineIdx,
            repoTopLevel: repoTop
        ) else {
            return
        }
        workspace.openFile(url: loc.url, atLine: loc.line, atColumn: loc.column, recordHistory: true, targetPane: pane)
    }

    func toggleFold(atLine lineIndex: Int) {
        if let existing = textView.layoutManager.attachments.allAttachments.first(where: {
            ($0.attachment as? FoldPlaceholderAttachment)?.startLine == lineIndex
        }) {
            textView.layoutManager.attachments.remove(atOffset: existing.range.location)
            textView.layoutManager.layoutLines()
            textView.needsDisplay = true
            syncFoldedLinesToGutter()
            return
        }

        guard let fold = foldableRanges.first(where: { $0.startLine == lineIndex }),
              let storage = textView.textStorage,
              fold.foldCharacterRange.max <= storage.length else {
            return
        }
        let attachment = FoldPlaceholderAttachment(startLine: lineIndex)
        textView.layoutManager.attachments.add(attachment, for: fold.foldCharacterRange)
        textView.layoutManager.layoutLines()
        textView.needsDisplay = true
        syncFoldedLinesToGutter()
    }

    func foldAtCursor() {
        let lineIdx = gutterView.activeLineIndex
        // Pick the innermost foldable range containing the active line
        let candidates = foldableRanges.filter { $0.startLine <= lineIdx && $0.endLine >= lineIdx }
        guard let innermost = candidates.min(by: { ($0.endLine - $0.startLine) < ($1.endLine - $1.startLine) }) else {
            return
        }
        if !gutterView.foldedLineStarts.contains(innermost.startLine) {
            toggleFold(atLine: innermost.startLine)
        }
    }

    func unfoldAtCursor() {
        let lineIdx = gutterView.activeLineIndex
        if let existing = textView.layoutManager.attachments.allAttachments.first(where: { item in
            if let placeholder = item.attachment as? FoldPlaceholderAttachment, placeholder.startLine == lineIdx {
                return true
            }
            if let startLine = textView.layoutManager.textLineForOffset(item.range.location)?.index,
               let endLine = textView.layoutManager.textLineForOffset(max(item.range.location, item.range.max - 1))?.index {
                return lineIdx >= startLine && lineIdx <= endLine
            }
            return false
        }) {
            textView.layoutManager.attachments.remove(atOffset: existing.range.location)
            textView.layoutManager.layoutLines()
            textView.needsDisplay = true
            syncFoldedLinesToGutter()
        } else {
            unfoldAll()
        }
    }

    func unfoldOverlapping(_ range: NSRange) {
        let overlapping = textView.layoutManager.attachments.getAttachmentsOverlapping(range)
        guard !overlapping.isEmpty else { return }
        for item in overlapping.reversed() {
            textView.layoutManager.attachments.remove(atOffset: item.range.location)
        }
        textView.layoutManager.layoutLines()
        syncFoldedLinesToGutter()
    }

    func unfoldAll() {
        guard !textView.layoutManager.attachments.allAttachments.isEmpty else { return }
        textView.layoutManager.attachments.removeAll()
        textView.layoutManager.layoutLines()
        textView.needsDisplay = true
        syncFoldedLinesToGutter()
    }

    // MARK: - TextViewDelegate

    nonisolated func textView(_ textView: TextView, willReplaceContentsIn range: NSRange, with string: String) {
        MainActor.assumeIsolated {
            let isUndoOrRedo = (textView.undoManager?.isUndoing == true) || (textView.undoManager?.isRedoing == true)
            let isMultiCursor = textView.selectionManager.textSelections.count > 1
            // During multi-cursor edits or undo/redo, NSTextStorage batches changes inside beginEditing()
            // and lineStorage is stale until endEditing(); fall back to full sync to prevent range drift.
            guard !isProgrammaticUpdate, !isUndoOrRedo, !isMultiCursor else {
                pendingIncrementalChange = nil
                return
            }
            if let start = lspPosition(for: range.location),
               let end = lspPosition(for: range.location + range.length) {
                pendingIncrementalChange = LSPContentChangeEvent(
                    range: LSPRange(start: start, end: end),
                    text: string
                )
            } else {
                pendingIncrementalChange = nil
            }
        }
    }

    nonisolated func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
        MainActor.assumeIsolated {
            guard !isProgrammaticUpdate else {
                pendingIncrementalChange = nil
                return
            }
            let incremental = pendingIncrementalChange
            pendingIncrementalChange = nil
            clampAllEmphasesToStorageLength()
            if let tabID = currentTabID {
                if let workspace, workspace.findState.matchesTabID == tabID, workspace.findState.scope != nil {
                    workspace.findState.adjustScope(after: range, insertedLength: string.utf16.count)
                }
                workspace?.updateTabContent(
                    tabID: tabID,
                    newContent: textView.string,
                    sourcePane: pane,
                    incrementalChange: incremental
                )
            } else {
                workspace?.updateActiveTabContent(textView.string)
            }
            gutterView.needsDisplay = true
            invalidateHighlightCache(fromUTF16Offset: range.location)
            scheduleFoldableRangesRecompute(debounceMs: 180)
            scheduleViewportHighlight(debounceMs: 18)
            let isUndoOrRedo = (textView.undoManager?.isUndoing == true) || (textView.undoManager?.isRedoing == true)
            let isLikelyPasteOrBulk = (string as NSString).length > 1
            if !isUndoOrRedo && !isLikelyPasteOrBulk {
                pendingCompletionInsertedString = string
            } else {
                pendingCompletionInsertedString = nil
                dismissCompletion()
            }
        }
    }

    func clampAllEmphasesToStorageLength() {
        guard let emphasisManager = textView.emphasisManager,
              let storage = textView.textStorage else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        for groupID in ["lsp-diagnostics", "find-matches", "bracket-pair"] {
            let existing = emphasisManager.getEmphases(for: groupID)
            guard !existing.isEmpty else { continue }
            var changed = false
            var clamped: [Emphasis] = []
            clamped.reserveCapacity(existing.count)
            for item in existing {
                guard let intersection = item.range.intersection(fullRange), intersection.length > 0 else {
                    changed = true
                    continue
                }
                if intersection != item.range {
                    changed = true
                    clamped.append(
                        Emphasis(
                            range: intersection,
                            style: item.style,
                            flash: false,
                            inactive: item.inactive,
                            selectInDocument: false
                        )
                    )
                } else {
                    clamped.append(item)
                }
            }
            if changed {
                emphasisManager.replaceEmphases(clamped, for: groupID)
                emphasisManager.updateLayerBackgrounds()
            }
        }
    }

    // MARK: - Cursor Position (O(log N) via B-Tree LineStorage)

    private func updateCursorStatus() {
        let sel = textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        let offset = min(sel.location, textView.textStorage.length)
        if let linePos = textView.layoutManager.textLineForOffset(offset) {
            let lineNum = linePos.index + 1
            let colNum = max(1, offset - linePos.range.location + 1)
            gutterView.activeLineIndex = linePos.index
            if let tabID = currentTabID {
                workspace?.updateTabCursor(tabID: tabID, line: lineNum, column: colNum, range: sel, pane: pane)
            } else {
                workspace?.updateActiveTabCursor(line: lineNum, column: colNum, range: sel)
            }
        } else {
            gutterView.activeLineIndex = 0
            if let tabID = currentTabID {
                workspace?.updateTabCursor(tabID: tabID, line: 1, column: 1, range: sel, pane: pane)
            } else {
                workspace?.updateActiveTabCursor(line: 1, column: 1, range: sel)
            }
        }
        updateBracketPairEmphasis(at: offset)
    }

    private func updateBracketPairEmphasis(at offset: Int) {
        guard !isLargeFileMode,
              let emphasisManager = textView.emphasisManager,
              let storage = textView.textStorage else { return }
        let nsText = storage.string as NSString
        guard let (openRange, closeRange) = BracketMatcher.matchingPair(in: nsText, cursorOffset: offset) else {
            emphasisManager.removeEmphases(for: "bracket-pair")
            return
        }
        let outlineColor = ZedTheme.function.withAlphaComponent(0.75)
        let emphases = [
            Emphasis(range: openRange, style: .outline(color: outlineColor, fill: false), flash: false, inactive: false, selectInDocument: false),
            Emphasis(range: closeRange, style: .outline(color: outlineColor, fill: false), flash: false, inactive: false, selectInDocument: false)
        ]
        emphasisManager.replaceEmphases(emphases, for: "bracket-pair")
        emphasisManager.updateLayerBackgrounds()
    }

    nonisolated static func uncoveredBoundingRange(in targetRange: NSRange, covered: IndexSet) -> NSRange? {
        guard targetRange.length > 0 else { return nil }
        let full = IndexSet(integersIn: targetRange.location..<targetRange.max)
        let missing = full.subtracting(covered)
        guard let first = missing.first, let last = missing.last else { return nil }
        return NSRange(location: first, length: last - first + 1)
    }

    private func invalidateHighlightCache(fromUTF16Offset offset: Int) {
        guard let storage = textView.textStorage else {
            highlightedRanges.removeAll()
            lexicalCheckpoints = LexicalCheckpointTable()
            return
        }
        let clamped = max(0, min(offset, storage.length))
        let nsStr = storage.string as NSString
        let lineStart = nsStr.lineRange(for: NSRange(location: clamped, length: 0)).location
        highlightedRanges.remove(integersIn: lineStart..<Int.max)
        if !isLargeFileMode {
            let lineIdx = textView.layoutManager.textLineForOffset(clamped)?.index ?? 0
            lexicalCheckpoints.update(fromLine: lineIdx, in: nsStr, language: currentLanguage)
        }
    }

    func scheduleViewportHighlight(debounceMs: UInt64) {
        highlightTask?.cancel()
        guard !isLargeFileMode else { return }
        highlightRevision &+= 1
        let revision = highlightRevision

        highlightTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            if Task.isCancelled { return }

            // Slice textStorage AFTER debounce sleep so superseded keystrokes allocate zero strings.
            let snapshot: (slice: String, start: Int, targetRange: NSRange, language: CodeLanguage, palette: ThemePalette, initialState: LexicalBlockState, lspRange: LSPRange?)? = await MainActor.run { [weak self] in
                guard let self, !self.isLargeFileMode, self.highlightRevision == revision else { return nil }
                let totalLength = self.textView.textStorage.length
                guard totalLength > 0 else { return nil }
                let visibleRange = self.textView.visibleTextRange ?? NSRange(location: 0, length: min(totalLength, 6000))
                let buffer = 3500
                let rawStart = max(0, visibleRange.location - buffer)
                let rawEnd = min(totalLength, visibleRange.max + buffer)
                let rawRange = NSRange(location: rawStart, length: max(0, rawEnd - rawStart))
                guard rawRange.length > 0 else { return nil }

                let nsString = self.textView.textStorage.string as NSString
                let alignedRange = nsString.lineRange(for: rawRange)
                guard let uncoveredRaw = Self.uncoveredBoundingRange(in: alignedRange, covered: self.highlightedRanges) else {
                    return nil
                }
                let targetRange = nsString.lineRange(for: uncoveredRaw)
                guard targetRange.length > 0 else { return nil }
                let slice = nsString.substring(with: targetRange)
                let entryState = self.lexicalCheckpoints.entryState(
                    atUTF16Offset: targetRange.location,
                    in: nsString,
                    language: self.textView.currentLanguage
                )
                let lspRange: LSPRange?
                if let startPos = self.lspPosition(for: targetRange.location),
                   let endPos = self.lspPosition(for: targetRange.max) {
                    lspRange = LSPRange(start: startPos, end: endPos)
                } else {
                    lspRange = nil
                }
                return (slice, targetRange.location, targetRange, self.textView.currentLanguage, ZedTheme.palette, entryState, lspRange)
            }
            guard let snapshot, !Task.isCancelled else { return }

            let customLang = await MainActor.run { [weak self] in
                CustomLanguageRegistry.shared.config(forURL: self?.currentTabURL)
            }
            let clockStart = DispatchTime.now().uptimeNanoseconds
            let tokens = await Task.detached(priority: .userInitiated) {
                SyntaxHighlighter.shared.tokenize(
                    slice: snapshot.slice,
                    baseOffset: snapshot.start,
                    language: snapshot.language,
                    palette: snapshot.palette,
                    initialState: snapshot.initialState,
                    customLanguage: customLang
                )
            }.value
            let tokenizeMs = Double(DispatchTime.now().uptimeNanoseconds - clockStart) / 1_000_000.0

            await MainActor.run { [weak self] in
                guard let self, self.highlightRevision == revision else { return }
                if self.textView.hasMarkedText() {
                    self.needsHighlightAfterIME = true
                    return
                }
                guard let storage = self.textView.textStorage else { return }
                let safeLength = storage.length
                let applyStart = min(snapshot.targetRange.location, safeLength)
                let applyLength = min(snapshot.targetRange.length, max(0, safeLength - applyStart))
                guard applyLength > 0 else { return }

                let resolved = ThemeManager.shared.resolvedColors
                let plainColor = resolved.tokenColorLookup[snapshot.palette.plainTextHex] ?? resolved.plainText
                let applyRange = NSRange(location: applyStart, length: applyLength)
                storage.beginEditing()
                storage.addAttribute(.foregroundColor, value: plainColor, range: applyRange)
                for token in tokens {
                    if token.range.location >= applyStart && token.range.max <= applyStart + applyLength {
                        let color = resolved.tokenColorLookup[token.colorHex] ?? NSColor(hex: token.colorHex)
                        storage.addAttribute(.foregroundColor, value: color, range: token.range)
                    }
                }
                storage.endEditing()

                self.highlightedRanges.insert(integersIn: applyRange.location..<applyRange.max)
                self.viewportHighlightApplyCount += 1
                self.workspace?.updateRenderLatency(tokenizeMs)

                if let lspRange = snapshot.lspRange {
                    self.scheduleSemanticTokensOverlay(
                        range: lspRange,
                        palette: snapshot.palette,
                        expectedRevision: revision
                    )
                }
            }
        }
    }

    private func scheduleSemanticTokensOverlay(
        range: LSPRange,
        palette: ThemePalette,
        expectedRevision: Int
    ) {
        semanticTokensTask?.cancel()
        guard !isLargeFileMode,
              let workspace,
              workspace.isProductionDefaults,
              let tab = displayedTab,
              let fileURL = tab.url else {
            return
        }
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL

        semanticTokensTask = Task { [weak self] in
            let semanticTokens = await LSPManager.shared.requestSemanticTokensRange(
                url: fileURL,
                language: language,
                content: content,
                range: range,
                workspaceRoot: root
            )
            guard !Task.isCancelled, !semanticTokens.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.highlightRevision == expectedRevision,
                      !self.textView.hasMarkedText(),
                      let storage = self.textView.textStorage else {
                    return
                }
                let resolved = ThemeManager.shared.resolvedColors
                let safeLen = storage.length
                storage.beginEditing()
                for sem in semanticTokens {
                    guard let hex = SyntaxHighlighter.semanticTokenColorHex(for: sem.tokenType, palette: palette),
                          let linePos = self.textView.layoutManager.textLineForIndex(sem.line) else {
                        continue
                    }
                    let start = linePos.range.location + sem.startChar
                    let length = sem.length
                    guard start >= 0, length > 0, start + length <= safeLen else { continue }
                    let color = resolved.tokenColorLookup[hex] ?? NSColor(hex: hex)
                    storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: length))
                }
                storage.endEditing()
            }
        }
    }

    // MARK: - Find Highlights & LSP Diagnostics Overlay

    func applyOverlayAttributes() {
        updateFindEmphases()
        updateDiagnosticEmphases()
    }

    func refreshDiagnosticsOverlay() {
        var map: [Int: LSPDiagnosticSeverity] = [:]
        let diags = workspace?.diagnostics(for: displayedTab) ?? []
        for diag in diags {
            let line = diag.range.start.line
            if let existing = map[line] {
                if diag.severity.rawValue < existing.rawValue {
                    map[line] = diag.severity
                }
            } else {
                map[line] = diag.severity
            }
        }
        gutterView.lineSeverities = map
        gutterView.needsDisplay = true
        updateDiagnosticEmphases()
    }

    private func updateFindEmphases() {
        guard let emphasisManager = textView.emphasisManager else { return }
        let isTargetPane = (workspace?.isSplitEditorActive != true) || (workspace?.focusedEditorPane == pane)
        guard isTargetPane,
              let tab = displayedTab,
              let findState = workspace?.findState,
              findState.isFindBarVisible,
              findState.isMatchesValid(for: tab),
              !findState.matches.isEmpty else {
            emphasisManager.removeEmphases(for: "find-matches")
            return
        }

        textView.layoutManager.layoutLines()
        let matches = findState.matches
        let activeIdx = findState.currentMatchIndex
        let storageLength = textView.textStorage.length
        let fullStorageRange = NSRange(location: 0, length: storageLength)
        let visibleRange = textView.visibleTextRange ?? fullStorageRange

        var emphases: [Emphasis] = []
        emphases.reserveCapacity(min(matches.count, 250))

        for (idx, rawRange) in matches.enumerated() {
            guard let range = rawRange.intersection(fullStorageRange), range.length > 0 else { continue }
            let isActive = (idx == activeIdx)
            if isActive || NSIntersectionRange(range, visibleRange).length > 0 || matches.count <= 200 {
                emphases.append(
                    Emphasis(
                        range: range,
                        style: .standard,
                        flash: false,
                        inactive: !isActive,
                        selectInDocument: false
                    )
                )
            }
            if emphases.count >= 250 { break }
        }

        emphasisManager.replaceEmphases(emphases, for: "find-matches")
        emphasisManager.updateLayerBackgrounds()
    }

    private func updateDiagnosticEmphases() {
        guard let emphasisManager = textView.emphasisManager else { return }
        let diags = workspace?.diagnostics(for: displayedTab) ?? []
        guard !diags.isEmpty else {
            emphasisManager.removeEmphases(for: "lsp-diagnostics")
            return
        }

        textView.layoutManager.layoutLines()
        var emphases: [Emphasis] = []
        for diag in diags.prefix(200) {
            guard let range = nsRange(for: diag.range), range.length > 0 else { continue }
            emphases.append(
                Emphasis(
                    range: range,
                    style: .underline(color: NSColor(hex: diag.severity.colorHex)),
                    flash: false,
                    inactive: false,
                    selectInDocument: false
                )
            )
        }
        emphasisManager.replaceEmphases(emphases, for: "lsp-diagnostics")
        emphasisManager.updateLayerBackgrounds()
    }

    private func nsRange(for lspRange: LSPRange) -> NSRange? {
        guard let storage = textView.textStorage else { return nil }
        guard let startLine = textView.layoutManager.textLineForIndex(lspRange.start.line) else { return nil }
        let startOffset = min(startLine.range.max, startLine.range.location + max(0, lspRange.start.character))

        let endOffset: Int
        if let endLine = textView.layoutManager.textLineForIndex(lspRange.end.line) {
            endOffset = min(endLine.range.max, endLine.range.location + max(0, lspRange.end.character))
        } else {
            endOffset = min(storage.length, startOffset + 1)
        }

        let safeStart = max(0, min(startOffset, storage.length))
        let safeEnd = max(safeStart, min(endOffset, storage.length))
        if safeEnd == safeStart && safeStart < storage.length {
            return NSRange(location: safeStart, length: 1)
        }
        return NSRange(location: safeStart, length: safeEnd - safeStart)
    }

    /// O(log N) UTF-16 LSP position lookup backed by CodeEditTextView's B-Tree LineStorage.
    private func lspPosition(for offset: Int) -> LSPPosition? {
        guard let storage = textView.textStorage else { return nil }
        let clamped = max(0, min(offset, storage.length))
        if let linePos = textView.layoutManager.textLineForOffset(clamped) {
            return LSPPosition(line: linePos.index, character: max(0, clamped - linePos.range.location))
        }
        return Self.computeLSPPosition(in: storage.string as NSString, at: clamped)
    }

    nonisolated static func computeLSPPosition(in nsString: NSString, at offset: Int) -> LSPPosition {
        let clamped = max(0, min(offset, nsString.length))
        var line = 0
        var lineStart = 0
        var i = 0
        while i < clamped {
            if nsString.character(at: i) == 0x000A {
                line += 1
                lineStart = i + 1
            }
            i += 1
        }
        return LSPPosition(line: line, character: clamped - lineStart)
    }

    // MARK: - Code Completion & Go to Definition

    private func handleTypingForCompletion(insertedString: String) {
        if insertedString.isEmpty {
            if completionState.isVisible {
                triggerCompletion(forceShow: false)
            }
            return
        }

        if insertedString == "(" || insertedString == "," {
            triggerSignatureHelp()
            return
        }
        if insertedString == ")" {
            dismissHover()
            return
        }
        if insertedString == "." {
            triggerCompletion(forceShow: false)
            return
        }
        if insertedString == ":" {
            triggerCompletion(forceShow: true)
            return
        }
        if insertedString == " ",
           textView.currentLanguage == .python,
           let storage = textView.textStorage {
            let nsText = storage.string as NSString
            let cursor = textView.selectionManager.textSelections.first?.range.location ?? 0
            let lineRange = nsText.lineRange(for: NSRange(location: min(cursor, nsText.length), length: 0))
            let before = nsText.substring(with: NSRange(location: lineRange.location, length: max(0, cursor - lineRange.location)))
            let ctx = LocalCompletionProvider.detectPythonLineContext(beforeCursorOnLine: before)
            if ctx != .general {
                triggerCompletion(forceShow: true)
                return
            }
        }

        let isAllWordChars = !insertedString.isEmpty && insertedString.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_"
        }
        if isAllWordChars {
            triggerCompletion(forceShow: false)
        } else {
            dismissCompletion()
        }
    }

    func triggerCompletion(forceShow: Bool) {
        completionTask?.cancel()
        guard !isLargeFileMode else {
            dismissCompletion()
            return
        }
        completionRevision &+= 1
        let rev = completionRevision

        guard textView.isEditable, let storage = textView.textStorage else { return }
        let nsText = storage.string as NSString
        let cursor = min(textView.selectionManager.textSelections.first?.range.location ?? 0, nsText.length)
        let prefixRange = LocalCompletionProvider.identifierPrefixRange(in: nsText, at: cursor)
        let prefix = nsText.substring(with: prefixRange)
        let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
        let beforeCursorOnLine = nsText.substring(
            with: NSRange(location: lineRange.location, length: max(0, cursor - lineRange.location))
        )
        let prevChar: String? = prefixRange.location > 0
            ? nsText.substring(with: NSRange(location: prefixRange.location - 1, length: 1))
            : nil

        let firstPrefixScalar = prefix.unicodeScalars.first
        let startsWithWordChar = firstPrefixScalar.map { CharacterSet.letters.contains($0) || $0 == "_" } ?? false
        if !forceShow && !(startsWithWordChar && prefix.count >= 1) && prevChar != "." {
            dismissCompletion()
            return
        }

        let language = textView.currentLanguage
        let content = storage.string

        let localItems = LocalCompletionProvider.mergeAndRank(
            prefix: prefix,
            language: language,
            documentText: content,
            lspItems: [],
            beforeCursorOnLine: beforeCursorOnLine,
            prefixRange: prefixRange
        )
        if !localItems.isEmpty {
            showCompletionPopup(items: localItems, prefixRange: prefixRange, cursorOffset: cursor)
        } else {
            dismissCompletion()
        }

        guard let workspace,
              let fileURL = displayedTab?.url,
              let pos = lspPosition(for: cursor) else {
            return
        }
        let root = workspace.rootURL
        completionTask = Task { [weak self] in
            if !forceShow {
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard !Task.isCancelled else { return }
            }
            let lspItems = await LSPManager.shared.requestCompletions(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            ) ?? []

            await MainActor.run {
                guard let self, self.completionRevision == rev else { return }
                let currentCursor = self.textView.selectionManager.textSelections.first?.range.location ?? 0
                guard currentCursor == cursor else { return }
                guard !lspItems.isEmpty else { return }
                let merged = LocalCompletionProvider.mergeAndRank(
                    prefix: prefix,
                    language: language,
                    documentText: content,
                    lspItems: lspItems,
                    beforeCursorOnLine: beforeCursorOnLine,
                    prefixRange: prefixRange
                )
                if !merged.isEmpty {
                    self.showCompletionPopup(items: merged, prefixRange: prefixRange, cursorOffset: cursor)
                }
            }
        }
    }

    private func showCompletionPopup(items: [LSPCompletionItem], prefixRange: NSRange, cursorOffset: Int) {
        guard !items.isEmpty, let hosting = completionHostingView else {
            dismissCompletion()
            return
        }
        textView.layoutManager.layoutLines()
        completionState.show(items: items, prefixRange: prefixRange)

        let anchorOffset = prefixRange.length > 0 ? prefixRange.location : cursorOffset
        let caretRect: NSRect
        if let directRect = textView.layoutManager.rectForOffset(anchorOffset) {
            caretRect = directRect
        } else if anchorOffset > 0, let prevRect = textView.layoutManager.rectForOffset(anchorOffset - 1) {
            caretRect = NSRect(x: prevRect.maxX, y: prevRect.minY, width: 2, height: max(18, prevRect.height))
        } else if let linePos = textView.layoutManager.textLineForOffset(anchorOffset) {
            caretRect = NSRect(x: textView.edgeInsets.left, y: linePos.yPos, width: 2, height: max(18, linePos.height))
        } else {
            caretRect = NSRect(x: textView.edgeInsets.left, y: scrollView.documentVisibleRect.origin.y + 8, width: 2, height: 18)
        }

        let bottomPoint = textView.convert(NSPoint(x: caretRect.minX, y: caretRect.maxY), to: self)
        let topPoint = textView.convert(NSPoint(x: caretRect.minX, y: caretRect.minY), to: self)

        let popupWidth: CGFloat = 340
        let popupHeight = min(230, CGFloat(max(1, items.count)) * 27 + 10)
        let x = max(8, min(bottomPoint.x, max(8, bounds.width - popupWidth - 8)))

        var y = bottomPoint.y - popupHeight - 4
        if y < 8 {
            y = topPoint.y + 4
        }
        y = max(8, min(y, max(8, bounds.height - popupHeight - 8)))

        hosting.frame = NSRect(x: x, y: y, width: popupWidth, height: popupHeight)
        hosting.isHidden = false
        hosting.invalidateIntrinsicContentSize()
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
    }

    func dismissCompletion() {
        completionTask?.cancel()
        completionState.dismiss()
        completionHostingView?.isHidden = true
    }

    private func exactNSRange(for lspRange: LSPRange) -> NSRange? {
        guard let storage = textView.textStorage else { return nil }
        guard let startLine = textView.layoutManager.textLineForIndex(lspRange.start.line) else { return nil }
        let startOffset = min(startLine.range.max, startLine.range.location + max(0, lspRange.start.character))

        let endOffset: Int
        if let endLine = textView.layoutManager.textLineForIndex(lspRange.end.line) {
            endOffset = min(endLine.range.max, endLine.range.location + max(0, lspRange.end.character))
        } else {
            endOffset = storage.length
        }

        let safeStart = max(0, min(startOffset, storage.length))
        let safeEnd = max(safeStart, min(endOffset, storage.length))
        return NSRange(location: safeStart, length: safeEnd - safeStart)
    }

    private func acceptCompletion(_ item: LSPCompletionItem) {
        let fallbackRange = completionState.prefixRange
        dismissCompletion()
        guard textView.isEditable, let storage = textView.textStorage else { return }
        let range: NSRange
        if let editRange = item.textEditRange,
           let resolved = exactNSRange(for: editRange),
           resolved.max <= storage.length {
            range = resolved
        } else {
            range = fallbackRange
        }
        guard range.location >= 0, range.max <= storage.length else { return }
        isProgrammaticUpdate = true
        textView.replaceCharacters(in: range, with: item.insertText)
        let newLoc = min(storage.length, range.location + (item.insertText as NSString).length)
        textView.selectionManager.setSelectedRange(NSRange(location: newLoc, length: 0))
        isProgrammaticUpdate = false
        if let tabID = currentTabID {
            workspace?.updateTabContent(tabID: tabID, newContent: textView.string, sourcePane: pane)
        } else {
            workspace?.updateActiveTabContent(textView.string)
        }
        gutterView.needsDisplay = true
        invalidateHighlightCache(fromUTF16Offset: range.location)
        scheduleViewportHighlight(debounceMs: 0)
        focusEditor()
    }

    // MARK: - LSP Hover, Definition & References

    private func scheduleHover(atOffset offset: Int, delayMs: UInt64 = 420) {
        hoverTask?.cancel()
        hoverRevision &+= 1
        let rev = hoverRevision
        lastHoverOffset = offset

        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab,
              let fileURL = tab.url,
              let pos = lspPosition(for: offset) else {
            dismissHover()
            return
        }

        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL

        hoverTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
            guard !Task.isCancelled else { return }

            let hover = await LSPManager.shared.requestHover(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.hoverRevision == rev else { return }
                if let hover, !hover.contents.isEmpty {
                    self.showHoverPopup(text: hover.contents, anchorOffset: offset)
                } else {
                    self.dismissHover()
                }
            }
        }
    }

    func showHoverAtCursor() {
        let offset = textView.selectionManager.textSelections.first?.range.location ?? 0
        scheduleHover(atOffset: offset, delayMs: 0)
    }

    func triggerSignatureHelp() {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab,
              let fileURL = tab.url else {
            return
        }
        let offset = textView.selectionManager.textSelections.first?.range.location ?? 0
        guard let pos = lspPosition(for: offset) else { return }

        hoverTask?.cancel()
        hoverRevision &+= 1
        let rev = hoverRevision
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL

        hoverTask = Task { [weak self] in
            let sig = await LSPManager.shared.requestSignatureHelp(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.hoverRevision == rev else { return }
                if let sig {
                    self.showHoverPopup(text: sig.formattedDisplayString(), anchorOffset: offset)
                }
            }
        }
    }

    private func showHoverPopup(text: String, anchorOffset: Int) {
        guard let hosting = hoverHostingView else { return }
        hoverState.show(text)

        textView.layoutManager.layoutLines()
        let anchorRect: NSRect
        if let r = textView.layoutManager.rectForOffset(anchorOffset) {
            anchorRect = r
        } else if let linePos = textView.layoutManager.textLineForOffset(anchorOffset) {
            anchorRect = NSRect(x: textView.edgeInsets.left, y: linePos.yPos, width: 2, height: max(18, linePos.height))
        } else {
            anchorRect = NSRect(x: textView.edgeInsets.left, y: scrollView.documentVisibleRect.origin.y + 12, width: 2, height: 18)
        }

        let bottomPoint = textView.convert(NSPoint(x: anchorRect.minX, y: anchorRect.maxY), to: self)
        let topPoint = textView.convert(NSPoint(x: anchorRect.minX, y: anchorRect.minY), to: self)

        let lineCount = max(1, text.components(separatedBy: "\n").count)
        let popupWidth: CGFloat = min(440, max(240, bounds.width - 32))
        let popupHeight: CGFloat = min(210, max(44, CGFloat(lineCount) * 16.5 + 24))

        let x = max(8, min(bottomPoint.x, max(8, bounds.width - popupWidth - 8)))
        var y = topPoint.y + 6
        if y + popupHeight > bounds.height - 8 {
            y = bottomPoint.y - popupHeight - 6
        }
        y = max(8, min(y, max(8, bounds.height - popupHeight - 8)))

        hosting.frame = NSRect(x: x, y: y, width: popupWidth, height: popupHeight)
        hosting.isHidden = false
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
    }

    func dismissHover() {
        hoverTask?.cancel()
        hoverState.dismiss()
        hoverHostingView?.isHidden = true
    }

    func goToDefinition(atOffset offset: Int) {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let fileURL = tab.url,
              let pos = lspPosition(for: offset) else {
            return
        }
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL
        let targetPane = pane

        Task { [weak workspace] in
            let locations = await LSPManager.shared.requestDefinition(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            await MainActor.run {
                guard let workspace else { return }
                guard let first = locations.first,
                      let targetURL = URL(string: first.uri),
                      targetURL.isFileURL else {
                    workspace.statusMessage = L10n("lsp.definition.notFound")
                    return
                }
                workspace.openFile(
                    url: targetURL.standardized,
                    atLine: first.range.start.line + 1,
                    atColumn: first.range.start.character + 1,
                    recordHistory: true,
                    targetPane: targetPane
                )
            }
        }
    }

    func findReferences(atOffset offset: Int) {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let pos = lspPosition(for: offset) else {
            return
        }
        let nsText = textView.textStorage.string as NSString
        let prefixRange = LocalCompletionProvider.identifierPrefixRange(in: nsText, at: min(offset + 1, nsText.length))
        let symbolName = prefixRange.length > 0 ? nsText.substring(with: prefixRange) : ""
        workspace.findReferences(for: tab, line: pos.line, character: pos.character, symbolName: symbolName)
    }

    // MARK: - Diagnostic Popover, Code Actions (Quick Fix) & Rename

    func showDiagnosticPopover(_ diagnostic: LSPDiagnostic) {
        let prefix: String
        switch diagnostic.severity {
        case .error: prefix = "Error"
        case .warning: prefix = "Warning"
        case .information: prefix = "Info"
        case .hint: prefix = "Hint"
        }
        let sourceTag = diagnostic.source.map { " [\($0)]" } ?? ""
        let text = "\(prefix)\(sourceTag): \(diagnostic.message)\n\n\(L10n("lsp.codeAction.hint"))"
        let anchor = exactNSRange(for: diagnostic.range)?.location
            ?? (textView.selectionManager.textSelections.first?.range.location ?? 0)
        showHoverPopup(text: text, anchorOffset: anchor)
    }

    func applyLSPTextEdits(tabID: UUID, edits: [LSPTextEdit]) -> Bool {
        guard currentTabID == tabID, textView.isEditable, let storage = textView.textStorage else {
            return false
        }
        guard !edits.isEmpty else { return true }

        var resolved: [(range: NSRange, newText: String, order: Int)] = []
        resolved.reserveCapacity(edits.count)
        for (idx, edit) in edits.enumerated() {
            guard let nsRange = exactNSRange(for: edit.range) else { continue }
            resolved.append((nsRange, edit.newText, idx))
        }
        guard !resolved.isEmpty else { return false }

        resolved.sort { lhs, rhs in
            if lhs.range.location != rhs.range.location {
                return lhs.range.location > rhs.range.location
            }
            if lhs.range.length != rhs.range.length {
                return lhs.range.length > rhs.range.length
            }
            return lhs.order > rhs.order
        }

        unfoldAll()
        let undoMgr = textView._undoManager
        undoMgr?.beginUndoGrouping()
        for item in resolved {
            guard item.range.location >= 0, item.range.location + item.range.length <= storage.length else {
                continue
            }
            textView.replaceCharacters(in: item.range, with: item.newText)
        }
        undoMgr?.endUndoGrouping()
        gutterView.needsDisplay = true
        scheduleViewportHighlight(debounceMs: 0)
        return true
    }

    func triggerCodeActions() {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let fileURL = tab.url,
              tab.virtualKey == nil else {
            return
        }
        let sel = textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        guard let startPos = lspPosition(for: sel.location),
              let endPos = lspPosition(for: sel.location + sel.length) else {
            return
        }

        let fileDiags = workspace.diagnostics(for: tab)
        let overlappingDiags = fileDiags.filter { diag in
            diag.range.start.line <= endPos.line && diag.range.end.line >= startPos.line
        }
        let requestRange = overlappingDiags.first?.range ?? LSPRange(start: startPos, end: endPos)
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL
        let anchorOffset = sel.location

        Task { [weak self, weak workspace] in
            let actions = await LSPManager.shared.requestCodeActions(
                url: fileURL,
                language: language,
                content: content,
                range: requestRange,
                diagnostics: overlappingDiags,
                workspaceRoot: root
            )
            await MainActor.run {
                guard let self, let workspace else { return }
                guard !actions.isEmpty else {
                    workspace.statusMessage = L10n("lsp.codeAction.none")
                    return
                }
                self.presentCodeActionsMenu(actions, anchorOffset: anchorOffset)
            }
        }
    }

    private func presentCodeActionsMenu(_ actions: [LSPCodeAction], anchorOffset: Int) {
        let menu = NSMenu(title: L10n("menu.edit.quickFix"))
        activeCodeActionMenuTargets.removeAll()
        for action in actions {
            let title = action.isPreferred ? "★ \(action.title)" : action.title
            let target = CodeActionMenuTarget { [weak self] in
                guard let edit = action.edit else { return }
                _ = self?.workspace?.applyWorkspaceEdit(edit, description: action.title)
            }
            activeCodeActionMenuTargets.append(target)
            let item = NSMenuItem(title: title, action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
            item.target = target
            menu.addItem(item)
        }

        let anchorRect = textView.layoutManager.rectForOffset(anchorOffset)
            ?? NSRect(x: textView.edgeInsets.left, y: scrollView.documentVisibleRect.origin.y + 12, width: 2, height: 18)
        let pointInSelf = textView.convert(NSPoint(x: anchorRect.minX, y: anchorRect.maxY), to: self)
        menu.popUp(positioning: nil, at: pointInSelf, in: self)
        activeCodeActionMenuTargets.removeAll()
    }

    func triggerRenameSymbol() {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let fileURL = tab.url,
              tab.virtualKey == nil else {
            return
        }
        let expectedTabID = tab.id
        let offset = textView.selectionManager.textSelections.first?.range.location ?? 0
        guard let pos = lspPosition(for: offset) else { return }

        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL
        let nsText = textView.textStorage.string as NSString
        let fallbackWordRange = LocalCompletionProvider.identifierPrefixRange(in: nsText, at: min(offset + 1, nsText.length))
        let fallbackName = fallbackWordRange.length > 0 ? nsText.substring(with: fallbackWordRange) : ""

        Task { [weak self, weak workspace] in
            let prepared = await LSPManager.shared.requestPrepareRename(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            await MainActor.run {
                guard let self, let workspace else { return }
                let initialName: String
                if let placeholder = prepared?.placeholder, !placeholder.isEmpty {
                    initialName = placeholder
                } else if let prepRange = prepared?.range,
                          let nsRange = self.exactNSRange(for: prepRange),
                          nsRange.max <= self.textView.textStorage.length {
                    initialName = (self.textView.textStorage.string as NSString).substring(with: nsRange)
                } else {
                    initialName = fallbackName
                }

                guard self.currentTabID == expectedTabID,
                      self.displayedTab?.content == content,
                      let newName = self.promptRenameNewName(initialName: initialName),
                      !newName.isEmpty,
                      newName != initialName else {
                    return
                }
                guard self.currentTabID == expectedTabID,
                      self.displayedTab?.content == content else {
                    return
                }

                Task { [weak workspace] in
                    let edit = await LSPManager.shared.requestRename(
                        url: fileURL,
                        language: language,
                        content: content,
                        line: pos.line,
                        character: pos.character,
                        newName: newName,
                        workspaceRoot: root
                    )
                    await MainActor.run {
                        guard let workspace else { return }
                        if let edit, !edit.isEmpty {
                            _ = workspace.applyWorkspaceEdit(edit, description: L10n("lsp.rename.title"))
                        } else {
                            workspace.statusMessage = L10n("lsp.rename.unavailable")
                        }
                    }
                }
            }
        }
    }

    private func promptRenameNewName(initialName: String) -> String? {
        let alert = NSAlert()
        alert.messageText = L10n("lsp.rename.title")
        alert.informativeText = L10n("lsp.rename.prompt")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L10n("lsp.rename.confirm"))
        alert.addButton(withTitle: L10n("common.cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initialName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
private final class CodeActionMenuTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

// MARK: - SwiftUI Bridge

struct HighPerformanceEditorRepresentable: NSViewRepresentable {
    @ObservedObject var workspace: WorkspaceState
    let activeTab: EditorTab?
    var pane: EditorPane = .primary

    func makeNSView(context: Context) -> HighPerformanceEditorContainerView {
        let view = HighPerformanceEditorContainerView(workspace: workspace, pane: pane)
        bindCallbacks(to: view)
        view.syncWithTab(activeTab)
        return view
    }

    func updateNSView(_ nsView: HighPerformanceEditorContainerView, context: Context) {
        bindCallbacks(to: nsView)
        nsView.syncWithTab(activeTab)
    }

    static func dismantleNSView(_ nsView: HighPerformanceEditorContainerView, coordinator: ()) {
        nsView.workspace?.unregisterEditorHandlers(for: nsView.pane)
        nsView.teardown()
    }

    private func bindCallbacks(to view: HighPerformanceEditorContainerView) {
        let handlers = EditorPaneHandlers(
            toggleComment: { [weak view] in
                view?.textView.toggleComment()
            },
            jumpToLocation: { [weak view] line, column in
                view?.jumpToLine(line, column: column)
            },
            focusEditor: { [weak view] in
                view?.focusEditor()
            },
            requestCompletion: { [weak view] in
                view?.triggerCompletion(forceShow: true)
            },
            goToDefinition: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.goToDefinition(atOffset: offset)
            },
            findReferences: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.findReferences(atOffset: offset)
            },
            showHover: { [weak view] in
                view?.showHoverAtCursor()
            },
            formatDocument: { [weak workspace] in
                workspace?.formatActiveDocument()
            },
            findMatchesChanged: { [weak view] in
                view?.applyOverlayAttributes()
            },
            highlightRange: { [weak view] range in
                view?.highlightAndScroll(to: range)
            },
            replaceText: { [weak view] range, replacement in
                view?.replaceRange(range, with: replacement)
            },
            replaceAllText: { [weak view] newText in
                view?.replaceEntireDocument(with: newText)
            },
            diagnosticsUpdated: { [weak view] in
                view?.refreshDiagnosticsOverlay()
            },
            selectNextOccurrence: { [weak view] in
                view?.textView.selectNextOccurrence()
            },
            moveLines: { [weak view] up in
                view?.textView.moveSelectedLines(up: up)
            },
            duplicateLines: { [weak view] up in
                view?.textView.duplicateSelectedLines(up: up)
            },
            deleteLines: { [weak view] in
                view?.textView.deleteSelectedLines()
            },
            insertLine: { [weak view] above in
                view?.textView.insertLine(above: above)
            },
            syncBufferExternally: { [weak view] tabID, newText in
                view?.syncExternalBufferChange(tabID: tabID, newContent: newText)
            },
            showDiagnosticPopover: { [weak view] diagnostic in
                view?.showDiagnosticPopover(diagnostic)
            },
            requestCodeActions: { [weak view] in
                view?.triggerCodeActions()
            },
            requestRename: { [weak view] in
                view?.triggerRenameSymbol()
            },
            applyTextEdits: { [weak view] tabID, edits in
                view?.applyLSPTextEdits(tabID: tabID, edits: edits) ?? false
            },
            runTestAtCursor: { [weak view] in
                view?.runSwiftTestAtCursor()
            },
            gitDiffUpdated: { [weak view] in
                view?.scheduleGitDiffHunksRefresh(debounceMs: 120)
            },
            selectedRange: { [weak view] in
                view?.textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
            },
            applySaveCleanup: { [weak view] id, text in view?.applySaveCleanup(id: id, content: text) ?? false },
            performEdit: { [weak view] command in view?.textView.performEdit(command) }
        )
        workspace.registerEditorHandlers(handlers, for: pane)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: HighPerformanceEditorContainerView,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width ?? 400,
            height: proposal.height ?? 300
        )
    }
}
