import SwiftUI

struct DiffColumn: View {
    let rows: [GitSideBySideRow]
    let left: Bool
    let font: Font
    let rowHeight: CGFloat
    let link: DiffScrollLink
    let open: (GitSideBySideRow) -> Void
    @State private var widest: CGFloat = 0
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    let kind = left ? row.oldKind : row.newKind
                    let number = left ? row.oldLineNumber : row.newLineNumber
                    HStack(spacing: 6) {
                        if kind != .header {
                            Text(number.map(String.init) ?? "")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Color(nsColor: ZedTheme.gutterText))
                                .frame(width: 38, alignment: .trailing)
                        }
                        Text(verbatim: left ? row.oldText : row.newText)
                            .font(font).lineLimit(1)
                            .foregroundStyle(Color(nsColor: kind == .header ? ZedTheme.function : ZedTheme.plainText))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.width) } action: { width in
                        if width > widest { widest = width }
                    }
                    .frame(minWidth: max(viewport, widest), alignment: .leading)
                    .frame(height: rowHeight)
                    .background(background(kind))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { if kind != .header { open(row) } }
                }
            }
            .background(DiffScrollAttachment(link: link, left: left))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            viewport = max(0, width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
        }
    }

    private func background(_ kind: GitDiffLineKind) -> Color {
        switch kind {
        case .added: Color(nsColor: ZedTheme.string).opacity(0.14)
        case .deleted: Color(nsColor: ZedTheme.attribute).opacity(0.14)
        case .empty: Color(nsColor: ZedTheme.border).opacity(0.12)
        case .header: Color(nsColor: ZedTheme.activeTabBackground)
        default: Color.clear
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
