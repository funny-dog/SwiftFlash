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
    @Published var signatureHelp: LSPSignatureHelp?
    @Published var isSignatureMode: Bool = false

    func show(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismiss()
            return
        }
        signatureHelp = nil
        isSignatureMode = false
        markdownText = trimmed
        isVisible = true
    }

    func showSignature(_ help: LSPSignatureHelp) {
        signatureHelp = help
        isSignatureMode = true
        markdownText = help.formattedDisplayString()
        isVisible = true
    }

    func switchSignature(delta: Int) {
        guard let current = signatureHelp, current.signatures.count > 1 else { return }
        let next = current.switchingSignature(delta: delta)
        signatureHelp = next
        markdownText = next.formattedDisplayString()
    }

    func dismiss() {
        isVisible = false
        isSignatureMode = false
        signatureHelp = nil
        markdownText = ""
    }
}

struct HoverPopupView: View {
    @ObservedObject var state: HoverPopupState
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.isSignatureMode, let sig = state.signatureHelp, sig.signatures.count > 1 {
                HStack(spacing: 6) {
                    Button { state.switchSignature(delta: -1) } label: {
                        Image(systemName: "chevron.up").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    Text("\(sig.activeSignature + 1)/\(sig.signatures.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Button { state.switchSignature(delta: 1) } label: {
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(nsColor: ZedTheme.background).opacity(0.45))
                Divider().overlay(Color(nsColor: ZedTheme.border).opacity(0.6))
            }

            ScrollView {
                Text(renderedHoverText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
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
        // Safe plain-text rendering only: strip fenced code markers and never execute HTML or commands.
        state.markdownText
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Horizontal Scroll Policy (Smart Match Context Visibility)

enum EditorHorizontalScrollPolicy: Sendable {
    /// Computes minimal horizontal scroll origin X that keeps `matchMinX...matchMaxX` readable
    /// while preserving column-0 visibility whenever possible.
    nonisolated static func targetOriginX(
        matchMinX: CGFloat,
        matchMaxX: CGFloat,
        visibleWidth: CGFloat,
        currentOriginX: CGFloat,
        leftContextPadding: CGFloat = 36,
        rightPadding: CGFloat = 24
    ) -> CGFloat {
        guard visibleWidth > 0 else { return 0 }
        let safeMax = max(0, visibleWidth - rightPadding)
        // Entire match already fits inside column-0 viewport: keep the line start visible.
        if matchMaxX <= safeMax {
            return 0
        }
        // Already fully visible inside the current horizontal viewport.
        let safeCurrentLeft = max(0, currentOriginX) + 12
        let safeCurrentRight = max(0, currentOriginX) + safeMax
        if matchMinX >= safeCurrentLeft && matchMaxX <= safeCurrentRight {
            return max(0, currentOriginX)
        }
        // Scroll minimally right so the match fits, keeping some left context when possible.
        let desiredLeft = max(0, matchMinX - leftContextPadding)
        let minimalRightEdge = max(0, matchMaxX - safeMax)
        if matchMaxX - matchMinX > max(1, safeMax - leftContextPadding) {
            return desiredLeft
        }
        return minimalRightEdge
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
    private(set) lazy var inlineCompletion: InlineCompletionController = {
        let controller = InlineCompletionController(textView: textView)
        controller.contextProvider = { [weak self] in
            guard let self, let tab = self.displayedTab, tab.virtualKey == nil,
                  tab.language != .diff, tab.language != .markdown else { return nil }
            let name = tab.url?.lastPathComponent ?? tab.title
            return InlineCompletionController.FileContext(
                fileName: name,
                path: tab.url?.path,
                url: tab.url,
                language: tab.language.rawValue
            )
        }
        controller.isSuppressed = { [weak self] in
            guard let self else { return true }
            return self.isProgrammaticUpdate
                || self.completionState.isVisible
                || self.activeSnippetSession?.isActive == true
        }
        controller.onError = { [weak self] message in
            self?.workspace?.statusMessage = message
        }
        return controller
    }()
    private var highlightRevision: Int = 0
    private var needsHighlightAfterIME = false
    private var highlightTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?
    private var completionResolveTask: Task<Void, Never>?
    private var occurrenceTask: Task<Void, Never>?
    private var documentHighlightTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    private var completionRevision: Int = 0
    private var hoverRevision: Int = 0
    private var documentHighlightRevision: Int = 0
    private var lastHoverOffset: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var pendingCompletionInsertedString: String?
    private var activeSnippetSession: SnippetSession?
    private var isApplyingSnippetMirrors = false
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
    private let lineBlame = GitLineBlameButton()
    private var pendingIncrementalChange: LSPContentChangeEvent?
    private var pendingBookmarkEdit: (fileURL: URL, oldText: String, range: NSRange?, isFallbackDiff: Bool)?
    private var activeCodeActionMenuTargets: [CodeActionMenuTarget] = []
    private var highlightedRanges = IndexSet()
    private var approximateHighlightedRanges = IndexSet()
    private var lexicalCheckpoints = LexicalCheckpointTable()
    private var checkpointConvergenceTask: Task<Void, Never>?
    private var checkpointGeneration: Int = 0
    private var isLargeFileMode: Bool = false
    private var semanticTokensTask: Task<Void, Never>?
    private var isApplyingPreviewSyncScroll = false
    private var suppressEditorScrollBroadcastUntil: ContinuousClock.Instant?
    private var markdownScrollSyncCancellable: AnyCancellable?
    /// Exposed counter for unit tests verifying 0 storage writes when scrolling over already-highlighted lines.
    private(set) var viewportHighlightApplyCount: Int = 0

    let completionState = CompletionState()
    private var completionHostingView: NSHostingView<CompletionPopupView>?

    let hoverState = HoverPopupState()
    private var hoverHostingView: NSHostingView<HoverPopupView>?

    let inlineAIState = InlineAIChatState()
    private var inlineAIHostingView: NSHostingView<InlineAIChatPopoverView>?
    private let inlineRenameState = InlineRenameState()
    private var inlineRenameHostingView: NSHostingView<InlineRenamePopoverView>?
    private var pendingRenameContext: PendingRenameContext?

    private struct PendingRenameContext {
        let tabID: UUID
        let fileURL: URL
        let language: CodeLanguage
        let content: String
        let line: Int
        let character: Int
        let workspaceRoot: URL
        let renameVersion: UInt64
        let initialName: String
        let anchorOffset: Int
    }
    private var inlineAIPillWorkItem: DispatchWorkItem?
    private var inlineAICancellables: Set<AnyCancellable> = []
    private(set) var isTornDown: Bool = false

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
        self.textView.typingAttributes = ThemeManager.shared.editorTypingAttributes(foregroundColor: ZedTheme.plainText)
        self.textView.layoutManager.useUniformLineHeight = true
        self.textView.configureTabStops(updateStorage: false)
        self.textView.shouldSuppressCursorRects = { [weak workspace] in
            guard let workspace else { return false }
            return workspace.activeOverlay != .none
        }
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
        self.gutterView.onContextMenuForLine = { [weak self] lineIndex in
            self?.makeGutterContextMenu(forLine: lineIndex)
        }
        setupUI()
        setupObservers()
        self.completionState.onSelectionChanged = { [weak self] idx, item in
            self?.scheduleCompletionResolve(index: idx, item: item)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        highlightTask?.cancel()
        checkpointConvergenceTask?.cancel()
        completionTask?.cancel()
        completionResolveTask?.cancel()
        occurrenceTask?.cancel()
        documentHighlightTask?.cancel()
        hoverTask?.cancel()
        foldComputeTask?.cancel()
        gitDiffTask?.cancel()
        semanticTokensTask?.cancel()
        resourceBag.teardown()
    }

    func teardown() {
        isTornDown = true
        lineBlame.reset()
        highlightTask?.cancel()
        checkpointConvergenceTask?.cancel()
        completionTask?.cancel()
        completionResolveTask?.cancel()
        occurrenceTask?.cancel()
        documentHighlightTask?.cancel()
        hoverTask?.cancel()
        foldComputeTask?.cancel()
        gitDiffTask?.cancel()
        semanticTokensTask?.cancel()
        inlineAIPillWorkItem?.cancel()
        inlineAIPillWorkItem = nil
        inlineAIState.clearSession()
        inlineCompletion.dismiss()
        markdownScrollSyncCancellable?.cancel()
        markdownScrollSyncCancellable = nil
        activeSnippetSession?.cancel()
        activeSnippetSession = nil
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
        if let renameView = inlineRenameHostingView, !renameView.isHidden {
            return
        }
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

        updateTextInsets()
        textView.overscrollAmount = 0.35
        textView.selectionManager.insertionPointColor = ZedTheme.cursor
        textView.selectionManager.cursorWidth = 2.0
        textView.selectionManager.selectionBackgroundColor = ZedTheme.selectionBackground
        textView.selectionManager.selectedLineBackgroundColor = ZedTheme.activeLineBackground
        textView.selectionManager.selectedLineBorderColor = nil
        textView.selectionManager.fullWidthSelectedLineHighlight = true
        textView.selectionManager.highlightSelectedLine = true

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = !isFloating
        scrollView.contentView.drawsBackground = !isFloating
        scrollView.backgroundColor = isFloating ? .clear : ZedTheme.background
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 10, left: 0, bottom: 24, right: 0)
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

        let inlineAIPopover = InlineAIChatPopoverView(
            state: inlineAIState,
            onOpenDialog: { [weak self] intent, prompt, autoSend in
                self?.openInlineAI(intent: intent, initialPrompt: prompt, autoSend: autoSend)
            },
            onApplyCode: { [weak self] code, message in
                _ = self?.applyInlineAICode(code, from: message)
            },
            onMoveToSidebar: { [weak self] in
                self?.moveInlineAIToSidebar()
            },
            onDismiss: { [weak self] in
                guard let self else { return }
                self.inlineAIState.dismiss()
                self.window?.makeFirstResponder(self.textView)
            }
        )
        let inlineAIHosting = NSHostingView(rootView: inlineAIPopover)
        inlineAIHosting.wantsLayer = true
        inlineAIHosting.layer?.zPosition = 510
        inlineAIHosting.sizingOptions = []
        inlineAIHosting.isHidden = true
        addSubview(inlineAIHosting, positioned: .above, relativeTo: scrollView)
        self.inlineAIHostingView = inlineAIHosting

        let inlineRenamePopover = InlineRenamePopoverView(
            state: inlineRenameState,
            onSubmit: { [weak self] in
                self?.commitInlineRename() ?? true
            },
            onCancel: { [weak self] in
                self?.dismissInlineRename(restoreEditorFocus: true)
            },
            onBlur: { [weak self] in
                self?.dismissInlineRename(restoreEditorFocus: false)
            }
        )
        let inlineRenameHosting = NSHostingView(rootView: inlineRenamePopover)
        inlineRenameHosting.wantsLayer = true
        inlineRenameHosting.layer?.zPosition = 520
        inlineRenameHosting.sizingOptions = []
        inlineRenameHosting.isHidden = true
        addSubview(inlineRenameHosting, positioned: .above, relativeTo: scrollView)
        self.inlineRenameHostingView = inlineRenameHosting

        Publishers.Merge3(
            inlineAIState.$mode.map { _ in () },
            inlineAIState.$messages.map { _ in () },
            inlineAIState.$isSending.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.updateInlineAIPopoverLayout()
        }
        .store(in: &inlineAICancellables)
    }

    private func setupObservers() {
        lineBlame.editor = self
        inlineCompletion.onVisibilityChange = { [weak self] in self?.lineBlame.reposition() }
        textView.extraContextMenuEntries = { [weak self] in
            guard let self, let workspace = self.workspace,
                  let tab = self.displayedTab, tab.virtualKey == nil else { return [] }
            var entries: [FlashTextView.ContextMenuEntry] = []
            let hasSelection = (self.textView.selectionManager.textSelections.first?.range.length ?? 0) > 0
            if tab.url != nil {
                if let range = self.textView.selectionManager.textSelections.first?.range, range.length > 0 {
                    entries.append(.init(title: L10n("git.timeline.selection")) { [weak self] in
                        guard let self, self.currentTabID == tab.id else { return }
                        self.workspace?.openSelectionHistory(tab: tab, range: range, pane: self.pane)
                    })
                }
                entries.append(.init(title: L10n(workspace.showsLineBlame ? "git.timeline.hideBlame" : "git.timeline.showBlame")) { [weak workspace] in
                    workspace?.showsLineBlame.toggle()
                })
                if let id = self.lineBlame.commitID {
                    entries.append(.init(title: L10n("git.timeline.openCommit") + " " + id.prefix(8)) { [weak workspace] in
                        workspace?.openGitHistory(.commit(id))
                    })
                }
            }
            guard AIAssistantSettings.shared.chatEnabled else { return entries }
            if hasSelection {
                entries.append(.init(title: L10n("ai.palette.inlineChat")) { [weak self] in
                    self?.openInlineAI(intent: .ask, initialPrompt: nil, autoSend: false)
                })
                entries.append(.init(title: L10n("ai.palette.explain")) { [weak self] in
                    self?.openInlineAI(intent: .explain, initialPrompt: L10n("ai.chat.explainPrompt"), autoSend: true)
                })
                entries.append(.init(title: L10n("ai.palette.edit")) { [weak self] in
                    self?.openInlineAI(intent: .edit, initialPrompt: nil, autoSend: false)
                })
            }
            entries.append(.init(title: L10n("ai.palette.openChat")) { [weak workspace] in
                workspace?.showAIChat()
            })
            return entries
        }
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
                if self.isProgrammaticUpdate {
                    self.inlineCompletion.dismiss()
                } else {
                    self.inlineCompletion.scheduleRequest()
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
                let benchStart = PerformanceBenchmark.isEnabled ? DispatchTime.now().uptimeNanoseconds : 0
                self.gutterView.needsDisplay = true
                self.guides.needsDisplay = true
                self.scheduleSelectionMatches()
                // Stored in non-@Published tab view state so scrolling causes zero SwiftUI redraws.
                if !self.isProgrammaticUpdate, let tabID = self.currentTabID {
                    self.workspace?.updateTabScroll(tabID: tabID, y: self.scrollView.documentVisibleRect.origin.y)
                }
                self.updateHorizontalScrollIndicator()
                self.lineBlame.reposition()
                self.broadcastMarkdownScrollIfNeeded()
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
                if self.inlineAIState.mode == .pill {
                    self.inlineAIPillWorkItem?.cancel()
                    self.inlineAIState.dismiss()
                } else if self.inlineAIState.mode == .dialog {
                    self.positionInlineAIView()
                }
                if self.inlineRenameState.isVisible {
                    self.positionInlineRenameView()
                }
                if PerformanceBenchmark.isEnabled {
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- benchStart) / 1_000_000.0
                    PerformanceBenchmark.recordScrollFrame(durationMs: elapsedMs)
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
                self.inlineCompletion.selectionChanged()
                if self.textView.selectionManager.textSelections.count > 1 {
                    self.dismissCompletion()
                }
                self.updateCursorStatus()
                self.handleSelectionChangeForInlineAI()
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
                if let inlineHost = self.inlineAIHostingView, !inlineHost.isHidden {
                    if !inlineHost.frame.contains(ptInContainer) {
                        self.inlineAIPillWorkItem?.cancel()
                        if self.inlineAIState.mode == .dialog {
                            self.inlineAIState.dismiss()
                        } else if self.inlineAIState.mode == .pill {
                            self.inlineAIState.dismiss()
                        }
                    }
                }
                if let renameHost = self.inlineRenameHostingView, !renameHost.isHidden {
                    if !renameHost.frame.contains(ptInContainer) {
                        self.dismissInlineRename(restoreEditorFocus: false)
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
                if self.inlineAIState.mode == .dialog, Int(event.keyCode) == 53,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                    self.inlineAIState.dismiss()
                    window.makeFirstResponder(self.textView)
                    return nil
                }
                return event
            }

            // AppKit sets .function and .numericPad on arrow keys, even on a laptop keyboard.
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if self.inlineAIState.mode == .pill,
               modifiers.isDisjoint(with: [.command, .control, .option]) {
                self.inlineAIPillWorkItem?.cancel()
                self.inlineAIState.dismiss()
            }
            if self.inlineAIState.mode == .dialog, Int(event.keyCode) == 53, modifiers.isEmpty {
                self.inlineAIState.dismiss()
                return nil
            }
            let isVerticalArrow = event.keyCode == 125 || event.keyCode == 126
            if isVerticalArrow && modifiers.contains(.option) {
                self.dismissCompletion()
                self.dismissHover()
            }
            // Signature help overload switching with Up/Down when visible
            if self.hoverState.isVisible && self.hoverState.isSignatureMode && !self.completionState.isVisible,
               let sig = self.hoverState.signatureHelp, sig.signatures.count > 1,
               modifiers.isEmpty {
                if Int(event.keyCode) == 126 {
                    self.hoverState.switchSignature(delta: -1)
                    return nil
                }
                if Int(event.keyCode) == 125 {
                    self.hoverState.switchSignature(delta: 1)
                    return nil
                }
            }
            if self.hoverState.isVisible && Int(event.keyCode) == 53 {
                self.dismissHover()
                return nil
            }
            if self.hoverState.isVisible && !self.hoverState.isSignatureMode {
                self.dismissHover()
            }

            // Inline AI ghost text: Tab accepts, Esc dismisses.
            if self.inlineCompletion.isShowingSuggestion {
                if Int(event.keyCode) == 48, modifiers.isEmpty, self.inlineCompletion.accept() {
                    return nil
                }
                if Int(event.keyCode) == 53, modifiers.isEmpty {
                    self.inlineCompletion.dismiss()
                    return nil
                }
            }

            // Completion popup navigation & acceptance
            if self.completionState.isVisible {
                switch Int(event.keyCode) {
                case 126 where modifiers.isEmpty: // Up
                    self.completionState.moveUp()
                    return nil
                case 125 where modifiers.isEmpty: // Down
                    self.completionState.moveDown()
                    return nil
                case 53: // ESC
                    self.dismissCompletion()
                    return nil
                case 123, 124, 125, 126, 115, 119, 116, 121: // Modified arrows, Home, End, PageUp, PageDown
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

            // Active snippet session navigation: Tab / Shift+Tab / Esc
            if let snippet = self.activeSnippetSession, snippet.isActive {
                if Int(event.keyCode) == 53 && modifiers.isEmpty {
                    snippet.cancel()
                    self.activeSnippetSession = nil
                    self.clearSnippetEmphases()
                    return nil
                }
                if Int(event.keyCode) == 48 && !modifiers.contains(.command) && !modifiers.contains(.control) && !modifiers.contains(.option) {
                    let target = modifiers.contains(.shift) ? snippet.retreat() : snippet.advance()
                    if let target, let storage = self.textView.textStorage {
                        let safeLoc = max(0, min(target.location, storage.length))
                        let safeLen = max(0, min(target.length, storage.length - safeLoc))
                        self.textView.selectionManager.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
                        self.textView.scrollToRange(NSRange(location: safeLoc, length: safeLen), center: false)
                    }
                    if snippet.isActive {
                        self.updateSnippetEmphases()
                    } else {
                        self.activeSnippetSession = nil
                        self.clearSnippetEmphases()
                    }
                    return nil
                }
            }

            // The main menu owns configurable shortcuts. Keep the alternate completion trigger.
            if Int(event.keyCode) == 53 && modifiers == [.option] {
                self.triggerCompletion(forceShow: true)
                return nil
            }

            if event.keyCode == 53, modifiers.isEmpty, self.textView.reduceToSingleSelection() {
                return nil
            }

            // Option+Up (126) / Option+Down (125): Move lines; Option+Shift+Up/Down: Duplicate lines
            if isVerticalArrow {
                let isUp = event.keyCode == 126
                if modifiers == [.command, .option] {
                    self.textView.addAdjacentSelection(up: isUp)
                    return nil
                }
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
        Publishers.MergeMany([
            tm.$currentThemeID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$activeThemePluginID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$editorFontFamily.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$editorFontWeight.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$enableFontLigatures.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$italicComments.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$editorFontSize.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$lineHeightMultiplier.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            tm.$windowLayoutStyle.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ])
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

        if let workspace {
            markdownScrollSyncCancellable = workspace.markdownScrollSync
                .receive(on: DispatchQueue.main)
                .sink { [weak self] signal in
                    self?.handleIncomingMarkdownScrollSync(signal)
                }
        }
    }

    private func updateHorizontalScrollIndicator() {
        guard let workspace else { return }
        guard !workspace.isSplitEditorActive || workspace.focusedEditorPane == pane else { return }
        let scrolled = !textView.wrapLines && scrollView.documentVisibleRect.origin.x > 8
        if workspace.editorStatus.isHorizontallyScrolled != scrolled {
            workspace.editorStatus.isHorizontallyScrolled = scrolled
        }
    }

    func currentTopVisibleLineNumber() -> Int? {
        var visible = textView.layoutManager.visibleLines()
        guard let firstLine = visible.next() else { return nil }
        return max(1, firstLine.index + 1)
    }

    private func broadcastMarkdownScrollIfNeeded() {
        guard !isApplyingPreviewSyncScroll,
              !isProgrammaticUpdate,
              currentLanguage == .markdown,
              ThemeManager.shared.editing.markdownPreviewSyncScroll,
              let workspace,
              let tab = displayedTab,
              !tab.isMarkdownPreview else {
            return
        }
        if let until = suppressEditorScrollBroadcastUntil, ContinuousClock.now < until {
            return
        }
        let sourceKey = workspace.markdownSourceKeyForTab(tab)
        guard workspace.isSplitShowingMarkdownPair(sourceKey: sourceKey) else { return }
        var visible = textView.layoutManager.visibleLines()
        guard let firstLine = visible.next() else { return }
        let visibleTop = scrollView.documentVisibleRect.origin.y
        let frac: Double
        if firstLine.height > 0 {
            frac = min(1, max(0, Double((visibleTop - firstLine.yPos) / firstLine.height)))
        } else {
            frac = 0
        }
        workspace.markdownScrollSync.send(.init(
            sourceKey: sourceKey,
            origin: .editor,
            line: max(1, firstLine.index + 1),
            fractionWithinLine: frac,
            force: false
        ))
    }

    private func handleIncomingMarkdownScrollSync(_ signal: WorkspaceState.MarkdownScrollSyncSignal) {
        guard signal.origin == .preview,
              let workspace,
              let tab = displayedTab,
              !tab.isMarkdownPreview,
              tab.language == .markdown else {
            return
        }
        guard signal.force || ThemeManager.shared.editing.markdownPreviewSyncScroll else { return }
        let sourceKey = workspace.markdownSourceKeyForTab(tab)
        guard sourceKey == signal.sourceKey else { return }
        scrollToSourceLine(signal.line, moveCursor: false)
    }

    func scrollToSourceLine(_ lineNumber: Int, moveCursor: Bool = false) {
        let zeroBased = max(0, lineNumber - 1)
        guard let linePos = textView.layoutManager.textLineForIndex(zeroBased) else { return }
        isApplyingPreviewSyncScroll = true
        suppressEditorScrollBroadcastUntil = ContinuousClock.now.advanced(by: .milliseconds(180))
        let maxY = max(-scrollView.contentInsets.top, textView.frame.height - scrollView.documentVisibleRect.height)
        let targetY = min(maxY, max(-scrollView.contentInsets.top, linePos.yPos - 12))
        let currentX = textView.wrapLines ? 0 : scrollView.documentVisibleRect.origin.x
        scrollView.contentView.scroll(to: NSPoint(x: currentX, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if moveCursor {
            let targetRange = NSRange(location: min(linePos.range.location, textView.textStorage.length), length: 0)
            textView.selectionManager.setSelectedRange(targetRange)
            gutterView.needsDisplay = true
        }
        isApplyingPreviewSyncScroll = false
    }

    func scrollToHorizontalOrigin() {
        let currentY = scrollView.documentVisibleRect.origin.y
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: currentY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateHorizontalScrollIndicator()
    }

    // Add roughly one em to the gutter's 21 pt fold/indicator slot.
    private func updateTextInsets() {
        let insets = HorizontalEdgeInsets(left: min(20, textView.font.pointSize), right: 32)
        if textView.edgeInsets != insets { textView.edgeInsets = insets }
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

        let typingAttrs = ThemeManager.shared.editorTypingAttributes(foregroundColor: ZedTheme.plainText)
        textView.typingAttributes = typingAttrs
        textView.font = newFont
        updateTextInsets()
        textView.textColor = ZedTheme.plainText
        textView.lineHeight = newLineHeight
        textView.configureTabStops(updateStorage: true)
        guides.needsDisplay = true

        textView.selectionManager.insertionPointColor = ZedTheme.cursor
        textView.selectionManager.cursorWidth = 2.0
        textView.selectionManager.selectionBackgroundColor = ZedTheme.selectionBackground
        textView.selectionManager.selectedLineBackgroundColor = ZedTheme.activeLineBackground
        textView.selectionManager.selectedLineBorderColor = nil
        textView.selectionManager.fullWidthSelectedLineHighlight = true

        if let storage = textView.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            let ligatureValue = ThemeManager.shared.enableFontLigatures ? 1 : 0
            storage.beginEditing()
            storage.addAttribute(.font, value: newFont, range: fullRange)
            storage.addAttribute(.foregroundColor, value: ZedTheme.plainText, range: fullRange)
            storage.addAttribute(.ligature, value: ligatureValue, range: fullRange)
            storage.endEditing()
        }

        textView.layoutManager.renderDelegate = textView.layoutManager.renderDelegate
        invisibleCharactersDelegate.markNeedsRefresh()
        textView.layoutManager.setNeedsLayout()
        textView.updateFrameIfNeeded()
        textView.layoutManager.layoutLines()
        textView.selectionManager.updateSelectionViews(force: true)
        textView.needsLayout = true
        textView.needsDisplay = true

        scheduleSelectionMatches()
        gutterView.updateFontSize(ThemeManager.shared.editorFontSize)
        gutterView.invalidateLineNumberCache()
        updateGutterWidthIfNeeded()
        gutterView.needsDisplay = true
        highlightedRanges.removeAll()
        scheduleViewportHighlight(debounceMs: 0)
    }

    var displayedTab: EditorTab? {
        guard let workspace, let currentTabID else { return nil }
        return workspace.openTabs.first { $0.id == currentTabID }
    }

    func syncExternalBufferChange(tabID: UUID, newContent: String) {
        guard currentTabID == tabID else { return }
        let oldContent = textView.string
        guard let patch = ExternalBufferSyncDiff.compute(from: oldContent, to: newContent) else { return }
        let savedSel = textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        isProgrammaticUpdate = true
        if patch.isFullDocumentFallback {
            unfoldAll()
        } else {
            unfoldOverlapping(patch.replaceRange)
        }
        // Apply boundary-safe incremental diff inside its own undo group so undo semantics & layout
        // stay intact without re-initializing the editor or merging with local typing groups.
        let undoMgr = textView._undoManager
        undoMgr?.beginUndoGrouping()
        textView.replaceCharacters(in: patch.replaceRange, with: patch.replacement, skipUpdateSelection: true)
        undoMgr?.endUndoGrouping()

        // Verify byte/scalar identity after incremental patch; if anything diverged, fall back
        // to an undo-preserving full-document replacement without re-initializing the editor.
        var invalidatedOffset = patch.isFullDocumentFallback ? 0 : patch.replaceRange.location
        if textView.isEditable,
           !DocumentPolicy.identical(textView.string, newContent),
           let storage = textView.textStorage {
            unfoldAll()
            undoMgr?.beginUndoGrouping()
            textView.replaceCharacters(
                in: NSRange(location: 0, length: storage.length),
                with: newContent,
                skipUpdateSelection: true
            )
            undoMgr?.endUndoGrouping()
            invalidatedOffset = 0
        }

        clampAllEmphasesToStorageLength()
        let safeRange = ExternalBufferSyncDiff.safeSelectionRange(savedSel, in: textView.string)
        textView.selectionManager.setSelectedRange(safeRange)
        isProgrammaticUpdate = false
        if workspace?.findState.isFindBarVisible == true,
           (workspace?.isSplitEditorActive != true || workspace?.focusedEditorPane == pane) {
            workspace?.recomputeFindMatches()
        }
        gutterView.needsDisplay = true
        invalidateHighlightCache(fromUTF16Offset: invalidatedOffset)
        scheduleViewportHighlight(debounceMs: 12)
    }

    private func updateEditingOptions() {
        let options = ThemeManager.shared.editing
        guides.isHidden = !options.guides || isLargeFileMode
        guides.needsDisplay = true
        let desiredWrap = workspace?.effectiveWordWrap ?? options.wrap
        let wrap = desiredWrap && !isLargeFileMode
        let style: NSScroller.Style = workspace?.isSplitEditorActive == true && !wrap ? .legacy : NSScroller.preferredScrollerStyle
        if scrollView.scrollerStyle != style { scrollView.scrollerStyle = style }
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
        updateHorizontalScrollIndicator()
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
        defer { lineBlame.update() }
        guard let tab else {
            if let oldID = currentTabID, let existingUndo = textView._undoManager {
                tabUndoManagers[oldID] = existingUndo
            }
            highlightRevision &+= 1
            highlightTask?.cancel()
            semanticTokensTask?.cancel()
            gitDiffTask?.cancel()
            foldComputeTask?.cancel()
            occurrenceTask?.cancel()
            documentHighlightTask?.cancel()
            dismissCompletion()
            dismissHover()
            dismissInlineRename(restoreEditorFocus: false)
            inlineAIPillWorkItem?.cancel()
            inlineAIPillWorkItem = nil
            inlineAIState.dismiss()
            inlineCompletion.dismiss()
            if workspace?.openTabs.isEmpty == true {
                tabUndoManagers.removeAll()
                undoRevisions.removeAll()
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
            if currentTabID == tab.id { textView.configureTabStops(updateStorage: true) }
            guides.needsDisplay = true
        }

        if currentTabID == tab.id, currentTabURL != tab.url, DocumentPolicy.identical(textView.string, tab.content) {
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
            highlightRevision &+= 1
            highlightTask?.cancel()
            gitDiffTask?.cancel()
            foldComputeTask?.cancel()
            occurrenceTask?.cancel()
            documentHighlightTask?.cancel()
            dismissCompletion()
            dismissHover()
            dismissInlineRename(restoreEditorFocus: false)
            inlineAIPillWorkItem?.cancel()
            inlineAIPillWorkItem = nil
            inlineAIState.dismiss()
            inlineCompletion.dismiss()
            // setText posts selection notifications using the previous document's offsets.
            let savedRange = workspace?.selectedRange(for: tab.id) ?? NSRange(location: 0, length: 0)
            let savedY = workspace?.scrollOffsetY(for: tab.id) ?? 0
            currentTabID = tab.id
            currentTabURL = tab.url
            currentReloadRevision = tab.externalReloadRevision
            currentLanguage = tab.language
            isLargeFileMode = tab.isLargeFileMode
            semanticTokensTask?.cancel()
            isProgrammaticUpdate = true
            textView.currentLanguage = tab.language
            textView.customLineCommentPrefix = CustomLanguageRegistry.shared.config(forURL: tab.url)?.lineComment
            textView.typingAttributes = ThemeManager.shared.editorTypingAttributes(foregroundColor: ZedTheme.plainText)
            textView.configureTabStops(updateStorage: false)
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
                jumpToLine(jumpLine, column: tab.pendingJumpColumn, matchLength: tab.pendingJumpLength)
                workspace?.clearPendingJump(for: tab.id)
            } else {
                let safeLoc = min(savedRange.location, textView.textStorage.length)
                let safeLen = min(savedRange.length, max(0, textView.textStorage.length - safeLoc))
                textView.selectionManager.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
                let targetY = savedY == 0 ? -scrollView.contentInsets.top : savedY
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            updateHorizontalScrollIndicator()

            isProgrammaticUpdate = false
            dismissCompletion()
            dismissHover()
            activeSnippetSession?.cancel()
            activeSnippetSession = nil
            clearSnippetEmphases()
            documentHighlightTask?.cancel()
            textView.emphasisManager?.removeEmphases(for: "lsp-doc-highlight")
            if workspace?.findState.isFindBarVisible == true,
               (workspace?.isSplitEditorActive != true || workspace?.focusedEditorPane == pane) {
                let cursor = textView.selectionManager.textSelections.first?.range.location ?? 0
                workspace?.findState.recomputeMatches(in: tab.content, tabID: tab.id, contentVersion: tab.contentVersion, cursorLocation: cursor)
            }
            refreshDiagnosticsOverlay()
            syncBookmarksToGutter()
            applyOverlayAttributes()
            updateGutterWidthIfNeeded()
            gutterView.needsDisplay = true
            updateCursorStatus()
            highlightedRanges.removeAll()
            approximateHighlightedRanges.removeAll()
            checkpointConvergenceTask?.cancel()
            checkpointGeneration &+= 1
            foldableRanges = []
            detectedSwiftTests = []
            gutterView.foldableLineStarts = []
            gutterView.runnableTestLines = []
            if !isLargeFileMode {
                let nsContent = tab.content as NSString
                lexicalCheckpoints = Self.makeInitialCheckpoints(for: nsContent, language: tab.language)
                scheduleCheckpointConvergenceIfNeeded(language: tab.language)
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
            if PerformanceBenchmark.isAutoScrollEnabled && tab.virtualKey == nil {
                scheduleBenchAutoScrollIfNeeded()
            }
        } else {
            if currentTabURL != tab.url {
                currentTabURL = tab.url
                textView.customLineCommentPrefix = CustomLanguageRegistry.shared.config(forURL: tab.url)?.lineComment
                syncBookmarksToGutter()
                scheduleGitDiffHunksRefresh()
            }
            if isLargeFileMode != tab.isLargeFileMode {
                isLargeFileMode = tab.isLargeFileMode
                scheduleSelectionMatches()
                highlightRevision &+= 1
                highlightTask?.cancel()
                checkpointConvergenceTask?.cancel()
                checkpointGeneration &+= 1
                semanticTokensTask?.cancel()
                documentHighlightTask?.cancel()
                highlightedRanges.removeAll()
                approximateHighlightedRanges.removeAll()
                if isLargeFileMode {
                    dismissCompletion()
                    dismissHover()
                    unfoldAll()
                    foldComputeTask?.cancel()
                    foldableRanges = []
                    detectedSwiftTests = []
                    gutterView.foldableLineStarts = []
                    gutterView.runnableTestLines = []
                    lexicalCheckpoints = LexicalCheckpointTable()
                } else {
                    lexicalCheckpoints = Self.makeInitialCheckpoints(for: tab.content as NSString, language: tab.language)
                    scheduleCheckpointConvergenceIfNeeded(language: tab.language)
                    scheduleFoldableRangesRecompute(debounceMs: 0)
                    scheduleViewportHighlight(debounceMs: 0)
                }
                scheduleGitDiffHunksRefresh()
            }
            if languageChanged {
                currentLanguage = tab.language
                textView.currentLanguage = tab.language
                highlightedRanges.removeAll()
                approximateHighlightedRanges.removeAll()
                checkpointConvergenceTask?.cancel()
                checkpointGeneration &+= 1
                if !isLargeFileMode, let str = textView.textStorage?.string {
                    lexicalCheckpoints = Self.makeInitialCheckpoints(for: str as NSString, language: tab.language)
                    scheduleCheckpointConvergenceIfNeeded(language: tab.language)
                    scheduleViewportHighlight(debounceMs: 0)
                }
            }
            if let pendingLine = tab.pendingJumpLine {
                jumpToLine(pendingLine, column: tab.pendingJumpColumn, matchLength: tab.pendingJumpLength)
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

    func jumpToLine(_ lineNumber: Int, column: Int? = nil, matchLength: Int? = nil) {
        let zeroBased = max(0, lineNumber - 1)
        if let linePos = textView.layoutManager.textLineForIndex(zeroBased) {
            let storageLen = textView.textStorage.length
            let lineEnd = min(linePos.range.location + linePos.range.length, storageLen)
            let colOffset = max(0, (column ?? 1) - 1)
            let startOffset = min(linePos.range.location + colOffset, max(linePos.range.location, lineEnd))
            let selLength: Int
            if let matchLength, matchLength > 0 {
                selLength = min(matchLength, max(0, storageLen - startOffset))
            } else {
                selLength = 0
            }
            let targetRange = NSRange(location: min(startOffset, storageLen), length: selLength)
            textView.selectionManager.setSelectedRange(targetRange)

            textView.layoutManager.layoutLines()
            let visible = scrollView.documentVisibleRect
            let startRect = textView.layoutManager.rectForOffset(targetRange.location)
                ?? NSRect(x: textView.edgeInsets.left, y: linePos.yPos, width: 2, height: max(16, linePos.height))
            let endRect: NSRect
            if selLength > 0 {
                endRect = textView.layoutManager.rectForOffset(min(storageLen, targetRange.location + selLength)) ?? startRect
            } else {
                endRect = startRect
            }
            let matchMinX = min(startRect.minX, endRect.minX)
            let matchMaxX = max(startRect.maxX, endRect.maxX)

            let targetY: CGFloat
            if startRect.minY >= visible.minY && startRect.maxY <= visible.maxY {
                targetY = visible.origin.y
            } else {
                targetY = max(-scrollView.contentInsets.top, startRect.midY - visible.height / 2)
            }
            let targetX: CGFloat
            if textView.wrapLines {
                targetX = 0
            } else {
                targetX = EditorHorizontalScrollPolicy.targetOriginX(
                    matchMinX: matchMinX,
                    matchMaxX: matchMaxX,
                    visibleWidth: visible.width,
                    currentOriginX: visible.origin.x
                )
            }
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            gutterView.needsDisplay = true
            updateHorizontalScrollIndicator()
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

    @discardableResult
    func replaceRange(_ range: NSRange, with replacement: String) -> Bool {
        guard !isTornDown,
              textView.isEditable,
              let storage = textView.textStorage,
              AICodeText.isValidUTF16Range(range, in: storage.string as NSString) else {
            return false
        }
        unfoldOverlapping(range)
        textView.replaceCharacters(in: range, with: replacement)
        return true
    }

    func applyVerifiedReplacement(
        tabID: UUID,
        expectedVersion: UInt64,
        range: NSRange,
        expectedOriginal: String,
        replacement: String
    ) -> Bool {
        guard !isTornDown,
              let tab = displayedTab,
              tab.id == tabID,
              tab.virtualKey == nil,
              !tab.isReadOnlyOnDisk,
              tab.contentVersion == expectedVersion,
              textView.isEditable,
              let storage = textView.textStorage else {
            return false
        }
        let ns = storage.string as NSString
        guard AICodeText.isValidUTF16Range(range, in: ns),
              DocumentPolicy.identical(ns.substring(with: range), expectedOriginal) else {
            return false
        }
        return replaceRange(range, with: replacement)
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
        guard !isLargeFileMode, let workspace,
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

    func syncBookmarksToGutter() {
        guard let workspace, let tab = displayedTab, tab.virtualKey == nil else {
            gutterView.bookmarkedLines = []
            return
        }
        gutterView.bookmarkedLines = workspace.bookmarkedLines(for: tab.url)
    }

    private func makeGutterContextMenu(forLine lineIndex: Int) -> NSMenu? {
        guard let workspace,
              let tab = displayedTab,
              tab.virtualKey == nil,
              let fileURL = tab.url,
              workspace.hasWorkspaceOpen,
              workspace.normalizedWorkspaceRelativePath(for: fileURL) != nil else {
            return nil
        }
        let lineNumber = max(1, lineIndex + 1)
        let isBookmarked = workspace.isLineBookmarked(url: fileURL, line: lineNumber)
        let menu = NSMenu(title: L10n("bookmarks.title"))
        activeCodeActionMenuTargets.removeAll()

        let toggleTitle = isBookmarked
            ? L10n("bookmarks.gutter.removeFormat", lineNumber)
            : L10n("bookmarks.gutter.addFormat", lineNumber)
        let toggleTarget = CodeActionMenuTarget { [weak workspace] in
            workspace?.toggleBookmark(at: fileURL, line: lineNumber)
        }
        activeCodeActionMenuTargets.append(toggleTarget)
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        toggleItem.target = toggleTarget
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem.separator())

        let hasBookmarks = !workspace.projectBookmarks.isEmpty
        let nextTarget = CodeActionMenuTarget { [weak workspace] in
            workspace?.jumpToAdjacentBookmark(next: true)
        }
        activeCodeActionMenuTargets.append(nextTarget)
        let nextItem = NSMenuItem(title: L10n("bookmarks.next"), action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        nextItem.target = nextTarget
        nextItem.isEnabled = hasBookmarks
        menu.addItem(nextItem)

        let prevTarget = CodeActionMenuTarget { [weak workspace] in
            workspace?.jumpToAdjacentBookmark(next: false)
        }
        activeCodeActionMenuTargets.append(prevTarget)
        let prevItem = NSMenuItem(title: L10n("bookmarks.previous"), action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        prevItem.target = prevTarget
        prevItem.isEnabled = hasBookmarks
        menu.addItem(prevItem)

        let listTarget = CodeActionMenuTarget { [weak workspace] in
            workspace?.toggleOverlay(.bookmarks)
        }
        activeCodeActionMenuTargets.append(listTarget)
        let listItem = NSMenuItem(title: L10n("bookmarks.list"), action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
        listItem.target = listTarget
        menu.addItem(listItem)

        return menu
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
            if !isProgrammaticUpdate, let fileURL = currentTabURL, !gutterView.bookmarkedLines.isEmpty {
                pendingBookmarkEdit = (
                    fileURL: fileURL,
                    oldText: textView.string,
                    range: (isUndoOrRedo || isMultiCursor) ? nil : range,
                    isFallbackDiff: isUndoOrRedo || isMultiCursor
                )
            } else {
                pendingBookmarkEdit = nil
            }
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
            guard !isProgrammaticUpdate, !isApplyingSnippetMirrors else {
                pendingIncrementalChange = nil
                pendingBookmarkEdit = nil
                return
            }
            let bookmarkEdit = pendingBookmarkEdit
            pendingBookmarkEdit = nil
            var incremental = pendingIncrementalChange
            pendingIncrementalChange = nil
            let isUndoOrRedo = (textView.undoManager?.isUndoing == true) || (textView.undoManager?.isRedoing == true)
            if isUndoOrRedo {
                activeSnippetSession?.cancel()
                activeSnippetSession = nil
                clearSnippetEmphases()
            } else if let snippet = activeSnippetSession, snippet.isActive, let storage = textView.textStorage {
                let mirrorEdits = snippet.handleUserEdit(
                    editedRange: range,
                    insertedText: string,
                    fullTextAfterEdit: storage.string
                )
                if !mirrorEdits.isEmpty {
                    // One ranged change cannot represent edits at multiple snippet stops.
                    incremental = nil
                    isApplyingSnippetMirrors = true
                    isProgrammaticUpdate = true
                    let savedSel = textView.selectionManager.textSelections.first?.range
                    var cursorDelta = 0
                    for m in mirrorEdits {
                        guard m.range.location >= 0, m.range.location + m.range.length <= storage.length else { continue }
                        textView.replaceCharacters(in: m.range, with: m.replacement, skipUpdateSelection: true)
                        if let sel = savedSel, m.range.location + m.range.length <= sel.location {
                            cursorDelta += (m.replacement as NSString).length - m.range.length
                        }
                    }
                    if let sel = savedSel {
                        let newLoc = max(0, min(sel.location + cursorDelta, storage.length))
                        let newLen = max(0, min(sel.length, storage.length - newLoc))
                        textView.selectionManager.setSelectedRange(NSRange(location: newLoc, length: newLen))
                    }
                    isProgrammaticUpdate = false
                    isApplyingSnippetMirrors = false
                }
                if snippet.isActive {
                    updateSnippetEmphases()
                } else {
                    activeSnippetSession = nil
                    clearSnippetEmphases()
                }
            }
            clampAllEmphasesToStorageLength()
            if let bookmarkEdit, let workspace {
                if bookmarkEdit.isFallbackDiff || bookmarkEdit.range == nil {
                    workspace.adjustBookmarksForContentDiff(
                        in: bookmarkEdit.fileURL,
                        from: bookmarkEdit.oldText,
                        to: textView.string
                    )
                } else if let editRange = bookmarkEdit.range {
                    workspace.adjustBookmarksForEdit(
                        in: bookmarkEdit.fileURL,
                        oldText: bookmarkEdit.oldText,
                        editedRange: editRange,
                        replacement: string
                    )
                }
            }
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
            lineBlame.update()
            invalidateHighlightCache(fromUTF16Offset: range.location)
            scheduleFoldableRangesRecompute(debounceMs: 180)
            scheduleViewportHighlight(debounceMs: 18)
            let isLikelyPasteOrBulk = (string as NSString).length > 1
            if !isUndoOrRedo && !isLikelyPasteOrBulk && !textView.hasMarkedText() {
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
        for groupID in ["selection-matches", "lsp-diagnostics", "lsp-doc-highlight", "lsp-snippet-stops", "find-matches", "bracket-pair"] {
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
        defer { lineBlame.update() }
        gutterView.updateSelection()
        guides.needsDisplay = true
        let sel = textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
        let offset = min(sel.location, textView.textStorage.length)
        if let linePos = textView.layoutManager.textLineForOffset(offset) {
            let lineNum = linePos.index + 1
            let colNum = max(1, offset - linePos.range.location + 1)
            if let tabID = currentTabID {
                let last = sel.length > 0 ? textView.layoutManager.textLineForOffset(
                    min(NSMaxRange(sel) - 1, textView.textStorage.length))?.index : nil
                workspace?.updateTabCursor(tabID: tabID, line: lineNum, column: colNum, range: sel, pane: pane,
                                           selectedLines: last.map { max(1, $0 - linePos.index + 1) } ?? 0)
            } else {
                workspace?.updateActiveTabCursor(line: lineNum, column: colNum, range: sel)
            }
        } else {
            if let tabID = currentTabID {
                workspace?.updateTabCursor(tabID: tabID, line: 1, column: 1, range: sel, pane: pane)
            } else {
                workspace?.updateActiveTabCursor(line: 1, column: 1, range: sel)
            }
        }
        updateBracketPairEmphasis(at: offset)
        // Dismiss signature help if cursor left the enclosing call arguments.
        if hoverState.isVisible && hoverState.isSignatureMode, let storage = textView.textStorage {
            if !CallContextDetector.isInsideCallArguments(in: storage.string, atUTF16Offset: offset, language: textView.currentLanguage) {
                dismissHover()
            }
        }
        scheduleSelectionMatches()
        scheduleDocumentHighlight(at: offset)
    }

    private func updateSnippetEmphases() {
        guard let emphasisManager = textView.emphasisManager,
              let storage = textView.textStorage,
              let snippet = activeSnippetSession, snippet.isActive else {
            clearSnippetEmphases()
            return
        }
        let full = NSRange(location: 0, length: storage.length)
        let color = ZedTheme.function.withAlphaComponent(0.20)
        let emphases = snippet.activeRanges.compactMap { range -> Emphasis? in
            guard let clamped = range.intersection(full), clamped.length > 0 else { return nil }
            return Emphasis(range: clamped, style: .outline(color: color, fill: true), flash: false, inactive: false, selectInDocument: false)
        }
        emphasisManager.replaceEmphases(emphases, for: "lsp-snippet-stops")
        emphasisManager.updateLayerBackgrounds()
    }

    private func clearSnippetEmphases() {
        textView.emphasisManager?.removeEmphases(for: "lsp-snippet-stops")
    }

    /// Highlight matching selections without an LSP. Limit work to the viewport, and skip
    /// transient selections while dragging, composing text or searching.
    private func scheduleSelectionMatches() {
        occurrenceTask?.cancel()
        let selections = textView.selectionManager.textSelections
        guard !isLargeFileMode, !textView.hasMarkedText(), workspace?.findState.isFindBarVisible != true,
              let range = selections.first?.range, (1...128).contains(range.length),
              selections.count <= 100, NSMaxRange(range) <= textView.textStorage.length else {
            if textView.emphasisManager?.getEmphases(for: "selection-matches").isEmpty == false {
                textView.emphasisManager?.removeEmphases(for: "selection-matches")
            }
            return
        }
        occurrenceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            guard let self, !isTornDown, let manager = textView.emphasisManager else { return }
            let matches = textView.visibleSelectionMatches()
            if matches.isEmpty {
                manager.removeEmphases(for: "selection-matches")
                return
            }
            let color = ZedTheme.function.withAlphaComponent(ZedTheme.isDark ? 0.19 : 0.14)
            manager.replaceEmphases(matches.map {
                Emphasis(range: $0, style: .outline(color: color, fill: true), flash: false,
                         inactive: false, selectInDocument: false)
            }, for: "selection-matches")
            manager.updateLayerBackgrounds()
        }
    }

    private func scheduleDocumentHighlight(at offset: Int) {
        documentHighlightTask?.cancel()
        documentHighlightRevision &+= 1
        let rev = documentHighlightRevision
        guard !isLargeFileMode,
              textView.selectionManager.textSelections.count == 1,
              textView.selectionManager.textSelections.first?.range.length == 0,
              let workspace,
              workspace.isProductionDefaults,
              let tab = displayedTab,
              tab.virtualKey == nil,
              let fileURL = tab.url,
              let pos = lspPosition(for: offset) else {
            textView.emphasisManager?.removeEmphases(for: "lsp-doc-highlight")
            return
        }
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL
        let expectedTabID = tab.id

        let highlightVersion = tab.contentVersion
        documentHighlightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            let highlights = await LSPManager.shared.requestDocumentHighlights(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.documentHighlightRevision == rev,
                      self.currentTabID == expectedTabID,
                      self.displayedTab?.contentVersion == highlightVersion,
                      let emphasisManager = self.textView.emphasisManager else {
                    return
                }
                guard !highlights.isEmpty else {
                    emphasisManager.removeEmphases(for: "lsp-doc-highlight")
                    return
                }
                var emphases: [Emphasis] = []
                for h in highlights.prefix(100) {
                    guard let range = self.nsRange(for: h.range), range.length > 0 else { continue }
                    let isWrite = (h.kind == .write)
                    let baseColor = isWrite ? ZedTheme.typeName : ZedTheme.function
                    let alpha: CGFloat = ZedTheme.isDark
                        ? (isWrite ? 0.16 : 0.11)
                        : (isWrite ? 0.18 : 0.12)
                    emphases.append(
                        Emphasis(
                            range: range,
                            style: .outline(color: baseColor.withAlphaComponent(alpha), fill: true),
                            flash: false,
                            inactive: false,
                            selectInDocument: false
                        )
                    )
                }
                emphasisManager.replaceEmphases(emphases, for: "lsp-doc-highlight")
                emphasisManager.updateLayerBackgrounds()
            }
        }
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
        let outlineColor = ZedTheme.function.withAlphaComponent(0.55)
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
            approximateHighlightedRanges.removeAll()
            checkpointConvergenceTask?.cancel()
            checkpointGeneration &+= 1
            lexicalCheckpoints = LexicalCheckpointTable()
            return
        }
        let clamped = max(0, min(offset, storage.length))
        let nsStr = storage.string as NSString
        let lineStart = nsStr.lineRange(for: NSRange(location: clamped, length: 0)).location
        highlightedRanges.remove(integersIn: lineStart..<Int.max)
        approximateHighlightedRanges.remove(integersIn: lineStart..<Int.max)
        if !isLargeFileMode {
            let lineIdx = textView.layoutManager.textLineForOffset(clamped)?.index ?? 0
            lexicalCheckpoints.update(fromLine: lineIdx, in: nsStr, language: currentLanguage)
            scheduleCheckpointConvergenceIfNeeded(language: currentLanguage)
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
            let snapshot: (slice: String, start: Int, targetRange: NSRange, language: CodeLanguage, palette: ThemePalette, initialState: LexicalBlockState, isExact: Bool, lspRange: LSPRange?)? = await MainActor.run { [weak self] in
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
                let lookup = self.lexicalCheckpoints.lookupEntryState(
                    atUTF16Offset: targetRange.location,
                    in: nsString,
                    language: self.textView.currentLanguage,
                    approximateLookbackLines: LexicalCheckpointTable.approximateLookbackLines
                )
                let lspRange: LSPRange?
                if let startPos = self.lspPosition(for: targetRange.location),
                   let endPos = self.lspPosition(for: targetRange.max) {
                    lspRange = LSPRange(start: startPos, end: endPos)
                } else {
                    lspRange = nil
                }
                return (slice, targetRange.location, targetRange, self.textView.currentLanguage, ZedTheme.palette, lookup.state, lookup.isExact, lspRange)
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
                guard !Task.isCancelled, let self, !self.isLargeFileMode, self.highlightRevision == revision else { return }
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
                let baseFont = ThemeManager.shared.editorFont
                let italicCommentFont = ThemeManager.shared.italicComments ? ThemeManager.shared.editorItalicFont() : nil
                let commentHex = snapshot.palette.commentHex
                storage.beginEditing()
                storage.addAttribute(.foregroundColor, value: plainColor, range: applyRange)
                if italicCommentFont != nil {
                    storage.addAttribute(.font, value: baseFont, range: applyRange)
                }
                for token in tokens {
                    if token.range.location >= applyStart && token.range.max <= applyStart + applyLength {
                        let color = resolved.tokenColorLookup[token.colorHex] ?? NSColor(hex: token.colorHex)
                        storage.addAttribute(.foregroundColor, value: color, range: token.range)
                        if let italicCommentFont, token.colorHex == commentHex {
                            storage.addAttribute(.font, value: italicCommentFont, range: token.range)
                        }
                    }
                }
                storage.endEditing()

                self.highlightedRanges.insert(integersIn: applyRange.location..<applyRange.max)
                if snapshot.isExact {
                    self.approximateHighlightedRanges.remove(integersIn: applyRange.location..<applyRange.max)
                } else {
                    self.approximateHighlightedRanges.insert(integersIn: applyRange.location..<applyRange.max)
                    self.scheduleCheckpointConvergenceIfNeeded(language: snapshot.language)
                }
                self.viewportHighlightApplyCount += 1
                self.workspace?.updateRenderLatency(tokenizeMs)
                PerformanceBenchmark.recordHighlight(durationMs: tokenizeMs)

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

    private static func makeInitialCheckpoints(for nsText: NSString, language: CodeLanguage) -> LexicalCheckpointTable {
        if nsText.length <= 64 * 1024 {
            return LexicalCheckpointTable.build(for: nsText, language: language)
        }
        return LexicalCheckpointTable.initialPartial(
            for: nsText,
            language: language,
            maxInitialLines: LexicalCheckpointTable.defaultInitialLines
        )
    }

    private func scheduleCheckpointConvergenceIfNeeded(language: CodeLanguage) {
        guard !isLargeFileMode, !lexicalCheckpoints.isComplete else { return }
        checkpointConvergenceTask?.cancel()
        checkpointGeneration &+= 1
        let expectedGen = checkpointGeneration
        let expectedTabID = currentTabID
        var workingTable = lexicalCheckpoints
        let snapshotText = textView.textStorage.string

        checkpointConvergenceTask = Task.detached(priority: .background) { [weak self] in
            let nsText = snapshotText as NSString
            while !Task.isCancelled && !workingTable.isComplete {
                guard let convergedRange = workingTable.advanceCheckpoints(
                    batchLines: LexicalCheckpointTable.defaultBatchLines,
                    in: nsText,
                    language: language
                ) else {
                    break
                }
                let updatedTable = workingTable
                let shouldContinue = await MainActor.run { [weak self] () -> Bool in
                    guard let self,
                          !self.isTornDown,
                          !self.isLargeFileMode,
                          self.checkpointGeneration == expectedGen,
                          self.currentTabID == expectedTabID else {
                        return false
                    }
                    self.lexicalCheckpoints = updatedTable
                    if !self.approximateHighlightedRanges.isEmpty {
                        let visible = self.textView.visibleTextRange ?? NSRange(location: 0, length: 0)
                        let approxSlice = self.approximateHighlightedRanges.intersection(IndexSet(integersIn: convergedRange))
                        if !approxSlice.isEmpty {
                            self.highlightedRanges.subtract(approxSlice)
                            self.approximateHighlightedRanges.subtract(approxSlice)
                            if visible.length > 0 && approxSlice.intersects(integersIn: visible.location..<visible.max) {
                                self.scheduleViewportHighlight(debounceMs: 0)
                            }
                        }
                    }
                    return true
                }
                if !shouldContinue { break }
                await Task.yield()
            }
        }
    }

    private func scheduleBenchAutoScrollIfNeeded() {
        guard PerformanceBenchmark.claimAutoScrollSlot() else { return }
        Task { @MainActor [weak self] in
            // Allow first layout & initial viewport highlight to settle.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !self.isTornDown else { return }
            PerformanceBenchmark.markFirstFrame()
            PerformanceBenchmark.sampleFootprint()

            let docHeight = max(self.textView.frame.height, self.scrollView.documentView?.frame.height ?? 0)
            let visibleHeight = max(1, self.scrollView.documentVisibleRect.height)
            let maxY = max(0, docHeight - visibleHeight)
            let steps = 20
            for idx in 1...steps {
                guard !self.isTornDown else { break }
                let targetY = maxY * CGFloat(idx) / CGFloat(steps)
                let frameStart = DispatchTime.now().uptimeNanoseconds
                self.scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                self.textView.layoutManager.layoutLines()
                self.scheduleViewportHighlight(debounceMs: 0)
                let frameMs = Double(DispatchTime.now().uptimeNanoseconds &- frameStart) / 1_000_000.0
                PerformanceBenchmark.recordScrollFrame(durationMs: frameMs)
                try? await Task.sleep(nanoseconds: 45_000_000)
            }
            // Wait briefly for the last highlight pass to finish.
            try? await Task.sleep(nanoseconds: 250_000_000)
            PerformanceBenchmark.sampleFootprint()
            PerformanceBenchmark.emitReportIfNeeded()
            if PerformanceBenchmark.shouldExitAfterBench {
                NSApp.terminate(nil)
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
        scheduleSelectionMatches()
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
        guard textView.selectionManager.textSelections.count == 1 else { return }
        if insertedString.isEmpty {
            if completionState.isVisible {
                triggerCompletion(forceShow: false)
            }
            return
        }

        if insertedString == "(" || insertedString == "," {
            let offset = textView.selectionManager.textSelections.first?.range.location ?? 0
            if let storage = textView.textStorage,
               CallContextDetector.isInsideCallArguments(in: storage.string, atUTF16Offset: offset, language: textView.currentLanguage) {
                triggerSignatureHelp()
            }
            return
        }
        if insertedString == ")" {
            let offset = textView.selectionManager.textSelections.first?.range.location ?? 0
            if let storage = textView.textStorage,
               !CallContextDetector.isInsideCallArguments(in: storage.string, atUTF16Offset: offset, language: textView.currentLanguage) {
                dismissHover()
            } else if hoverState.isVisible && hoverState.isSignatureMode {
                triggerSignatureHelp()
            }
            return
        }
        if insertedString == "." {
            triggerCompletion(forceShow: false, triggerCharacter: ".")
            return
        }
        if insertedString == ":" {
            triggerCompletion(forceShow: true, triggerCharacter: ":")
            return
        }
        if let workspace, let fileURL = displayedTab?.url {
            let extraTriggers = LSPManager.shared.completionTriggerCharacters(
                for: textView.currentLanguage,
                url: fileURL,
                workspaceRoot: workspace.rootURL
            )
            if extraTriggers.contains(insertedString) {
                triggerCompletion(forceShow: false, triggerCharacter: insertedString)
                return
            }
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

    func triggerCompletion(forceShow: Bool, triggerCharacter: String? = nil) {
        completionTask?.cancel()
        completionResolveTask?.cancel()
        guard !isLargeFileMode, !textView.hasMarkedText(), textView.selectionManager.textSelections.count == 1 else {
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
        if !forceShow && triggerCharacter == nil && !(startsWithWordChar && prefix.count >= 1) && prevChar != "." {
            dismissCompletion()
            return
        }

        let language = textView.currentLanguage
        let content = storage.string
        let expectedTabID = currentTabID
        let fileURL = displayedTab?.url

        let localItems = LocalCompletionProvider.mergeAndRank(
            prefix: prefix,
            language: language,
            documentText: content,
            lspItems: [],
            beforeCursorOnLine: beforeCursorOnLine,
            prefixRange: prefixRange,
            documentURL: fileURL
        )
        if !localItems.isEmpty {
            showCompletionPopup(items: localItems, prefixRange: prefixRange, cursorOffset: cursor, isIncomplete: false)
        } else {
            dismissCompletion()
        }

        guard let workspace,
              let fileURL,
              let pos = lspPosition(for: cursor) else {
            return
        }
        let root = workspace.rootURL
        completionTask = Task { [weak self] in
            if !forceShow && triggerCharacter == nil {
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard !Task.isCancelled else { return }
            }
            let scoped = await LSPManager.shared.requestCompletionList(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                triggerCharacter: triggerCharacter,
                workspaceRoot: root
            )
            guard !Task.isCancelled,
                  let list = scoped?.outcome.value,
                  !list.items.isEmpty else {
                return
            }

            await MainActor.run {
                guard let self,
                      self.completionRevision == rev,
                      self.currentTabID == expectedTabID,
                      !self.textView.hasMarkedText(),
                      self.window?.firstResponder === self.textView,
                      DocumentPolicy.identical(self.textView.string, content) else {
                    return
                }
                let currentCursor = self.textView.selectionManager.textSelections.first?.range.location ?? 0
                guard currentCursor == cursor else { return }
                let merged = LocalCompletionProvider.mergeAndRank(
                    prefix: prefix,
                    language: language,
                    documentText: content,
                    lspItems: list.items,
                    beforeCursorOnLine: beforeCursorOnLine,
                    prefixRange: prefixRange,
                    documentURL: fileURL
                )
                if !merged.isEmpty {
                    self.showCompletionPopup(items: merged, prefixRange: prefixRange, cursorOffset: cursor, isIncomplete: list.isIncomplete)
                }
            }
        }
    }

    private func scheduleCompletionResolve(index: Int, item: LSPCompletionItem) {
        completionResolveTask?.cancel()
        guard !item.isLocalFallback,
              item.rawPayload != nil,
              item.documentation == nil || item.additionalTextEdits.isEmpty,
              let workspace,
              let fileURL = displayedTab?.url else {
            return
        }
        let language = textView.currentLanguage
        let root = workspace.rootURL
        let expectedRev = completionRevision
        let expectedLabel = item.label
        completionResolveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            guard let resolved = await LSPManager.shared.resolveCompletionItem(
                item,
                url: fileURL,
                language: language,
                workspaceRoot: root
            ) else {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.completionRevision == expectedRev else { return }
                self.completionState.updateResolvedItem(resolved, matchingLabel: expectedLabel, atIndex: index)
            }
        }
    }

    private func showCompletionPopup(items: [LSPCompletionItem], prefixRange: NSRange, cursorOffset: Int, isIncomplete: Bool = false) {
        guard !items.isEmpty, let hosting = completionHostingView else {
            dismissCompletion()
            return
        }
        textView.layoutManager.layoutLines()
        completionState.show(items: items, prefixRange: prefixRange, isIncomplete: isIncomplete)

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

        let popupWidth: CGFloat = 420
        let hasDoc = items.first?.documentation?.isEmpty == false
        let popupHeight = min(280, CGFloat(max(1, items.count)) * 27 + 10 + (hasDoc ? 48 : 0))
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
        completionResolveTask?.cancel()
        completionState.dismiss()
        completionHostingView?.isHidden = true
    }

    // MARK: - Inline AI Selection Pill & Chat Dialog

    private func handleSelectionChangeForInlineAI() {
        inlineAIPillWorkItem?.cancel()
        inlineAIPillWorkItem = nil

        guard AIAssistantSettings.shared.chatEnabled,
              let tab = displayedTab, tab.virtualKey == nil,
              !isProgrammaticUpdate,
              !completionState.isVisible,
              textView.selectionManager.textSelections.count == 1,
              let sel = textView.selectionManager.textSelections.first?.range,
              sel.length > 0,
              let storage = textView.textStorage,
              NSMaxRange(sel) <= storage.length else {
            if inlineAIState.mode == .pill {
                inlineAIState.dismiss()
            }
            return
        }

        guard inlineAIState.mode != .dialog else { return }

        let tabID = tab.id
        let fileURL = tab.url
        let fileName = tab.url?.lastPathComponent ?? tab.title
        let language = tab.language.rawValue
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      !self.isTornDown,
                      AIAssistantSettings.shared.chatEnabled,
                      let liveTab = self.displayedTab,
                      liveTab.id == tabID,
                      self.inlineAIState.mode != .dialog,
                      !self.completionState.isVisible,
                      self.textView.selectionManager.textSelections.count == 1,
                      let currentSel = self.textView.selectionManager.textSelections.first?.range,
                      currentSel == sel,
                      let curStorage = self.textView.textStorage,
                      NSMaxRange(currentSel) <= curStorage.length else { return }
                let snippet = (curStorage.string as NSString).substring(with: currentSel)
                guard !snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                let isSensitive = self.workspace?.isTabSensitiveForAI(liveTab)
                    ?? InlineCompletionEngine.isSensitive(url: fileURL, path: fileURL?.path, fileName: fileName)
                self.inlineAIState.showPill(target: InlineAISelectionIdentity(
                    projectRootPath: self.workspace?.aiProjectScopeKey ?? "",
                    tabID: tabID,
                    fileURL: fileURL,
                    fileName: fileName,
                    language: language,
                    range: currentSel,
                    exactText: snippet,
                    documentVersion: liveTab.contentVersion,
                    isSensitive: isSensitive
                ))
            }
        }
        inlineAIPillWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
    }

    func openInlineAI(intent: AIRequestIntent? = nil, initialPrompt: String?, autoSend: Bool) {
        inlineAIPillWorkItem?.cancel()
        inlineAIPillWorkItem = nil

        guard AIAssistantSettings.shared.chatEnabled else {
            workspace?.statusMessage = L10n("ai.chat.disabled")
            return
        }
        guard !isTornDown, let tab = displayedTab, tab.virtualKey == nil else {
            workspace?.statusMessage = L10n("ai.edit.noEditor")
            return
        }
        guard let storage = textView.textStorage,
              let sel = textView.selectionManager.textSelections.first?.range,
              sel.length > 0,
              NSMaxRange(sel) <= storage.length else {
            workspace?.showAIChat()
            return
        }

        let snippet = (storage.string as NSString).substring(with: sel)
        let fileName = tab.url?.lastPathComponent ?? tab.title
        let resolvedIntent = intent ?? ((autoSend && initialPrompt == L10n("ai.chat.explainPrompt")) ? .explain : .ask)
        let isSensitive = workspace?.isTabSensitiveForAI(tab)
            ?? InlineCompletionEngine.isSensitive(url: tab.url, path: tab.url?.path, fileName: fileName)
        let target = InlineAISelectionIdentity(
            projectRootPath: workspace?.aiProjectScopeKey ?? "",
            tabID: tab.id,
            fileURL: tab.url,
            fileName: fileName,
            language: tab.language.rawValue,
            range: sel,
            exactText: snippet,
            documentVersion: tab.contentVersion,
            isSensitive: isSensitive
        )
        inlineAIState.openDialog(
            target: target,
            intent: resolvedIntent,
            initialPrompt: initialPrompt,
            autoSend: autoSend
        )
        updateInlineAIPopoverLayout()
    }

    func moveInlineAIToSidebar() {
        guard let workspace else { return }
        let exported = inlineAIState.exportForSidebar()
        inlineAIState.dismiss()
        if let exported {
            workspace.aiChatStore.adoptConversation(
                exported.messages,
                projectKey: workspace.aiProjectScopeKey,
                endpointSignature: exported.endpointSignature
            )
        }
        workspace.showAIChat()
    }

    @discardableResult
    func applyInlineAICode(_ code: String, from message: AIChatMessage) -> Bool {
        let decision = AICodeText.evaluateInlineApply(message: message, code: code)
        if case .blocked(let reasonKey) = decision {
            workspace?.statusMessage = L10n(reasonKey)
            return false
        }
        guard !isTornDown,
              let session = inlineAIState.activeSession,
              case .full(let expectedSnapshot) = message.selectionContextState,
              session.toSnapshot().matches(expectedSnapshot) else {
            workspace?.statusMessage = L10n("ai.edit.stale")
            return false
        }
        guard displayedTab?.id == session.tabID,
              displayedTab?.virtualKey == nil,
              textView.textStorage != nil else {
            workspace?.statusMessage = L10n("ai.edit.noEditor")
            return false
        }
        var finalCode = code
        if session.exactText.hasSuffix("\n"), !finalCode.hasSuffix("\n") {
            finalCode += "\n"
        }
        let applied = applyVerifiedReplacement(
            tabID: session.tabID,
            expectedVersion: session.documentVersion,
            range: session.range,
            expectedOriginal: session.exactText,
            replacement: finalCode
        )
        guard applied else {
            workspace?.statusMessage = (displayedTab?.id == session.tabID && displayedTab?.virtualKey == nil)
                ? L10n("ai.edit.stale")
                : L10n("ai.edit.noEditor")
            return false
        }
        inlineAIState.dismiss()
        workspace?.statusMessage = L10n("ai.edit.applied")
        window?.makeFirstResponder(textView)
        return true
    }

    private func updateInlineAIPopoverLayout() {
        guard let hosting = inlineAIHostingView else { return }
        switch inlineAIState.mode {
        case .hidden:
            hosting.isHidden = true
        case .pill, .dialog:
            positionInlineAIView()
            hosting.isHidden = false
            hosting.invalidateIntrinsicContentSize()
        }
    }

    private func positionInlineAIView() {
        guard let hosting = inlineAIHostingView,
              inlineAIState.mode != .hidden else { return }

        textView.layoutManager.layoutLines()
        let range = inlineAIState.selectionRange
        let storageLen = textView.textStorage?.length ?? 0
        let safeStart = max(0, min(range.location, storageLen))
        let safeEnd = max(safeStart, min(NSMaxRange(range), storageLen))

        let startRect: NSRect
        if let r = textView.layoutManager.rectForOffset(safeStart) {
            startRect = r
        } else if safeStart > 0, let prev = textView.layoutManager.rectForOffset(safeStart - 1) {
            startRect = NSRect(x: prev.maxX, y: prev.minY, width: 2, height: max(18, prev.height))
        } else {
            startRect = NSRect(x: textView.edgeInsets.left, y: scrollView.documentVisibleRect.origin.y + 8, width: 2, height: 18)
        }

        let endRect: NSRect
        if safeEnd > safeStart, let r = textView.layoutManager.rectForOffset(safeEnd) {
            endRect = r
        } else if safeEnd > 0, let prev = textView.layoutManager.rectForOffset(safeEnd - 1) {
            endRect = NSRect(x: prev.maxX, y: prev.minY, width: 2, height: max(18, prev.height))
        } else {
            endRect = startRect
        }

        let startTop = textView.convert(NSPoint(x: startRect.minX, y: startRect.minY), to: self)
        let endBottom = textView.convert(NSPoint(x: endRect.minX, y: endRect.maxY), to: self)

        if inlineAIState.mode == .pill {
            let pillWidth: CGFloat = 176
            let pillHeight: CGFloat = 26
            let x = max(8, min(startTop.x, max(8, bounds.width - pillWidth - 8)))
            // Non-flipped container: higher y is visually above.
            var y = startTop.y + 6
            if y + pillHeight > bounds.height - 8 {
                y = endBottom.y - pillHeight - 6
            }
            y = max(8, min(y, max(8, bounds.height - pillHeight - 8)))
            hosting.frame = NSRect(x: x, y: y, width: pillWidth, height: pillHeight)
        } else {
            let dialogWidth: CGFloat = min(430, max(280, bounds.width - 24))
            let dialogHeight: CGFloat = min(inlineAIState.estimatedDialogHeight(), max(120, bounds.height - 24))
            let x = max(10, min(startTop.x, max(10, bounds.width - dialogWidth - 10)))
            // Prefer below the selection end; flip above if not enough room.
            var y = endBottom.y - dialogHeight - 8
            if y < 10 {
                y = startTop.y + 8
            }
            y = max(10, min(y, max(10, bounds.height - dialogHeight - 10)))
            hosting.frame = NSRect(x: x, y: y, width: dialogWidth, height: dialogHeight)
        }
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

        let snapshotText = storage.string
        let plan: CompletionEditApplicator.ValidatedCompletionPlan
        switch CompletionEditApplicator.validate(
            item: item,
            fallbackRange: fallbackRange,
            snapshotText: snapshotText
        ) {
        case .success(let validated):
            plan = validated
        case .failure(let reason):
            workspace?.statusMessage = reason.localizedDescription
            return
        }

        // Compute leading indentation of target line for multi-line snippet expansion.
        let nsSnapshot = snapshotText as NSString
        let lineRange = nsSnapshot.lineRange(for: NSRange(location: min(plan.mainRange.location, nsSnapshot.length), length: 0))
        let lineText = nsSnapshot.substring(with: lineRange)
        let indent = SnippetParser.leadingIndent(of: lineText)
        let lineEnding = displayedTab?.lineEnding.rawValue ?? "\n"

        let parsedSnippet: ParsedSnippet?
        if let template = plan.snippetTemplate, SnippetParser.containsSnippetSyntax(template) {
            parsedSnippet = SnippetParser.parse(template, lineIndent: indent, lineEnding: lineEnding)
        } else {
            parsedSnippet = nil
        }

        let effectiveMainText = parsedSnippet?.expandedText ?? plan.mainReplacement

        // Apply main edit + additionalTextEdits in a SINGLE undo grouping so one Cmd+Z restores everything cleanly.
        isProgrammaticUpdate = true
        let undoMgr = textView._undoManager
        undoMgr?.beginUndoGrouping()
        for edit in plan.sortedEdits {
            let replacement = (edit.order == item.additionalTextEdits.count) ? effectiveMainText : edit.newText
            guard edit.range.location >= 0, edit.range.location + edit.range.length <= storage.length else {
                continue
            }
            textView.replaceCharacters(in: edit.range, with: replacement, skipUpdateSelection: true)
        }
        undoMgr?.endUndoGrouping()

        let insertionStart = min(plan.finalMainStartOffset, storage.length)
        if let parsedSnippet,
           let session = SnippetSession(parsed: parsedSnippet, insertionOffset: insertionStart, tabID: currentTabID) {
            activeSnippetSession = session
            if let firstRange = session.primarySelectionRange {
                let safeLoc = max(0, min(firstRange.location, storage.length))
                let safeLen = max(0, min(firstRange.length, storage.length - safeLoc))
                textView.selectionManager.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
            }
            updateSnippetEmphases()
        } else {
            activeSnippetSession?.cancel()
            activeSnippetSession = nil
            clearSnippetEmphases()
            let newLoc = min(storage.length, insertionStart + (effectiveMainText as NSString).length)
            textView.selectionManager.setSelectedRange(NSRange(location: newLoc, length: 0))
        }
        isProgrammaticUpdate = false

        if let tabID = currentTabID {
            workspace?.updateTabContent(tabID: tabID, newContent: textView.string, sourcePane: pane)
        } else {
            workspace?.updateActiveTabContent(textView.string)
        }
        gutterView.needsDisplay = true
        invalidateHighlightCache(fromUTF16Offset: min(plan.mainRange.location, plan.finalMainStartOffset))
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
                    self.showSignaturePopup(sig, anchorOffset: offset)
                } else if self.hoverState.isSignatureMode {
                    self.dismissHover()
                }
            }
        }
    }

    private func showSignaturePopup(_ help: LSPSignatureHelp, anchorOffset: Int) {
        guard let hosting = hoverHostingView else { return }
        hoverState.showSignature(help)
        positionHoverPopup(text: help.formattedDisplayString(), anchorOffset: anchorOffset, hosting: hosting)
    }

    private func showHoverPopup(text: String, anchorOffset: Int) {
        guard let hosting = hoverHostingView else { return }
        hoverState.show(text)
        positionHoverPopup(text: text, anchorOffset: anchorOffset, hosting: hosting)
    }

    private func positionHoverPopup(text: String, anchorOffset: Int, hosting: NSHostingView<HoverPopupView>) {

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
        navigate(kind: .definition, isPeek: false, atOffset: offset)
    }

    func navigate(kind: LSPNavigationKind, isPeek: Bool, atOffset offset: Int) {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let pos = lspPosition(for: offset) else {
            return
        }
        workspace.navigate(kind: kind, isPeek: isPeek, from: tab, line: pos.line, character: pos.character, originatingPane: pane)
    }

    func findReferences(atOffset offset: Int) {
        guard !isLargeFileMode,
              let workspace,
              let tab = displayedTab ?? workspace.focusedTab,
              let pos = lspPosition(for: offset) else {
            return
        }
        let nsText = textView.textStorage.string as NSString
        let symbolName = LightweightNavigationService.identifierAt(
            line: pos.line,
            character: pos.character,
            in: nsText as String,
            language: tab.language
        ) ?? {
            let prefixRange = LocalCompletionProvider.identifierPrefixRange(in: nsText, at: min(offset + 1, nsText.length))
            return prefixRange.length > 0 ? nsText.substring(with: prefixRange) : ""
        }()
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

    func triggerCodeActions(forDiagnostic targetDiagnostic: LSPDiagnostic? = nil) {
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
        let overlappingDiags: [LSPDiagnostic]
        let requestRange: LSPRange
        if let targetDiagnostic {
            overlappingDiags = [targetDiagnostic]
            requestRange = targetDiagnostic.range
        } else {
            overlappingDiags = fileDiags.filter { diag in
                diag.range.start.line <= endPos.line && diag.range.end.line >= startPos.line
            }
            requestRange = overlappingDiags.first?.range ?? LSPRange(start: startPos, end: endPos)
        }
        let content = tab.content
        let language = tab.language
        let root = workspace.rootURL
        let anchorOffset = sel.location
        let requestID = tab.id
        let requestVersion = tab.contentVersion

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
                guard let self, let workspace, !workspace.isTornDown, workspace.rootURL == root,
                      self.currentTabID == requestID, self.displayedTab?.url == fileURL,
                      self.displayedTab?.contentVersion == requestVersion else { return }
                guard !actions.isEmpty else {
                    workspace.statusMessage = L10n("lsp.codeAction.none")
                    return
                }
                self.presentCodeActionsMenu(actions, fileURL: fileURL, language: language, workspaceRoot: root, anchorOffset: anchorOffset)
            }
        }
    }

    private func presentCodeActionsMenu(
        _ actions: [LSPCodeAction],
        fileURL: URL,
        language: CodeLanguage,
        workspaceRoot: URL,
        anchorOffset: Int
    ) {
        guard let source = displayedTab else { return }
        let sourceID = source.id
        let sourceVersion = source.contentVersion
        let menu = NSMenu(title: L10n("menu.edit.quickFix"))
        menu.autoenablesItems = false
        activeCodeActionMenuTargets.removeAll()
        for action in actions {
            var prefix = action.isPreferred ? "★ " : ""
            if let kind = action.kind {
                if kind.hasPrefix("source.organizeImports") {
                    prefix += "[\(L10n("lsp.codeAction.organizeImports"))] "
                } else if kind.hasPrefix("source.fixAll") {
                    prefix += "[\(L10n("lsp.codeAction.fixAll"))] "
                } else if kind.hasPrefix("refactor") {
                    prefix += "[\(L10n("lsp.codeAction.refactor"))] "
                } else if kind.hasPrefix("quickfix") {
                    prefix += "[\(L10n("lsp.codeAction.quickFix"))] "
                }
            }
            var title = prefix + action.title
            if let disabled = action.disabledReason, !disabled.isEmpty {
                title += " (\(disabled))"
            } else if action.hasUnsupportedCommand {
                title += " [\(L10n("lsp.codeAction.unsupportedCommand"))]"
            }
            let item = NSMenuItem(title: title, action: #selector(CodeActionMenuTarget.invoke(_:)), keyEquivalent: "")
            if action.isDisabled {
                item.isEnabled = false
                menu.addItem(item)
                continue
            }
            let target = CodeActionMenuTarget { [weak self] in
                guard let self, let workspace = self.workspace, !workspace.isTornDown,
                      workspace.rootURL == workspaceRoot, self.currentTabID == sourceID,
                      self.displayedTab?.url == fileURL, self.displayedTab?.contentVersion == sourceVersion else { return }
                if action.hasUnsupportedCommand {
                    let cmdName = action.commandID ?? action.title
                    workspace.statusMessage = L10n("lsp.codeAction.unsupportedCommandDetail", cmdName)
                    return
                }
                if let edit = action.edit {
                    if edit.effectiveOperations.count > 1 || edit.hasUnsupportedOperations {
                        workspace.presentRefactorPreview(for: edit, title: action.title)
                    } else {
                        _ = workspace.applyWorkspaceEdit(edit, description: action.title)
                    }
                    return
                }
                if action.needsResolve {
                    Task { [weak workspace] in
                        let resolved = await LSPManager.shared.resolveCodeAction(
                            action,
                            url: fileURL,
                            language: language,
                            workspaceRoot: workspaceRoot
                        )
                        await MainActor.run {
                            guard let workspace, !workspace.isTornDown, workspace.rootURL == workspaceRoot,
                                  let live = workspace.openTabs.first(where: { $0.id == sourceID }),
                                  live.url == fileURL, live.contentVersion == sourceVersion else { return }
                            if let edit = resolved?.edit, resolved?.hasUnsupportedCommand == false {
                                if edit.effectiveOperations.count > 1 || edit.hasUnsupportedOperations {
                                    workspace.presentRefactorPreview(for: edit, title: action.title)
                                } else {
                                    _ = workspace.applyWorkspaceEdit(edit, description: action.title)
                                }
                            } else {
                                workspace.statusMessage = L10n("lsp.codeAction.unsupportedCommandDetail", action.commandID ?? action.title)
                            }
                        }
                    }
                }
            }
            activeCodeActionMenuTargets.append(target)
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
        let renameVersion = tab.contentVersion
        let fallbackWordRange = LocalCompletionProvider.identifierPrefixRange(in: nsText, at: min(offset + 1, nsText.length))
        let fallbackName = fallbackWordRange.length > 0 ? nsText.substring(with: fallbackWordRange) : ""

        Task { [weak self, weak workspace] in
            let outcome = await LSPManager.shared.requestPrepareRenameOutcome(
                url: fileURL,
                language: language,
                content: content,
                line: pos.line,
                character: pos.character,
                workspaceRoot: root
            )
            await MainActor.run {
                guard let self, let workspace, !workspace.isTornDown, workspace.rootURL == root,
                      self.currentTabID == expectedTabID, self.displayedTab?.url == fileURL,
                      self.displayedTab?.contentVersion == renameVersion else { return }
                let initialName: String
                let anchorOffset: Int
                switch outcome {
                case .success(let prepared):
                    anchorOffset = self.exactNSRange(for: prepared.range)?.location ?? offset
                    if let placeholder = prepared.placeholder, !placeholder.isEmpty {
                        initialName = placeholder
                    } else if let nsRange = self.exactNSRange(for: prepared.range),
                              nsRange.max <= self.textView.textStorage.length {
                        initialName = (self.textView.textStorage.string as NSString).substring(with: nsRange)
                    } else {
                        initialName = fallbackName
                    }
                case .empty:
                    // Server supports rename without prepareRename
                    initialName = fallbackName
                    anchorOffset = offset
                case .failure(let reason):
                    let msg: String
                    switch reason {
                    case .unsupported: msg = L10n("lsp.rename.noServer")
                    case .timedOut: msg = L10n("lsp.error.timeout")
                    case .cancelled: return
                    case .serverExited: msg = L10n("lsp.error.serverExited")
                    case .serverError(let detail): msg = detail.isEmpty ? L10n("lsp.rename.cannotRenameHere") : detail
                    }
                    workspace.statusMessage = msg
                    return
                }

                guard !initialName.isEmpty,
                      self.currentTabID == expectedTabID,
                      self.displayedTab?.contentVersion == renameVersion else {
                    return
                }
                let context = PendingRenameContext(
                    tabID: expectedTabID,
                    fileURL: fileURL,
                    language: language,
                    content: content,
                    line: pos.line,
                    character: pos.character,
                    workspaceRoot: root,
                    renameVersion: renameVersion,
                    initialName: initialName,
                    anchorOffset: anchorOffset
                )
                self.presentInlineRename(context: context)
            }
        }
    }

    private func presentInlineRename(context: PendingRenameContext) {
        dismissHover()
        dismissCompletion()
        pendingRenameContext = context
        inlineRenameState.show(initialName: context.initialName)
        positionInlineRenameView()
        inlineRenameHostingView?.isHidden = false
    }

    private func positionInlineRenameView() {
        guard let hosting = inlineRenameHostingView,
              let context = pendingRenameContext else { return }

        textView.layoutManager.layoutLines()
        let anchorRect: NSRect
        if let r = textView.layoutManager.rectForOffset(context.anchorOffset) {
            anchorRect = r
        } else if let linePos = textView.layoutManager.textLineForOffset(context.anchorOffset) {
            anchorRect = NSRect(x: textView.edgeInsets.left, y: linePos.yPos, width: 2, height: max(18, linePos.height))
        } else {
            anchorRect = NSRect(x: textView.edgeInsets.left, y: scrollView.documentVisibleRect.origin.y + 12, width: 2, height: 18)
        }

        let bottomPoint = textView.convert(NSPoint(x: anchorRect.minX, y: anchorRect.maxY), to: self)
        let topPoint = textView.convert(NSPoint(x: anchorRect.minX, y: anchorRect.minY), to: self)

        let popupWidth: CGFloat = min(300, max(240, bounds.width - 16))
        let popupHeight: CGFloat = (inlineRenameState.errorMessage?.isEmpty == false) ? 64 : 44

        let x = max(8, min(bottomPoint.x, max(8, bounds.width - popupWidth - 8)))
        var y = topPoint.y + 6
        if y + popupHeight > bounds.height - 8 {
            y = bottomPoint.y - popupHeight - 6
        }
        y = max(8, min(y, max(8, bounds.height - popupHeight - 8)))

        hosting.frame = NSRect(x: x, y: y, width: popupWidth, height: popupHeight)
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
    }

    private func commitInlineRename() -> Bool {
        guard let ctx = pendingRenameContext else {
            dismissInlineRename(restoreEditorFocus: true)
            return true
        }
        let newName = inlineRenameState.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != ctx.initialName else {
            dismissInlineRename(restoreEditorFocus: true)
            return true
        }
        dismissInlineRename(restoreEditorFocus: true)

        guard let workspace,
              !workspace.isTornDown,
              workspace.rootURL == ctx.workspaceRoot,
              currentTabID == ctx.tabID,
              displayedTab?.contentVersion == ctx.renameVersion else {
            return true
        }

        Task { [weak workspace] in
            let renameOutcome = await LSPManager.shared.requestRenameOutcome(
                url: ctx.fileURL,
                language: ctx.language,
                content: ctx.content,
                line: ctx.line,
                character: ctx.character,
                newName: newName,
                workspaceRoot: ctx.workspaceRoot
            )
            await MainActor.run {
                guard let workspace, !workspace.isTornDown, workspace.rootURL == ctx.workspaceRoot,
                      let live = workspace.openTabs.first(where: { $0.id == ctx.tabID }),
                      live.url == ctx.fileURL, live.contentVersion == ctx.renameVersion else { return }
                switch renameOutcome {
                case .success(let edit):
                    workspace.presentRefactorPreview(for: edit, title: L10n("lsp.rename.previewTitleFormat", ctx.initialName, newName))
                case .empty:
                    workspace.statusMessage = L10n("lsp.rename.unavailable")
                case .failure(let reason):
                    switch reason {
                    case .unsupported: workspace.statusMessage = L10n("lsp.rename.noServer")
                    case .timedOut: workspace.statusMessage = L10n("lsp.error.timeout")
                    case .cancelled: break
                    case .serverExited: workspace.statusMessage = L10n("lsp.error.serverExited")
                    case .serverError(let detail): workspace.statusMessage = detail
                    }
                }
            }
        }
        return true
    }

    private func dismissInlineRename(restoreEditorFocus: Bool) {
        pendingRenameContext = nil
        inlineRenameState.dismiss()
        inlineRenameHostingView?.isHidden = true
        if restoreEditorFocus {
            window?.makeFirstResponder(textView)
        }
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
            goToDeclaration: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.navigate(kind: .declaration, isPeek: false, atOffset: offset)
            },
            goToTypeDefinition: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.navigate(kind: .typeDefinition, isPeek: false, atOffset: offset)
            },
            goToImplementation: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.navigate(kind: .implementation, isPeek: false, atOffset: offset)
            },
            peekDefinition: { [weak view] in
                guard let view else { return }
                let offset = view.textView.selectionManager.textSelections.first?.range.location ?? 0
                view.navigate(kind: .definition, isPeek: true, atOffset: offset)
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
                _ = view?.replaceRange(range, with: replacement)
            },
            applyVerifiedTextReplacement: { [weak view] tabID, expectedVersion, range, expectedOriginal, replacement in
                view?.applyVerifiedReplacement(
                    tabID: tabID,
                    expectedVersion: expectedVersion,
                    range: range,
                    expectedOriginal: expectedOriginal,
                    replacement: replacement
                ) ?? false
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
            requestCodeActionsForDiagnostic: { [weak view] diag in
                view?.triggerCodeActions(forDiagnostic: diag)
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
            bookmarksUpdated: { [weak view] in
                view?.syncBookmarksToGutter()
            },
            selectedRange: { [weak view] in
                view?.textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
            },
            applySaveCleanup: { [weak view] id, text in view?.applySaveCleanup(id: id, content: text) ?? false },
            performEdit: { [weak view] command in view?.textView.performEdit(command) },
            jumpToMatch: { [weak view] line, column, length in
                view?.jumpToLine(line, column: column, matchLength: length)
            },
            scrollToLineStart: { [weak view] in
                view?.scrollToHorizontalOrigin()
            },
            scrollToSourceLine: { [weak view] line, moveCursor in
                view?.scrollToSourceLine(line, moveCursor: moveCursor)
            },
            currentTopVisibleLine: { [weak view] in
                view?.currentTopVisibleLineNumber()
            },
            openInlineAI: { [weak view] initialPrompt, autoSend in
                view?.openInlineAI(initialPrompt: initialPrompt, autoSend: autoSend)
            }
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
