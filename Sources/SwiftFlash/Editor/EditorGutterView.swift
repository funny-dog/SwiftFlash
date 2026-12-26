import AppKit
import CoreText
@preconcurrency import CodeEditTextView

// MARK: - CoreText Line Number Gutter View

@MainActor
final class EditorGutterView: NSView {
    weak var textView: FlashTextView?
    weak var scrollView: NSScrollView?
    var lineSeverities: [Int: LSPDiagnosticSeverity] = [:]
    var foldableLineStarts: Set<Int> = [] {
        didSet {
            if oldValue != foldableLineStarts {
                needsDisplay = true
            }
        }
    }
    var foldedLineStarts: Set<Int> = [] {
        didSet {
            if oldValue != foldedLineStarts {
                needsDisplay = true
            }
        }
    }
    var runnableTestLines: Set<Int> = [] {
        didSet {
            if oldValue != runnableTestLines {
                needsDisplay = true
            }
        }
    }
    var gitDiffLines: [Int: GitGutterLineKind] = [:] {
        didSet {
            if oldValue != gitDiffLines {
                needsDisplay = true
            }
        }
    }
    var bookmarkedLines: Set<Int> = [] {
        didSet {
            if oldValue != bookmarkedLines {
                needsDisplay = true
            }
        }
    }
    var onToggleFoldLine: ((Int) -> Void)?
    var onRunTestAtLine: ((Int) -> Void)?
    var onClickGitDiffLine: ((Int, NSPoint) -> Void)?
    var onContextMenuForLine: ((Int) -> NSMenu?)?

    var activeLineIndex: Int {
        guard let textView, let selection = textView.selectionManager.textSelections.first else { return 0 }
        return textView.layoutManager.textLineForOffset(selection.range.location)?.index ?? 0
    }
    private var caretLines: IndexSet = [0]
    private var selectedLines = IndexSet()
    private var hoverLine: Int?
    private var dragAnchor: Int?
    private var lastDragLine: Int?
    private weak var anchoredSelection: TextSelectionManager.TextSelection?
    private var selectionAnchor: (index: Int, range: NSRange)?

    func updateSelection() {
        guard let textView, let layout = textView.layoutManager else { return }
        var carets = IndexSet()
        var lines = IndexSet()
        for selection in textView.selectionManager.textSelections {
            let range = selection.range
            guard let start = layout.textLineForOffset(range.location)?.index else { continue }
            if range.length == 0 {
                carets.insert(start)
            } else if let end = layout.textLineForOffset(NSMaxRange(range) - 1)?.index {
                lines.insert(integersIn: start...max(start, end))
            }
        }
        if carets != caretLines || lines != selectedLines {
            caretLines = carets
            selectedLines = lines
            needsDisplay = true
        }
    }

    private struct CachedLineNumberGlyph {
        let ctLine: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }

    private var gutterFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private var activeGutterFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private var isMouseInside = false
    private var trackingArea: NSTrackingArea?
    private var lineNumberCache: [Int: CachedLineNumberGlyph] = [:]
    private var activeLineNumberCache: [Int: CachedLineNumberGlyph] = [:]
    private var cachedThemeID: String = ""

    func invalidateLineNumberCache() {
        lineNumberCache.removeAll(keepingCapacity: true)
        activeLineNumberCache.removeAll(keepingCapacity: true)
    }

    private func cachedGlyph(forLineNumber lineNumber: Int, isCurrent: Bool) -> CachedLineNumberGlyph {
        let themeKey = ThemeManager.shared.activeThemeCacheKey
        if themeKey != cachedThemeID {
            cachedThemeID = themeKey
            invalidateLineNumberCache()
        }
        if isCurrent {
            if let hit = activeLineNumberCache[lineNumber] { return hit }
            if activeLineNumberCache.count > 256 { activeLineNumberCache.removeAll(keepingCapacity: true) }
        } else {
            if let hit = lineNumberCache[lineNumber] { return hit }
            if lineNumberCache.count > 2048 { lineNumberCache.removeAll(keepingCapacity: true) }
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: isCurrent ? activeGutterFont : gutterFont,
            .foregroundColor: isCurrent
                ? ZedTheme.gutterActiveText
                : ZedTheme.gutterText.blended(withFraction: 0.18, of: ZedTheme.gutterActiveText) ?? ZedTheme.gutterText
        ]
        let attrStr = NSAttributedString(string: "\(lineNumber)", attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        let glyph = CachedLineNumberGlyph(ctLine: ctLine, width: width, ascent: ascent, descent: descent)
        if isCurrent {
            activeLineNumberCache[lineNumber] = glyph
        } else {
            lineNumberCache[lineNumber] = glyph
        }
        return glyph
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        mouseMoved(with: event)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        hoverLine = nil
        needsDisplay = true
    }

    private func lineIndex(at point: NSPoint) -> Int? {
        guard let textView, let layout = textView.layoutManager else { return nil }
        let y = textView.convert(point, from: self).y
        guard y >= 0, let line = layout.textLineForPosition(y),
              y < line.yPos + line.height else { return nil }
        return line.index
    }

    override func mouseMoved(with event: NSEvent) {
        let line = lineIndex(at: convert(event.locationInWindow, from: nil))
        if line != hoverLine {
            hoverLine = line
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        dragAnchor = nil
        let point = convert(event.locationInWindow, from: nil)
        guard let textView, let index = lineIndex(at: point) else { return }
        if runnableTestLines.contains(index), lineSeverities[index] == nil, point.x <= 16 {
            onRunTestAtLine?(index)
            return
        }
        if gitDiffLines[index] != nil, point.x >= bounds.width - 7 {
            onClickGitDiffLine?(index, point)
            return
        }
        if point.x >= bounds.width - 20 {
            if foldableLineStarts.contains(index) || foldedLineStarts.contains(index) {
                onToggleFoldLine?(index)
                return
            }
            if gitDiffLines[index] != nil {
                onClickGitDiffLine?(index, point)
                return
            }
        }
        guard !textView.hasMarkedText(), textView.isSelectable else { return }
        window?.makeFirstResponder(textView)
        var anchor = index
        if event.modifierFlags.contains(.shift), let range = textView.selectionManager.textSelections.first?.range {
            if let previous = selectionAnchor, previous.range == range,
               anchoredSelection === textView.selectionManager.textSelections.first {
                anchor = previous.index
            } else {
                let edge = index < (textView.layoutManager.textLineForOffset(range.location)?.index ?? 0)
                    ? max(range.location, NSMaxRange(range) - 1) : range.location
                anchor = textView.layoutManager.textLineForOffset(edge)?.index ?? index
            }
        }
        dragAnchor = anchor
        selectLines(from: anchor, through: index)
    }

    func selectLines(from anchor: Int, through index: Int) {
        guard let textView, let layout = textView.layoutManager,
              let first = layout.textLineForIndex(min(anchor, index)),
              let last = layout.textLineForIndex(max(anchor, index)) else { return }
        let range = NSUnionRange(first.range, last.range)
        selectionAnchor = (anchor, range)
        lastDragLine = index
        textView.selectionManager.setSelectedRange(range)
        anchoredSelection = textView.selectionManager.textSelections.first
        textView.needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchor, let scrollView else { return }
        var point = convert(event.locationInWindow, from: nil)
        let clip = scrollView.contentView
        let edge = max(0, convert(clip.bounds, from: clip).maxY - 1)
        let clampedY = min(max(point.y, 0), edge)
        if point.y != clampedY {
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + point.y - clampedY))
            scrollView.reflectScrolledClipView(clip)
            point.y = clampedY
        }
        guard let layout = textView?.layoutManager else { return }
        let target = lineIndex(at: point) ?? (point.y < bounds.midY ? 0 : layout.lineCount - 1)
        if target != lastDragLine { selectLines(from: anchor, through: target) }
    }

    override func mouseUp(with event: NSEvent) {
        dragAnchor = nil
        lastDragLine = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = lineIndex(at: point) else { return nil }
        return onContextMenuForLine?(index)
    }

    func updateFontSize(_ editorSize: CGFloat) {
        gutterFont = ThemeManager.shared.gutterFont(editorSize: editorSize, weight: .regular)
        activeGutterFont = ThemeManager.shared.gutterFont(editorSize: editorSize, weight: .medium)
        invalidateLineNumberCache()
        needsDisplay = true
    }

    /// Computes dynamic gutter width so large files (10,000+ lines) or large fonts
    /// never clip line numbers or collide with diagnostic severity dots or fold chevrons.
    func requiredWidth(forLineCount lineCount: Int) -> CGFloat {
        let digits = max(3, String(max(1, lineCount)).count)
        let sample = String(repeating: "8", count: digits)
        let attrs: [NSAttributedString.Key: Any] = [.font: activeGutterFont]
        let textWidth = ceil((sample as NSString).size(withAttributes: attrs).width)
        // Spacious Zed-style gutter: left indicator slot + digits + fold chevron + git diff bar
        return max(54, textWidth + 38)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { ThemeManager.shared.windowLayoutStyle != .floatingIslands }

    override func draw(_ dirtyRect: NSRect) {
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let context = NSGraphicsContext.current?.cgContext
        if !isFloating {
            ZedTheme.gutterBackground.setFill()
            dirtyRect.fill()
        }

        guard let textView, let layoutManager = textView.layoutManager else { return }
        context?.saveGState()

        let uniformMetrics = layoutManager.currentUniformLineMetrics()

        // Iterate only visible lines from CodeEditTextView's B-Tree LineStorage (O(log N + visible))
        for linePos in layoutManager.visibleLines() {
            guard linePos.height > 0 else { continue }
            let yInGutter = textView.convert(NSPoint(x: 0, y: linePos.yPos), to: self).y
            if yInGutter + linePos.height < 0 || yInGutter > bounds.height {
                continue
            }

            let firstHeight = min(linePos.height, layoutManager.estimateLineHeight())
            let isCaret = caretLines.contains(linePos.index)
            let isSelected = selectedLines.contains(linePos.index)
            let hovered = hoverLine == linePos.index
            let isBookmarked = bookmarkedLines.contains(linePos.index)
            let isCurrent = isCaret || isSelected || hovered
            if isCaret {
                let rowRect = NSRect(x: 0, y: yInGutter, width: bounds.width, height: linePos.height)
                ZedTheme.activeLineBackground.setFill()
                rowRect.fill()
            } else if isSelected || hovered {
                let row = NSRect(x: 0, y: yInGutter, width: bounds.width, height: linePos.height)
                if isSelected {
                    ZedTheme.selectionBackground.withAlphaComponent(0.65).setFill()
                    row.fill()
                    ZedTheme.cursor.withAlphaComponent(0.75).setFill()
                    NSRect(x: 0, y: row.minY, width: 2, height: row.height).fill()
                } else {
                    ZedTheme.gutterActiveText.withAlphaComponent(0.06).setFill()
                    row.fill()
                }
            }
            if isBookmarked {
                let rowRect = NSRect(x: 0, y: yInGutter, width: bounds.width, height: linePos.height)
                ZedTheme.function.withAlphaComponent(ZedTheme.isDark ? 0.10 : 0.08).setFill()
                rowRect.fill()
                ZedTheme.function.setFill()
                NSBezierPath(
                    roundedRect: NSRect(x: 0, y: yInGutter + 2, width: 2.5, height: max(4, linePos.height - 4)),
                    xRadius: 1,
                    yRadius: 1
                ).fill()
            }

            if let sev = lineSeverities[linePos.index] {
                NSColor(hex: sev.colorHex).setFill()
                let dotRect = NSRect(x: 5, y: yInGutter + (firstHeight - 5) / 2.0, width: 5, height: 5)
                NSBezierPath(ovalIn: dotRect).fill()
            } else if runnableTestLines.contains(linePos.index) {
                drawTestRunPlayTriangle(centerX: 8.0, centerY: yInGutter + firstHeight / 2.0)
            }

            let glyph = cachedGlyph(forLineNumber: linePos.index + 1, isCurrent: isCurrent)
            if let context {
                context.saveGState()
                let baselineY: CGFloat
                if let uniformMetrics {
                    baselineY = yInGutter + uniformMetrics.baselineOffset
                } else {
                    baselineY = yInGutter + (firstHeight + glyph.ascent - glyph.descent) / 2.0
                }
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(x: bounds.width - 21 - glyph.width, y: baselineY)
                CTLineDraw(glyph.ctLine, context)
                context.restoreGState()
            }

            let isFolded = foldedLineStarts.contains(linePos.index)
            if isFolded || (isMouseInside && foldableLineStarts.contains(linePos.index)) {
                drawFoldChevron(
                    collapsed: isFolded,
                    centerX: bounds.width - 12.5,
                    centerY: yInGutter + firstHeight / 2.0
                )
            }

            if let diffKind = gitDiffLines[linePos.index] {
                drawGitDiffMarker(kind: diffKind, yInGutter: yInGutter, lineHeight: linePos.height)
            }
        }

        context?.restoreGState()
    }

    private func drawGitDiffMarker(kind: GitGutterLineKind, yInGutter: CGFloat, lineHeight: CGFloat) {
        let barX = bounds.width - 3.5
        switch kind {
        case .added:
            ZedTheme.string.setFill()
            NSBezierPath(roundedRect: NSRect(x: barX, y: yInGutter + 1, width: 2.0, height: max(2, lineHeight - 2)), xRadius: 1, yRadius: 1).fill()
        case .modified:
            ZedTheme.function.setFill()
            NSBezierPath(roundedRect: NSRect(x: barX, y: yInGutter + 1, width: 2.0, height: max(2, lineHeight - 2)), xRadius: 1, yRadius: 1).fill()
        case .deleted:
            let path = NSBezierPath()
            let baseY = yInGutter + lineHeight - 1
            path.move(to: NSPoint(x: barX - 0.5, y: baseY - 3.5))
            path.line(to: NSPoint(x: barX + 2.5, y: baseY))
            path.line(to: NSPoint(x: barX - 0.5, y: baseY + 3.5))
            path.close()
            ZedTheme.attribute.setFill()
            path.fill()
        }
    }

    private func drawTestRunPlayTriangle(centerX: CGFloat, centerY: CGFloat) {
        let path = NSBezierPath()
        let r: CGFloat = 3.2
        path.move(to: NSPoint(x: centerX - r * 0.7, y: centerY - r))
        path.line(to: NSPoint(x: centerX + r * 0.95, y: centerY))
        path.line(to: NSPoint(x: centerX - r * 0.7, y: centerY + r))
        path.close()
        ZedTheme.string.setFill()
        path.fill()
    }

    private func drawFoldChevron(collapsed: Bool, centerX: CGFloat, centerY: CGFloat) {
        let path = NSBezierPath()
        let r: CGFloat = 3.5
        if collapsed {
            path.move(to: NSPoint(x: centerX - r * 0.6, y: centerY - r))
            path.line(to: NSPoint(x: centerX + r * 0.9, y: centerY))
            path.line(to: NSPoint(x: centerX - r * 0.6, y: centerY + r))
        } else {
            path.move(to: NSPoint(x: centerX - r, y: centerY - r * 0.6))
            path.line(to: NSPoint(x: centerX + r, y: centerY - r * 0.6))
            path.line(to: NSPoint(x: centerX, y: centerY + r * 0.9))
        }
        path.close()
        (collapsed ? ZedTheme.function : ZedTheme.gutterText).setFill()
        path.fill()
    }
}
