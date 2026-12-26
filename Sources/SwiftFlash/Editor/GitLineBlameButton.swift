import AppKit
@preconcurrency import CodeEditTextView

/// An overlay on the document view. Never insert annotations into the text storage.
@MainActor
final class GitLineBlameButton: NSButton {
    weak var editor: HighPerformanceEditorContainerView?
    private(set) var commitID: String?
    private var task: Task<Void, Never>?
    private var current: Request?
    private var label: String?
    private var hoverTag: NSView.ToolTipTag?

    private struct Request: Equatable {
        let context: GitHistoryContext
        let tabID: UUID
        let version: UInt64
        let path: String
        let line: Int
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        isHidden = true
        target = self
        action = #selector(openCommit)
        setButtonType(.momentaryChange)
        focusRingType = .none
    }

    required init?(coder: NSCoder) { nil }

    @objc private func openCommit() {
        guard let editor, let commitID, current == request else { return }
        editor.workspace?.openGitHistory(.commit(commitID), in: editor.pane)
    }

    private var request: Request? {
        guard let editor, !editor.isTornDown, let ws = editor.workspace, !ws.isTornDown, ws.showsLineBlame,
              !ws.isSplitEditorActive || editor.pane == ws.focusedEditorPane,
              let tab = ws.focusedTab, editor.displayedTab?.id == tab.id, tab.virtualKey == nil, !tab.isLargeFileMode,
              let path = ws.gitHistoryPath(for: tab),
              let range = editor.textView.selectionManager.textSelections.first?.range,
              range.length == 0, editor.textView.selectionManager.textSelections.count == 1,
              let line = editor.textView.layoutManager.textLineForOffset(range.location) else { return nil }
        return Request(context: ws.historyContext, tabID: tab.id, version: tab.contentVersion,
                       path: path, line: line.index + 1)
    }

    func reset() {
        task?.cancel()
        task = nil
        current = nil
        commitID = nil
        label = nil
        reposition()
    }

    func update() {
        let next = request
        guard next != current else {
            if current != nil { reposition() }
            return
        }
        reset()
        guard let next, let repo = next.context.repo else { return }
        current = next
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, self?.isCurrent(next) == true,
                  let tab = self?.editor?.workspace?.focusedTab else { return }
            let message: String
            var id: String?
            do {
                let service = GitHistoryService(repo: repo)
                if let commit = try await service.blame(path: next.path, text: tab.content, line: next.line) {
                    id = commit.id
                    message = "\(commit.author) · \(commit.date.formatted(date: .abbreviated, time: .omitted)) · \(commit.subject)"
                } else {
                    message = L10n("git.timeline.uncommitted")
                }
            } catch {
                guard !Task.isCancelled else { return }
                message = L10n((error as? HistoryFailure ?? .failed).key)
            }
            guard let self, !Task.isCancelled, self.isCurrent(next) else { return }
            self.commitID = id
            self.label = message
            self.reposition()
        }
    }

    // The initial Git metadata can arrive while the caret is stationary.
    private func isCurrent(_ expected: Request) -> Bool {
        guard current == expected else { return false }
        guard request == expected else {
            update()
            return false
        }
        return true
    }

    func reposition() {
        isHidden = true
        if let hoverTag {
            editor?.textView.removeToolTip(hoverTag)
            self.hoverTag = nil
        }
        guard let editor, let label, !editor.inlineCompletion.isShowingSuggestion else { return }
        let view = editor.textView
        guard let offset = view.selectionManager.textSelections.first?.range.location,
              let storage = view.textStorage, offset <= storage.length else { return }
        var end = 0
        (storage.string as NSString).getLineStart(nil, end: nil, contentsEnd: &end,
                                                 for: NSRange(location: offset, length: 0))
        guard let rect = view.layoutManager.rectForOffset(end), rect.height > 0 else { return }
        let visible = editor.scrollView.documentVisibleRect
        guard rect.midY >= visible.minY, rect.midY <= visible.maxY else { return }
        let x = rect.maxX + 22
        let available = visible.maxX - x - 12
        if available < 120 || x < visible.minX {
            let row = NSRect(x: visible.minX, y: rect.minY, width: visible.width, height: rect.height)
            hoverTag = view.addToolTip(row, owner: self, userData: nil)
            return
        }
        if superview !== view { view.addSubview(self) }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: min(ThemeManager.shared.uiCompactFontSize, rect.height * 0.7)),
            .foregroundColor: ZedTheme.mutedText.withAlphaComponent(0.82),
            .paragraphStyle: style
        ])
        toolTip = label
        frame = NSRect(x: x, y: rect.minY, width: min(available, ceil(attributedTitle.size().width) + 6),
                       height: rect.height)
        isHidden = false
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag,
                    point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        label ?? ""
    }
}
