import AppKit
import Combine
import SwiftUI

// MARK: - In-Memory Image Cache (MainActor-isolated, bounded)

@MainActor
private final class MarkdownImageCache {
    static let shared = MarkdownImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        c.totalCostLimit = 50 * 1024 * 1024
        return c
    }()

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: NSImage, forKey key: String, cost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }
}

// MARK: - Native Zero-Dependency Markdown Preview View

struct MarkdownPreviewView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    let pane: EditorPane
    @ObservedObject private var themeManager = ThemeManager.shared

    @State private var document: MarkdownDocument = .empty
    @State private var parseGeneration: Int = 0
    @State private var parseTask: Task<Void, Never>? = nil

    private var baseFontSize: CGFloat {
        max(12, themeManager.editorFontSize)
    }

    private var documentBaseDirectory: URL? {
        if let sourceURL = workspace.markdownPreviewSourceURL(for: tab.id) {
            return sourceURL.deletingLastPathComponent()
        }
        return workspace.hasWorkspaceOpen ? workspace.rootURL : nil
    }

    private var headerTitle: String {
        if let sourceURL = workspace.markdownPreviewSourceURL(for: tab.id) {
            return workspace.relativePath(for: sourceURL)
        }
        return tab.title
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            previewHeader
                .layoutPriority(1)

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(document.blocks) { block in
                        MarkdownBlockView(
                            block: block,
                            baseFontSize: baseFontSize,
                            baseDirectory: documentBaseDirectory,
                            themePalette: themeManager.resolvedColors.palette
                        )
                    }
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .environment(\.openURL, OpenURLAction { url in
                handleLinkOpen(url)
            })
        }
        .background(Color(nsColor: ZedTheme.background))
        .onAppear {
            parseImmediately(tab.content)
        }
        .onChange(of: tab.id) { _, _ in
            parseImmediately(tab.content)
        }
        .onChange(of: tab.externalReloadRevision) { _, _ in
            scheduleBackgroundParse(tab.content)
        }
        .onReceive(
            workspace.markdownContentDidChange
                .filter { $0 == tab.id }
                .debounce(for: .milliseconds(180), scheduler: DispatchQueue.main)
        ) { _ in
            scheduleBackgroundParse(tab.content)
        }
        .onDisappear {
            parseTask?.cancel()
            parseTask = nil
        }
    }

    // MARK: - Header

    private var previewHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye")
                .font(.system(size: 10.5))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            Text(headerTitle)
                .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if workspace.isSplitEditorActive {
                ChromeGhostIconButton(
                    icon: "arrow.up.left.and.arrow.down.right",
                    iconSize: 9.5,
                    helpText: L10n("editor.markdown.expandPreviewHelp")
                ) {
                    workspace.focusPreviewOnly(tabID: tab.id)
                }
            } else if workspace.canOpenMarkdownSource(forPreviewTabID: tab.id) {
                ChromeGhostIconButton(
                    icon: "square.and.pencil",
                    iconSize: 10.5,
                    helpText: L10n("editor.markdown.editSourceHelp")
                ) {
                    workspace.openMarkdownSourceBeside(previewTabID: tab.id)
                }
            }

            ChromeGhostIconButton(
                icon: "xmark",
                iconSize: 9.5,
                helpText: L10n("editor.markdown.closePreviewHelp")
            ) {
                workspace.closeTab(id: tab.id)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: 0.45)
        }
    }

    // MARK: - Parsing Lifecycle

    private func parseImmediately(_ content: String) {
        parseTask?.cancel()
        parseGeneration &+= 1
        document = MarkdownDocument.parse(content)
    }

    private func scheduleBackgroundParse(_ content: String) {
        parseTask?.cancel()
        parseGeneration &+= 1
        let gen = parseGeneration
        parseTask = Task.detached(priority: .userInitiated) {
            let parsed = MarkdownDocument.parse(content)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if gen == parseGeneration {
                    document = parsed
                }
            }
        }
    }

    // MARK: - Safe Link Handling

    private func handleLinkOpen(_ url: URL) -> OpenURLAction.Result {
        let targetPane: EditorPane? = workspace.isSplitEditorActive
            ? (pane == .secondary ? .primary : .secondary)
            : nil

        if let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https", "mailto":
                NSWorkspace.shared.open(url)
                return .handled
            case "file":
                let standardized = url.standardizedFileURL
                if FileManager.default.fileExists(atPath: standardized.path) {
                    workspace.openFile(url: standardized, targetPane: targetPane)
                    return .handled
                }
                return .discarded
            default:
                return .discarded
            }
        }

        guard let baseDir = documentBaseDirectory else { return .discarded }
        let rawPath = url.path.removingPercentEncoding ?? url.path
        guard !rawPath.isEmpty else { return .discarded }
        let resolved = URL(fileURLWithPath: rawPath, relativeTo: baseDir).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue {
            workspace.openFile(url: resolved, targetPane: targetPane)
            return .handled
        }
        return .discarded
    }
}

// MARK: - Block Renderer

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let baseFontSize: CGFloat
    let baseDirectory: URL?
    let themePalette: ThemePalette
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        switch block {
        case .heading(_, let level, let text):
            headingView(level: level, text: text)
        case .paragraph(_, let text):
            paragraphContent(text, size: baseFontSize, color: ZedTheme.primaryText, lineSpacing: baseFontSize * 0.32)
        case .codeBlock(_, let language, let code):
            MarkdownCodeBlockView(
                language: language,
                code: code,
                fontSize: max(11, baseFontSize - 1),
                palette: themePalette
            )
        case .blockquote(_, let blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(nsColor: ZedTheme.function).opacity(0.65))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(blocks) { child in
                        MarkdownBlockView(
                            block: child,
                            baseFontSize: baseFontSize,
                            baseDirectory: baseDirectory,
                            themePalette: themePalette
                        )
                    }
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(nsColor: ZedTheme.sidebarBackground).opacity(0.55))
            )
        case .bulletList(_, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items) { item in
                    listItemRow(item: item, bullet: nil)
                }
            }
            .padding(.leading, 4)
        case .orderedList(_, let start, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                    listItemRow(item: item, bullet: "\(start + offset).")
                }
            }
            .padding(.leading, 4)
        case .table(_, let headers, let alignments, let rows):
            tableView(headers: headers, alignments: alignments, rows: rows)
        case .thematicBreak:
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.75))
                .frame(height: 1)
                .padding(.vertical, 6)
        case .images(_, let items):
            imageRowView(items)
        }
    }

    @ViewBuilder
    private func imageRowView(_ items: [MarkdownImageItem]) -> some View {
        if items.count == 1, let single = items.first {
            MarkdownImageView(
                item: single,
                baseDirectory: baseDirectory,
                baseFontSize: baseFontSize
            )
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 8) {
                    ForEach(items) { item in
                        MarkdownImageView(
                            item: item,
                            baseDirectory: baseDirectory,
                            baseFontSize: baseFontSize
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func paragraphContent(
        _ raw: String,
        size: CGFloat,
        weight: Font.Weight = .regular,
        color: NSColor,
        lineSpacing: CGFloat
    ) -> some View {
        let segments = MarkdownDocument.extractInlineSegments(raw)
        if segments.count == 1, case .text(let onlyText) = segments[0] {
            inlineText(onlyText, size: size, weight: weight, color: color)
                .lineSpacing(lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let text):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            inlineText(trimmed, size: size, weight: weight, color: color)
                                .lineSpacing(lineSpacing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    case .image(let item):
                        MarkdownImageView(
                            item: item,
                            baseDirectory: baseDirectory,
                            baseFontSize: size
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func headingView(level: Int, text: String) -> some View {
        let scale: CGFloat = switch level {
        case 1: 1.75
        case 2: 1.4
        case 3: 1.18
        case 4: 1.05
        case 5: 0.96
        default: 0.9
        }
        let color: NSColor = level == 6 ? ZedTheme.secondaryText : ZedTheme.primaryText
        VStack(alignment: .leading, spacing: 6) {
            paragraphContent(text, size: baseFontSize * scale, weight: .bold, color: color, lineSpacing: 2)
            if level == 1 || level == 2 {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.border).opacity(level == 1 ? 0.8 : 0.45))
                    .frame(height: 1)
            }
        }
        .padding(.top, level == 1 ? 4 : (level == 2 ? 8 : 4))
    }

    private func listItemRow(item: MarkdownListItem, bullet: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let checked = item.checked {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: max(11, baseFontSize - 1)))
                    .foregroundColor(Color(nsColor: checked ? ZedTheme.string : ZedTheme.mutedText))
                    .frame(width: 18, alignment: .center)
            } else if let bullet {
                Text(bullet)
                    .font(.system(size: baseFontSize, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(minWidth: 20, alignment: .trailing)
            } else {
                Text("•")
                    .font(.system(size: baseFontSize, weight: .bold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 16, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 6) {
                if !item.text.isEmpty {
                    paragraphContent(item.text, size: baseFontSize, color: ZedTheme.primaryText, lineSpacing: baseFontSize * 0.28)
                }
                ForEach(item.children) { child in
                    MarkdownBlockView(
                        block: child,
                        baseFontSize: baseFontSize,
                        baseDirectory: baseDirectory,
                        themePalette: themePalette
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tableView(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, cell in
                        inlineText(cell, size: max(11, baseFontSize - 0.5), weight: .semibold, color: ZedTheme.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: alignment(for: col, in: alignments))
                            .background(Color(nsColor: ZedTheme.sidebarBackground))
                            .overlay(
                                Rectangle()
                                    .stroke(Color(nsColor: ZedTheme.border).opacity(0.65), lineWidth: 0.5)
                            )
                    }
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                            inlineText(cell, size: max(11, baseFontSize - 0.5), color: ZedTheme.primaryText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: alignment(for: col, in: alignments))
                                .background(
                                    rowIdx.isMultiple(of: 2)
                                        ? Color.clear
                                        : Color(nsColor: ZedTheme.sidebarBackground).opacity(0.32)
                                )
                                .overlay(
                                    Rectangle()
                                        .stroke(Color(nsColor: ZedTheme.border).opacity(0.5), lineWidth: 0.5)
                                )
                        }
                    }
                }
            }
            .cornerRadius(6)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: ZedTheme.border).opacity(0.75), lineWidth: 1)
            )
        }
    }

    private func alignment(for column: Int, in alignments: [MarkdownTableAlignment]) -> Alignment {
        guard column < alignments.count else { return .leading }
        switch alignments[column] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func inlineText(
        _ raw: String,
        size: CGFloat,
        weight: Font.Weight = .regular,
        color: NSColor
    ) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attributed = (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)

        for run in attributed.runs {
            let range = run.range
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let isBold = intent.contains(.stronglyEmphasized) || weight == .bold || weight == .semibold
            let isItalic = intent.contains(.emphasized)
            let isStrike = intent.contains(.strikethrough)

            if isCode {
                attributed[range].font = themeManager.editorSwiftUIFont(size: max(10, size - 1))
                attributed[range].foregroundColor = Color(nsColor: ZedTheme.string)
                attributed[range].backgroundColor = Color(nsColor: ZedTheme.hoverBackground).opacity(0.85)
            } else {
                var font = Font.system(size: size, weight: isBold ? (weight == .bold ? .bold : .semibold) : weight)
                if isItalic {
                    font = font.italic()
                }
                attributed[range].font = font

                if run.link != nil {
                    attributed[range].foregroundColor = Color(nsColor: ZedTheme.function)
                    attributed[range].underlineStyle = .single
                } else {
                    attributed[range].foregroundColor = Color(nsColor: isStrike ? ZedTheme.mutedText : color)
                }
            }

            if isStrike {
                attributed[range].strikethroughStyle = .single
            }
        }

        return Text(attributed)
    }
}

// MARK: - Syntax-Highlighted Code Block

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let fontSize: CGFloat
    let palette: ThemePalette
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var didCopy = false

    private var highlightedCode: AttributedString {
        var attr = AttributedString(code)
        attr.font = themeManager.editorSwiftUIFont(size: fontSize)
        attr.foregroundColor = Color(nsColor: ZedTheme.plainText)

        let lang = MarkdownDocument.codeLanguage(for: language)
        guard lang != .plainText, code.utf8.count <= 100_000 else {
            return attr
        }

        let tokens = SyntaxHighlighter.shared.tokenize(
            slice: code,
            baseOffset: 0,
            language: lang,
            palette: palette
        )
        for token in tokens {
            guard let stringRange = Range(token.range, in: code),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: attr),
                  let upper = AttributedString.Index(stringRange.upperBound, within: attr) else {
                continue
            }
            attr[lower..<upper].foregroundColor = Color(nsColor: NSColor(hex: token.colorHex))
        }
        return attr
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language! : "text")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    didCopy = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1400))
                        didCopy = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10))
                        Text(L10n(didCopy ? "editor.markdown.copiedCode" : "editor.markdown.copyCode"))
                            .font(.system(size: 10.5))
                    }
                    .foregroundColor(Color(nsColor: didCopy ? ZedTheme.string : ZedTheme.secondaryText))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.65))
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: ZedTheme.activeTabBackground).opacity(0.75))
            .overlay(alignment: .bottom) {
                ChromeHairline(opacity: 0.4)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(highlightedCode)
                    .lineSpacing(fontSize * 0.25)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: ZedTheme.border).opacity(0.7), lineWidth: 1)
        )
    }
}

// MARK: - Local & Remote Image Renderer (Natural Sizing + Cached Async Fetch)

private struct MarkdownImageView: View {
    let item: MarkdownImageItem
    let baseDirectory: URL?
    let baseFontSize: CGFloat
    @State private var loadedImage: NSImage? = nil
    @State private var loadKey: String = ""

    private var remoteURL: URL? {
        guard let url = URL(string: item.source),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private var resolvedLinkURL: URL? {
        guard let raw = item.linkURL, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private var cacheKey: String {
        if let remoteURL {
            return remoteURL.absoluteString
        }
        return "\(baseDirectory?.path ?? "")::\(item.source)"
    }

    var body: some View {
        let content = Group {
            if let image = loadedImage {
                renderedImage(image)
            } else if let remoteURL {
                placeholderView(label: item.alt.isEmpty ? remoteURL.host ?? item.source : item.alt, showExternalIcon: true)
            } else {
                placeholderView(label: item.alt.isEmpty ? item.source : item.alt, showExternalIcon: false)
            }
        }

        Group {
            if let link = resolvedLinkURL ?? remoteURL, loadedImage == nil || resolvedLinkURL != nil {
                Link(destination: link) {
                    content
                }
                .buttonStyle(.plain)
            } else {
                content
            }
        }
        .task(id: cacheKey) {
            await loadImage(forKey: cacheKey)
        }
    }

    @ViewBuilder
    private func renderedImage(_ image: NSImage) -> some View {
        let size = displaySize(for: image)
        VStack(alignment: .leading, spacing: 4) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height, alignment: .leading)
                .cornerRadius(size.height <= 32 ? 3 : 6)
            if !item.alt.isEmpty && size.height > 40 {
                Text(item.alt)
                    .font(.system(size: max(10.5, baseFontSize - 2)))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
        }
    }

    private func placeholderView(label: String, showExternalIcon: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: showExternalIcon ? ZedTheme.function : ZedTheme.mutedText))
            Text(label)
                .font(.system(size: max(11, baseFontSize - 1)))
                .foregroundColor(Color(nsColor: showExternalIcon ? ZedTheme.function : ZedTheme.mutedText))
                .lineLimit(1)
            if showExternalIcon {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 9.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: ZedTheme.sidebarBackground).opacity(0.8))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color(nsColor: ZedTheme.border).opacity(0.6), lineWidth: 1)
        )
    }

    private func displaySize(for image: NSImage) -> CGSize {
        let natural = image.size
        guard natural.width > 0 && natural.height > 0 else {
            return CGSize(width: 120, height: 24)
        }
        let maxW = min(720, item.requestedWidth ?? 720)
        let maxH: CGFloat = 460
        let scale = min(1.0, min(maxW / natural.width, maxH / natural.height))
        if let requestedWidth = item.requestedWidth, requestedWidth > 0, requestedWidth < natural.width {
            let ratio = requestedWidth / natural.width
            return CGSize(width: requestedWidth, height: natural.height * ratio)
        }
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }

    private func loadImage(forKey key: String) async {
        if let cached = MarkdownImageCache.shared.image(forKey: key) {
            loadKey = key
            loadedImage = cached
            return
        }
        if loadKey != key {
            loadedImage = nil
            loadKey = key
        }

        if let remoteURL {
            var request = URLRequest(url: remoteURL, timeoutInterval: 10)
            request.setValue("SwiftFlash/1.0", forHTTPHeaderField: "User-Agent")
            let result = await Task.detached(priority: .utility) { () -> (NSImage, Int)? in
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count <= 10_000_000,
                      let img = NSImage(data: data) else {
                    return nil
                }
                return (img, data.count)
            }.value
            guard !Task.isCancelled, loadKey == key, let (img, cost) = result else { return }
            MarkdownImageCache.shared.setImage(img, forKey: key, cost: cost)
            loadedImage = img
            return
        }

        let source = item.source
        let baseDir = baseDirectory
        let result = await Task.detached(priority: .userInitiated) { () -> (NSImage, Int)? in
            let candidate: URL
            if let directURL = URL(string: source), directURL.scheme?.lowercased() == "file" {
                candidate = directURL.standardizedFileURL
            } else {
                let decoded = source.removingPercentEncoding ?? source
                if decoded.hasPrefix("/") {
                    candidate = URL(fileURLWithPath: decoded).standardizedFileURL
                } else if let baseDir {
                    candidate = URL(fileURLWithPath: decoded, relativeTo: baseDir).standardizedFileURL
                } else {
                    return nil
                }
            }
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: candidate.path),
                  let fileSize = attrs[.size] as? NSNumber,
                  fileSize.int64Value <= 20_000_000,
                  let data = try? Data(contentsOf: candidate),
                  let img = NSImage(data: data) else {
                return nil
            }
            return (img, data.count)
        }.value
        guard !Task.isCancelled, loadKey == key, let (img, cost) = result else { return }
        MarkdownImageCache.shared.setImage(img, forKey: key, cost: cost)
        loadedImage = img
    }
}
