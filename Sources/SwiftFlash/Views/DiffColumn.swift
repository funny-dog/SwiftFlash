import SwiftUI

struct DiffColumn: View {
    let items: [DiffDisplayItem]
    let left: Bool
    let font: Font
    let rowHeight: CGFloat
    let link: DiffScrollLink
    let onExpandFold: (String) -> Void
    let open: (GitSideBySideRow) -> Void
    @State private var widest: CGFloat = 0
    @State private var viewport: CGFloat = 0

    init(
        items: [DiffDisplayItem],
        left: Bool,
        font: Font,
        rowHeight: CGFloat,
        link: DiffScrollLink,
        onExpandFold: @escaping (String) -> Void,
        open: @escaping (GitSideBySideRow) -> Void
    ) {
        self.items = items
        self.left = left
        self.font = font
        self.rowHeight = rowHeight
        self.link = link
        self.onExpandFold = onExpandFold
        self.open = open
    }

    init(
        rows: [GitSideBySideRow],
        left: Bool,
        font: Font,
        rowHeight: CGFloat,
        link: DiffScrollLink,
        open: @escaping (GitSideBySideRow) -> Void
    ) {
        self.init(
            items: rows.map(DiffDisplayItem.row),
            left: left,
            font: font,
            rowHeight: rowHeight,
            link: link,
            onExpandFold: { _ in },
            open: open
        )
    }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    switch item {
                    case .foldedRegion(let id, let hiddenCount, _, _):
                        Button {
                            onExpandFold(id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.and.down.text.horizontal")
                                    .font(.system(size: 10))
                                Text(L10n("git.diff.foldedLinesFormat", hiddenCount))
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .padding(.horizontal, 12)
                            .frame(minWidth: max(viewport, widest), alignment: .leading)
                            .frame(height: rowHeight)
                            .background(Color(nsColor: ZedTheme.activeTabBackground).opacity(0.65))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                    case .row(let row):
                        rowContent(row)
                    }
                }
            }
            .background(DiffScrollAttachment(link: link, left: left))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            viewport = max(0, width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
        }
    }

    @ViewBuilder
    private func rowContent(_ row: GitSideBySideRow) -> some View {
        let kind = left ? row.oldKind : row.newKind
        let number = left ? row.oldLineNumber : row.newLineNumber
        let rawText = left ? row.oldText : row.newText
        let isPairedChange = (row.oldKind == .deleted && row.newKind == .added)

        HStack(spacing: 6) {
            if kind != .header {
                Text(number.map(String.init) ?? "")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color(nsColor: ZedTheme.gutterText))
                    .frame(width: 38, alignment: .trailing)
            }
            if isPairedChange {
                let pair = DiffWordDiffer.computePair(old: row.oldText, new: row.newText)
                let segments = left ? pair.old : pair.new
                let highlightColor = (left ? ZedTheme.attribute : ZedTheme.string).withAlphaComponent(0.32)
                Text(DiffWordDiffer.attributedString(
                    for: segments,
                    textColor: ZedTheme.plainText,
                    highlightBackground: highlightColor
                ))
                .font(font)
                .lineLimit(1)
            } else {
                Text(verbatim: rawText)
                    .font(font)
                    .lineLimit(1)
                    .foregroundStyle(Color(nsColor: kind == .header ? ZedTheme.function : ZedTheme.plainText))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 6)
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.width) } action: { width in
            if width > widest { widest = width }
        }
        .frame(minWidth: max(viewport, widest), alignment: .leading)
        .frame(height: rowHeight)
        .background(background(kind, isFileHeader: rawText.hasPrefix("diff --git ")))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if kind != .header { open(row) } }
    }

    private func background(_ kind: GitDiffLineKind, isFileHeader: Bool) -> Color {
        if isFileHeader {
            return Color(nsColor: ZedTheme.tabBarBackground)
        }
        switch kind {
        case .added: return Color(nsColor: ZedTheme.string).opacity(0.13)
        case .deleted: return Color(nsColor: ZedTheme.attribute).opacity(0.13)
        case .empty: return Color(nsColor: ZedTheme.border).opacity(0.12)
        case .header: return Color(nsColor: ZedTheme.activeTabBackground)
        default: return Color.clear
        }
    }
}

private struct DiffScrollAttachment: NSViewRepresentable {
    let link: DiffScrollLink
    let left: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in
            if let scroll = view?.enclosingScrollView { link.attach(scroll, left: left) }
        }
    }
}

@MainActor
final class DiffScrollLink: NSObject {
    private weak var before: NSScrollView?
    private weak var after: NSScrollView?
    private var syncing = false

    func attach(_ scroll: NSScrollView, left: Bool) {
        let old = left ? before : after
        guard old !== scroll else { return }
        if let old {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old.contentView)
        }
        if left { before = scroll } else { after = scroll }
        // Reserve equal bottom space even when only one side overflows.
        scroll.scrollerStyle = .legacy
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.verticalScrollElasticity = .none
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
    }

    @objc private func moved(_ note: Notification) {
        guard let clip = note.object as? NSClipView else { return }
        scroll(to: clip.bounds.minY)
    }

    func scroll(to y: CGFloat) {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        for scroll in [before, after].compactMap({ $0 }) {
            let clip = scroll.contentView
            guard clip.bounds.minY != y else { continue }
            let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: y), size: clip.bounds.size))
            clip.scroll(to: target.origin)
            scroll.reflectScrolledClipView(clip)
        }
    }
}
