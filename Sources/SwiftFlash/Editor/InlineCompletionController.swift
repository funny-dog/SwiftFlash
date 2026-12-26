import AppKit
@preconcurrency import CodeEditTextView

// MARK: - Ghost text view

/// Draws grey "ghost" suggestion text. Lives inside the text view so it scrolls with the content.
@MainActor
private final class GhostTextView: NSView {
    var lines: [String] = []
    var firstLineIndent: CGFloat = 0
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var lineHeight: CGFloat = 18
    var textColor: NSColor = .secondaryLabelColor
    var coverColor: NSColor = .textBackgroundColor

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let fontHeight = font.ascender - font.descender
        let yInset = max(0, (lineHeight - fontHeight) / 2)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        for (i, line) in lines.enumerated() {
            let rowY = CGFloat(i) * lineHeight
            if i > 0 {
                coverColor.setFill()
                NSRect(x: 0, y: rowY, width: bounds.width, height: lineHeight).fill()
            }
            let x = i == 0 ? firstLineIndent : 0
            (line as NSString).draw(at: NSPoint(x: x, y: rowY + yInset), withAttributes: attrs)
        }
    }
}

// MARK: - Controller

/// Copilot-style inline AI completion: debounced request after typing, ghost text, Tab to accept, Esc to dismiss.
@MainActor
final class InlineCompletionController {
    struct FileContext {
        let fileName: String
        let path: String?
        let url: URL?
        let language: String

        init(fileName: String, path: String?, url: URL? = nil, language: String) {
            self.fileName = fileName
            self.path = path
            self.url = url
            self.language = language
        }
    }

    typealias CompletionTransport = @Sendable (
        _ config: CommitMessageAIConfig,
        _ system: String,
        _ user: String,
        _ maxTokens: Int
    ) async throws -> String

    private weak var textView: FlashTextView?
    private let ghostView = GhostTextView()
    private var debounceItem: DispatchWorkItem?
    private var requestTask: Task<Void, Never>?
    private var generation = 0
    private var anchorOffset = 0
    private var anchorLength = 0
    private(set) var suggestion: String?
    private var lastErrorReportAt: Date = .distantPast

    var contextProvider: (() -> FileContext?)?
    var isSuppressed: (() -> Bool)?
    var onError: ((String) -> Void)?
    var debounceMs: Int = 500
    var configProvider: (() -> CommitMessageAIConfig?)?
    var completionTransport: CompletionTransport = { config, system, user, maxTokens in
        try await AIChatClient.complete(
            config: config,
            system: system,
            user: user,
            maxTokens: maxTokens
        )
    }

    init(textView: FlashTextView) {
        self.textView = textView
        ghostView.isHidden = true
        textView.addSubview(ghostView)
    }

    var isShowingSuggestion: Bool { suggestion != nil && !ghostView.isHidden }
    var onVisibilityChange: (() -> Void)?

    func reattachIfNeeded() {
        guard let textView, ghostView.superview !== textView else { return }
        textView.addSubview(ghostView)
    }

    // MARK: Lifecycle

    /// Cancel any in-flight request and hide the ghost text.
    func dismiss() {
        debounceItem?.cancel()
        debounceItem = nil
        requestTask?.cancel()
        requestTask = nil
        generation &+= 1
        let wasShowing = isShowingSuggestion
        suggestion = nil
        ghostView.isHidden = true
        if wasShowing { onVisibilityChange?() }
    }

    /// Called after the user edited text. Schedules a new suggestion request.
    func scheduleRequest() {
        dismiss()
        guard AIAssistantSettings.shared.inlineCompletionEnabled,
              let textView, textView.isEditable,
              isSuppressed?() != true else { return }

        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.startRequest() }
        }
        debounceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(debounceMs), execute: item)
    }

    /// Called when the selection changed; hides the ghost if the caret moved away from its anchor.
    func selectionChanged() {
        guard suggestion != nil, let textView else { return }
        let sels = textView.selectionManager.textSelections.map(\.range)
        if sels.count != 1 || sels[0].length != 0 || sels[0].location != anchorOffset {
            dismiss()
        }
    }

    // MARK: Accept

    /// Inserts the current suggestion at the caret. Returns true if something was inserted.
    @discardableResult
    func accept() -> Bool {
        guard let text = suggestion, let textView, isShowingSuggestion else { return false }
        let sels = textView.selectionManager.textSelections.map(\.range)
        guard sels.count == 1, sels[0].length == 0, sels[0].location == anchorOffset else {
            dismiss()
            return false
        }
        dismiss()
        textView.replaceCharacters(in: [NSRange(location: anchorOffset, length: 0)], with: text)
        return true
    }

    // MARK: Request

    func startRequest(bypassFirstResponderCheck: Bool = false) {
        guard let textView, let storage = textView.textStorage,
              (bypassFirstResponderCheck || textView.window?.firstResponder === textView),
              !textView.hasMarkedText(),
              isSuppressed?() != true,
              let context = contextProvider?(),
              !InlineCompletionEngine.isSensitive(url: context.url, path: context.path, fileName: context.fileName),
              let config = configProvider?() ?? AIAssistantSettings.shared.resolvedInlineConfig() else { return }

        let sels = textView.selectionManager.textSelections.map(\.range)
        guard sels.count == 1, sels[0].length == 0 else { return }
        let cursor = sels[0].location
        let ns = storage.mutableString
        let total = ns.length
        guard cursor <= total, total <= 400_000 else { return }

        // Only complete when the rest of the current line is blank.
        let lineRange = ns.lineRange(for: NSRange(location: cursor, length: 0))
        let restOfLine = ns.substring(with: NSRange(location: cursor, length: max(0, NSMaxRange(lineRange) - cursor)))
        guard restOfLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let prefixStart = max(0, cursor - InlineCompletionEngine.maxPrefixChars * 2)
        let suffixEnd = min(total, cursor + InlineCompletionEngine.maxSuffixChars * 2)
        let rawPrefix = ns.substring(with: NSRange(location: prefixStart, length: cursor - prefixStart))
        let rawSuffix = ns.substring(with: NSRange(location: cursor, length: suffixEnd - cursor))
        guard !rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let prefix = InlineCompletionEngine.truncatedPrefix(rawPrefix)
        let suffix = InlineCompletionEngine.truncatedSuffix(rawSuffix)
        let prompt = InlineCompletionEngine.buildUserPrompt(
            fileName: context.fileName, language: context.language, prefix: prefix, suffix: suffix
        )

        generation &+= 1
        let myGeneration = generation
        anchorOffset = cursor
        anchorLength = total
        let transport = completionTransport

        requestTask = Task { [weak self] in
            do {
                let work = Task.detached(priority: .userInitiated) {
                    try await transport(
                        config,
                        InlineCompletionEngine.systemPrompt,
                        prompt,
                        160
                    )
                }
                let raw = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard let self, !Task.isCancelled, self.generation == myGeneration else { return }
                guard let text = InlineCompletionEngine.sanitize(raw, prefix: prefix, suffix: suffix) else { return }
                self.show(text, generation: myGeneration)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == myGeneration, !Task.isCancelled else { return }
                if (error as? URLError)?.code == .cancelled { return }
                self.report(error)
            }
        }
    }

    private func report(_ error: Error) {
        // Throttle so a down gateway doesn't spam the status bar on every keystroke.
        guard Date().timeIntervalSince(lastErrorReportAt) > 60 else { return }
        lastErrorReportAt = Date()
        var detail = error.localizedDescription
        if let urlError = error as? URLError,
           [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(urlError.code) {
            detail = L10n("ai.inline.gatewayUnreachable")
        }
        onError?(L10n("ai.inline.errorFormat", detail))
    }

    // MARK: Rendering

    private func show(_ text: String, generation expected: Int) {
        guard generation == expected, let textView, let storage = textView.textStorage else { return }
        let sels = textView.selectionManager.textSelections.map(\.range)
        // Document or caret changed while waiting: the suggestion is stale.
        guard sels.count == 1, sels[0].length == 0, sels[0].location == anchorOffset,
              storage.length == anchorLength else { return }

        textView.layoutManager.layoutLines()
        let caretRect: NSRect
        if let rect = textView.layoutManager.rectForOffset(anchorOffset) {
            caretRect = rect
        } else if anchorOffset > 0, let prev = textView.layoutManager.rectForOffset(anchorOffset - 1) {
            caretRect = NSRect(x: prev.maxX, y: prev.minY, width: 2, height: prev.height)
        } else {
            return
        }

        let lines = text.components(separatedBy: "\n")
        let lineHeight = max(caretRect.height, textView.lineHeight)
        let font = textView.font
        let widest = lines.enumerated().map { idx, line -> CGFloat in
            let w = (line as NSString).size(withAttributes: [.font: font]).width
            return idx == 0 ? w + (caretRect.minX - textView.edgeInsets.left) : w
        }.max() ?? 0

        ghostView.lines = lines
        ghostView.font = font
        ghostView.lineHeight = lineHeight
        ghostView.textColor = textView.textColor.withAlphaComponent(0.42)
        ghostView.coverColor = ZedTheme.background
        ghostView.firstLineIndent = caretRect.minX - textView.edgeInsets.left
        ghostView.frame = NSRect(
            x: textView.edgeInsets.left,
            y: caretRect.minY,
            width: ceil(widest) + 8,
            height: lineHeight * CGFloat(lines.count)
        )
        reattachIfNeeded()
        ghostView.isHidden = false
        ghostView.needsDisplay = true
        suggestion = text
        onVisibilityChange?()
    }
}
