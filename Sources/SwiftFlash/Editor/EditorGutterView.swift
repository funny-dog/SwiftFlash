import AppKit
import CoreText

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
    var onToggleFoldLine: ((Int) -> Void)?
    var onRunTestAtLine: ((Int) -> Void)?
    var onClickGitDiffLine: ((Int, NSPoint) -> Void)?

    var activeLineIndex: Int = 0 {
        didSet {
            if oldValue != activeLineIndex {
                needsDisplay = true
            }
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
            .foregroundColor: isCurrent ? ZedTheme.gutterActiveText : ZedTheme.gutterText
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
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let textView, let layoutManager = textView.layoutManager else {
            super.mouseDown(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        for linePos in layoutManager.visibleLines() {
            guard linePos.height > 0 else { continue }
            let yInGutter = textView.convert(NSPoint(x: 0, y: linePos.yPos), to: self).y
            if pt.y >= yInGutter && pt.y <= yInGutter + linePos.height {
                if runnableTestLines.contains(linePos.index), pt.x <= 16 {
                    onRunTestAtLine?(linePos.index)
                    return
                }
                if gitDiffLines[linePos.index] != nil, pt.x >= bounds.width - 7 {
                    onClickGitDiffLine?(linePos.index, pt)
                    return
                }
                if foldableLineStarts.contains(linePos.index) || foldedLineStarts.contains(linePos.index) {
                    if pt.x >= bounds.width - 18 {
                        onToggleFoldLine?(linePos.index)
                        return
                    }
                }
                if gitDiffLines[linePos.index] != nil, pt.x >= bounds.width - 18 {
                    onClickGitDiffLine?(linePos.index, pt)
                    return
                }
                break
            }
        }
        super.mouseDown(with: event)
    }

    func updateFontSize(_ editorSize: CGFloat) {
        let size = max(10, editorSize - 1.0)
        gutterFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        activeGutterFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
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
        // Compact Zed-style spacing: left indicator slot + digits + right fold/git slot
        return max(48, textWidth + 26)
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

        // Iterate only visible lines from CodeEditTextView's B-Tree LineStorage (O(log N + visible))
        for linePos in layoutManager.visibleLines() {
            guard linePos.height > 0 else { continue }
            let yInGutter = textView.convert(NSPoint(x: 0, y: linePos.yPos), to: self).y
            if yInGutter + linePos.height < 0 || yInGutter > bounds.height {
                continue
            }

            let firstHeight = min(linePos.height, layoutManager.estimateLineHeight())
            let isCurrent = (linePos.index == activeLineIndex)
            if isCurrent {
                let rowRect = NSRect(x: 0, y: yInGutter, width: bounds.width, height: linePos.height)
                ZedTheme.activeLineBackground.setFill()
                rowRect.fill()
                ZedTheme.border.withAlphaComponent(0.75).setFill()
                NSRect(x: 0, y: rowRect.minY, width: bounds.width, height: 1).fill()
                NSRect(x: 0, y: max(rowRect.minY, rowRect.maxY - 1), width: bounds.width, height: 1).fill()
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
                let baselineY = yInGutter + (firstHeight + glyph.ascent - glyph.descent) / 2.0
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(x: bounds.width - 14 - glyph.width, y: baselineY)
                CTLineDraw(glyph.ctLine, context)
                context.restoreGState()
            }

            let isFolded = foldedLineStarts.contains(linePos.index)
            if isFolded || (isMouseInside && foldableLineStarts.contains(linePos.index)) {
                drawFoldChevron(
                    collapsed: isFolded,
                    centerX: bounds.width - 10.5,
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
        let barX = bounds.width - 4.0
        switch kind {
        case .added:
            ZedTheme.string.setFill()
            NSRect(x: barX, y: yInGutter + 1, width: 2.5, height: max(2, lineHeight - 2)).fill()
        case .modified:
            ZedTheme.function.setFill()
            NSRect(x: barX, y: yInGutter + 1, width: 2.5, height: max(2, lineHeight - 2)).fill()
        case .deleted:
            let path = NSBezierPath()
            let baseY = yInGutter + lineHeight - 1
            path.move(to: NSPoint(x: barX - 0.5, y: baseY - 3.5))
            path.line(to: NSPoint(x: barX + 3.0, y: baseY))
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
        let r: CGFloat = 2.8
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
