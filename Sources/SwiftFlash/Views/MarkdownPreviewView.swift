import AppKit
import Combine
import Darwin
import SwiftUI

// MARK: - Remote Image Fetch Safety (HTTPS, Anti-SSRF, Bounded Streaming)

enum MarkdownPreviewSafety {
    static let maxRemoteImageBytes = 10_000_000
    static let maxLocalImageBytes = 20_000_000
    static let maxDecodedImagePixels = 32_000_000

    nonisolated static func isAllowedRemoteImageURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return !isDisallowedRemoteHost(host)
    }

    nonisolated static func isDisallowedRemoteHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }
        // Check IPv4 literals (reject loopback, RFC1918, link-local, metadata, unspecified, multicast).
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            let value = UInt32(bigEndian: addr4.s_addr)
            let b0 = (value >> 24) & 0xFF
            let b1 = (value >> 16) & 0xFF
            if b0 == 0 || b0 == 10 || b0 == 127 { return true }
            if b0 == 169 && b1 == 254 { return true }
            if b0 == 172 && (16...31).contains(b1) { return true }
            if b0 == 192 && b1 == 168 { return true }
            if b0 == 100 && (64...127).contains(b1) { return true }
            if b0 >= 224 { return true }
            return false
        }
        // Check IPv6 literals (reject ::, ::1, fc00::/7, fe80::/10, and IPv4-mapped disallowed addresses).
        var addr6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            let bytes = withUnsafeBytes(of: addr6.__u6_addr.__u6_addr8) { Array($0) }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            if isAllZero || isLoopback { return true }
            if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10
            let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isV4Mapped {
                let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return isDisallowedRemoteHost(mapped)
            }
            return false
        }
        return false
    }

    nonisolated static func isPathInsideDirectory(_ candidate: URL, directory: URL) -> Bool {
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedDir == "/" { return resolvedCandidate.hasPrefix("/") }
        return resolvedCandidate == resolvedDir || resolvedCandidate.hasPrefix(resolvedDir + "/")
    }

    nonisolated static func isAllowedImageContentType(_ contentType: String?) -> Bool {
        guard let raw = contentType?.lowercased().split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        guard raw.hasPrefix("image/") else { return false }
        // Exclude vector/document formats that carry higher parsing risk in ImageIO.
        if raw.contains("svg") || raw.contains("pdf") { return false }
        return true
    }

    @MainActor
    static func decodedImagePixelCost(for image: NSImage, fallbackBytes: Int) -> Int? {
        var maxWidth = 0
        var maxHeight = 0
        for rep in image.representations {
            maxWidth = max(maxWidth, rep.pixelsWide)
            maxHeight = max(maxHeight, rep.pixelsHigh)
        }
        if maxWidth > 0 && maxHeight > 0 {
            let (pixels, overflow) = maxWidth.multipliedReportingOverflow(by: maxHeight)
            guard !overflow, pixels <= maxDecodedImagePixels else { return nil }
            let (bitmapBytes, bOverflow) = pixels.multipliedReportingOverflow(by: 4)
            guard !bOverflow else { return nil }
            return max(fallbackBytes, bitmapBytes)
        }
        return max(1, fallbackBytes)
    }

    nonisolated static func resolvedLocalFileURL(source: String, baseDirectory: URL?, allowedRoot: URL?) -> URL? {
        let candidate: URL
        if let directURL = URL(string: source), directURL.scheme?.lowercased() == "file" {
            candidate = directURL.standardizedFileURL
        } else {
            let decoded = source.removingPercentEncoding ?? source
            guard !decoded.isEmpty else { return nil }
            if decoded.hasPrefix("/") {
                candidate = URL(fileURLWithPath: decoded).standardizedFileURL
            } else if let baseDirectory {
                candidate = URL(fileURLWithPath: decoded, relativeTo: baseDirectory).standardizedFileURL
            } else {
                return nil
            }
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard let root = allowedRoot ?? baseDirectory,
              isPathInsideDirectory(resolved, directory: root) else {
            return nil
        }
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        return resolved
    }
}

private final class SafeMarkdownImageSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let targetURL = request.url, MarkdownPreviewSafety.isAllowedRemoteImageURL(targetURL) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

private let sharedMarkdownImageSessionDelegate = SafeMarkdownImageSessionDelegate()
private let sharedMarkdownImageSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 20
    config.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: config, delegate: sharedMarkdownImageSessionDelegate, delegateQueue: nil)
}()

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

// MARK: - Block Frame Tracking & AppKit Scroll Bridge (macOS 14+ Compatible)

private struct MarkdownBlockFramesKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

@MainActor
private final class MarkdownScrollController {
    weak var scrollView: NSScrollView?
    var onUserScroll: ((CGFloat, CGFloat, CGFloat) -> Void)?
    var suppressBroadcastUntil: ContinuousClock.Instant?
    private var lastReportedTopY: CGFloat = -.greatestFiniteMagnitude
    private var lastBroadcastTime: ContinuousClock.Instant = .now.advanced(by: .seconds(-1))

    private func topDownVisibleY(in scrollView: NSScrollView) -> CGFloat {
        let visible = scrollView.documentVisibleRect
        guard let docView = scrollView.documentView else { return max(0, visible.origin.y) }
        if !docView.isFlipped {
            return max(0, docView.bounds.height - visible.maxY)
        }
        return max(0, visible.origin.y)
    }

    func handleBoundsChanged() {
        guard let scrollView else { return }
        if let until = suppressBroadcastUntil, ContinuousClock.now < until {
            return
        }
        let now = ContinuousClock.now
        let visibleTop = topDownVisibleY(in: scrollView)
        if abs(visibleTop - lastReportedTopY) < 2 && now < lastBroadcastTime.advanced(by: .milliseconds(24)) {
            return
        }
        lastReportedTopY = visibleTop
        lastBroadcastTime = now
        let contentHeight = scrollView.documentView?.bounds.height ?? 0
        let viewportHeight = scrollView.documentVisibleRect.height
        onUserScroll?(visibleTop, contentHeight, viewportHeight)
    }

    func scroll(toY targetY: CGFloat) {
        guard let scrollView else { return }
        suppressBroadcastUntil = ContinuousClock.now.advanced(by: .milliseconds(180))
        let contentHeight = scrollView.documentView?.bounds.height ?? 0
        let viewportHeight = scrollView.documentVisibleRect.height
        let maxY = max(0, contentHeight - viewportHeight)
        let clampedY = min(maxY, max(0, targetY))
        lastReportedTopY = clampedY
        let isFlipped = scrollView.documentView?.isFlipped ?? true
        let nativeY = isFlipped ? clampedY : max(0, contentHeight - viewportHeight - clampedY)
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.documentVisibleRect.origin.x, y: nativeY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

private struct MarkdownPreviewScrollBridge: NSViewRepresentable {
    let controller: MarkdownScrollController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        context.coordinator.controller = controller
        nsView.attachIfNeeded()
    }

    static func dismantleNSView(_ nsView: BridgeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        var controller: MarkdownScrollController
        private weak var observedClipView: NSClipView?
        private var observer: NSObjectProtocol?

        init(controller: MarkdownScrollController) {
            self.controller = controller
        }

        func attach(to scrollView: NSScrollView) {
            controller.scrollView = scrollView
            let clipView = scrollView.contentView
            guard observedClipView !== clipView else { return }
            detach()
            observedClipView = clipView
            clipView.postsBoundsChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.controller.handleBoundsChanged()
                }
            }
        }

        func detach() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            observedClipView = nil
        }
    }

    final class BridgeView: NSView {
        weak var coordinator: Coordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scrollView = self.enclosingScrollView else { return }
                self.coordinator?.attach(to: scrollView)
            }
        }
    }
}

// MARK: - Native Zero-Dependency Markdown Preview View

struct MarkdownPreviewView: View {
    private static let syncParseMaxBytes = 64 * 1024
    private static let scrollCoordSpace = "markdownPreviewScroll"

    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    let pane: EditorPane
    @ObservedObject private var themeManager = ThemeManager.shared

    @State private var document: MarkdownDocument = .empty
    @State private var parseGeneration: Int = 0
    @State private var parseTask: Task<Void, Never>? = nil
    @State private var debounceTask: Task<Void, Never>? = nil
    @State private var blockFrames: [Int: CGRect] = [:]
    @State private var scrollController = MarkdownScrollController()
    @State private var pendingInitialAlign = false
    @State private var pendingProgrammaticBlockTarget: MarkdownScrollMapper.PreviewTarget? = nil

    private var sourceKey: String {
        workspace.markdownSourceKeyForTab(tab)
    }

    private var baseFontSize: CGFloat {
        max(12, themeManager.editorFontSize)
    }

    private var documentBaseDirectory: URL? {
        if let sourceURL = workspace.markdownPreviewSourceURL(for: tab.id) {
            return sourceURL.deletingLastPathComponent()
        }
        return workspace.hasWorkspaceOpen ? workspace.rootURL : nil
    }

    private var allowedLocalRoot: URL? {
        workspace.hasWorkspaceOpen ? workspace.rootURL : documentBaseDirectory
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

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(document.blocks) { block in
                            let span = document.sourceSpan(forBlockID: block.id)
                            MarkdownBlockView(
                                block: block,
                                baseFontSize: baseFontSize,
                                baseDirectory: documentBaseDirectory,
                                allowedLocalRoot: allowedLocalRoot,
                                themePalette: themeManager.resolvedColors.palette
                            )
                            .id(block.id)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: MarkdownBlockFramesKey.self,
                                        value: [block.id: geo.frame(in: .named(Self.scrollCoordSpace))]
                                    )
                                }
                            )
                            .contentShape(Rectangle())
                            .simultaneousGesture(
                                TapGesture().modifiers(.option).onEnded {
                                    if let line = span?.startLine {
                                        workspace.jumpToMarkdownSourceLine(line, fromPreviewTabID: tab.id)
                                    }
                                }
                            )
                            .contextMenu {
                                if let line = span?.startLine {
                                    Button(L10n("editor.markdown.jumpToSourceLineFormat", line)) {
                                        workspace.jumpToMarkdownSourceLine(line, fromPreviewTabID: tab.id)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .background(MarkdownPreviewScrollBridge(controller: scrollController))
                    .coordinateSpace(name: Self.scrollCoordSpace)
                }
                .onPreferenceChange(MarkdownBlockFramesKey.self) { frames in
                    blockFrames = frames
                    if let target = pendingProgrammaticBlockTarget, let rect = frames[target.blockID] {
                        pendingProgrammaticBlockTarget = nil
                        let targetY = rect.minY + CGFloat(target.fractionWithinBlock) * max(0, rect.height - 20)
                        scrollController.scroll(toY: targetY)
                    }
                }
                .onReceive(workspace.markdownScrollSync) { signal in
                    guard signal.origin == .editor,
                          signal.sourceKey == sourceKey,
                          signal.force || themeManager.editing.markdownPreviewSyncScroll else {
                        return
                    }
                    scrollToSourceLine(signal.line, proxy: proxy)
                }
                .onAppear {
                    configureScrollController()
                    pendingInitialAlign = true
                    parseInitial(tab.content)
                    alignToCurrentSourceIfNeeded(proxy: proxy)
                }
                .onChange(of: tab.id) { _, _ in
                    blockFrames.removeAll()
                    configureScrollController()
                    pendingInitialAlign = true
                    parseInitial(tab.content)
                    alignToCurrentSourceIfNeeded(proxy: proxy)
                }
                .onChange(of: document) { _, _ in
                    if pendingInitialAlign {
                        alignToCurrentSourceIfNeeded(proxy: proxy)
                    }
                }
                .onChange(of: themeManager.editing.markdownPreviewSyncScroll) { _, enabled in
                    if enabled {
                        alignToCurrentSourceIfNeeded(proxy: proxy)
                    }
                }
            }
            .environment(\.openURL, OpenURLAction { url in
                handleLinkOpen(url)
            })
        }
        .background(themeManager.windowLayoutStyle == .floatingIslands ? Color.clear : Color(nsColor: ZedTheme.background))
        .onChange(of: tab.externalReloadRevision) { _, _ in
            scheduleBackgroundParse(tab.content)
        }
        .onReceive(workspace.markdownContentDidChange) { changedID in
            guard changedID == tab.id else { return }
            debounceTask?.cancel()
            debounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                scheduleBackgroundParse(tab.content)
            }
        }
        .onDisappear {
            debounceTask?.cancel()
            debounceTask = nil
            parseTask?.cancel()
            parseTask = nil
        }
    }

    // MARK: - Header

    private var previewHeader: some View {
        let headerFont = themeManager.uiCompactFontSize
        let headerIcon = ThemeManager.iconSize(forFontSize: headerFont, ratio: 1.08, minimum: 12)
        return HStack(spacing: 6) {
            Image(systemName: "eye")
                .font(.system(size: headerIcon))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            Text(headerTitle)
                .font(themeManager.uiSwiftUIFont(size: headerFont, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if workspace.isSplitShowingMarkdownPair(sourceKey: sourceKey) {
                let syncOn = themeManager.editing.markdownPreviewSyncScroll
                ChromeGhostIconButton(
                    icon: syncOn ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle",
                    iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.05, minimum: 12),
                    isActive: syncOn,
                    accentColor: syncOn ? ZedTheme.function : nil,
                    helpText: L10n(syncOn ? "editor.markdown.syncScrollOnHelp" : "editor.markdown.syncScrollOffHelp")
                ) {
                    themeManager.editing.markdownPreviewSyncScroll.toggle()
                }
                if !syncOn {
                    ChromeGhostIconButton(
                        icon: "scope",
                        iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.0, minimum: 12),
                        helpText: L10n("editor.markdown.alignToSourceHelp")
                    ) {
                        if let line = workspace.currentMarkdownSourceTopLine(forPreviewTabID: tab.id) {
                            workspace.markdownScrollSync.send(.init(
                                sourceKey: sourceKey,
                                origin: .editor,
                                line: line,
                                fractionWithinLine: 0,
                                force: true
                            ))
                        }
                    }
                }
            }

            if workspace.isSplitEditorActive {
                ChromeGhostIconButton(
                    icon: "arrow.up.left.and.arrow.down.right",
                    iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.0, minimum: 12),
                    helpText: L10n("editor.markdown.expandPreviewHelp")
                ) {
                    workspace.focusPreviewOnly(tabID: tab.id)
                }
            } else if workspace.canOpenMarkdownSource(forPreviewTabID: tab.id) {
                ChromeGhostIconButton(
                    icon: "square.and.pencil",
                    iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12),
                    helpText: L10n("editor.markdown.editSourceHelp")
                ) {
                    workspace.openMarkdownSourceBeside(previewTabID: tab.id)
                }
            }

            ChromeGhostIconButton(
                icon: "xmark",
                iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 0.95, minimum: 11),
                helpText: L10n("editor.markdown.closePreviewHelp")
            ) {
                workspace.closeTab(id: tab.id)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(themeManager.windowLayoutStyle == .floatingIslands ? Color.clear : Color(nsColor: ZedTheme.tabBarBackground))
        .overlay(alignment: .bottom) {
            if themeManager.windowLayoutStyle == .floatingIslands {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline(opacity: 0.45)
            }
        }
    }

    // MARK: - Bidirectional Scroll Sync Helpers

    private func configureScrollController() {
        scrollController.onUserScroll = { visibleTop, contentHeight, viewportHeight in
            guard themeManager.editing.markdownPreviewSyncScroll,
                  workspace.isSplitShowingMarkdownPair(sourceKey: sourceKey),
                  !document.blocks.isEmpty else {
                return
            }
            let targetLine: Int
            if let hit = findVisibleBlockProgress(at: visibleTop) {
                targetLine = MarkdownScrollMapper.sourceLine(
                    forBlockID: hit.blockID,
                    fractionWithinBlock: hit.fraction,
                    in: document
                )
            } else {
                let scrollable = max(1, contentHeight - viewportHeight)
                let fraction = Double(min(1, max(0, visibleTop / scrollable)))
                targetLine = MarkdownScrollMapper.sourceLine(forScrollFraction: fraction, in: document)
            }
            workspace.markdownScrollSync.send(.init(
                sourceKey: sourceKey,
                origin: .preview,
                line: targetLine,
                fractionWithinLine: 0,
                force: false
            ))
        }
    }

    private func findVisibleBlockProgress(at visibleTop: CGFloat) -> (blockID: Int, fraction: Double)? {
        guard !blockFrames.isEmpty else { return nil }
        let ordered = document.blocks.compactMap { block -> (Int, CGRect)? in
            guard let frame = blockFrames[block.id] else { return nil }
            return (block.id, frame)
        }
        guard !ordered.isEmpty else { return nil }
        if let containing = ordered.first(where: { visibleTop >= $0.1.minY && visibleTop <= $0.1.maxY }) {
            let h = max(1, containing.1.height)
            let frac = Double(min(1, max(0, (visibleTop - containing.1.minY) / h)))
            return (containing.0, frac)
        }
        if let next = ordered.first(where: { $0.1.minY > visibleTop }) {
            return (next.0, 0)
        }
        if let last = ordered.last {
            return (last.0, 1)
        }
        return nil
    }

    private func scrollToSourceLine(_ line: Int, proxy: ScrollViewProxy) {
        guard let target = MarkdownScrollMapper.previewTarget(forSourceLine: line, in: document) else { return }
        if let rect = blockFrames[target.blockID] {
            let targetY = rect.minY + CGFloat(target.fractionWithinBlock) * max(0, rect.height - 20)
            scrollController.scroll(toY: targetY)
        } else {
            scrollController.suppressBroadcastUntil = ContinuousClock.now.advanced(by: .milliseconds(220))
            pendingProgrammaticBlockTarget = target
            proxy.scrollTo(target.blockID, anchor: .top)
        }
    }

    private func alignToCurrentSourceIfNeeded(proxy: ScrollViewProxy) {
        guard themeManager.editing.markdownPreviewSyncScroll,
              !document.blocks.isEmpty,
              let line = workspace.currentMarkdownSourceTopLine(forPreviewTabID: tab.id) else {
            return
        }
        pendingInitialAlign = false
        DispatchQueue.main.async {
            scrollToSourceLine(line, proxy: proxy)
        }
    }

    // MARK: - Parsing Lifecycle

    private func parseInitial(_ content: String) {
        if content.utf8.count > Self.syncParseMaxBytes {
            scheduleBackgroundParse(content)
            return
        }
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
                guard let resolved = MarkdownPreviewSafety.resolvedLocalFileURL(
                    source: url.absoluteString,
                    baseDirectory: documentBaseDirectory,
                    allowedRoot: allowedLocalRoot
                ) else {
                    return .discarded
                }
                workspace.openFile(url: resolved, targetPane: targetPane)
                return .handled
            default:
                return .discarded
            }
        }

        let rawPath = url.path.removingPercentEncoding ?? url.path
        guard !rawPath.isEmpty,
              let resolved = MarkdownPreviewSafety.resolvedLocalFileURL(
                  source: rawPath,
                  baseDirectory: documentBaseDirectory,
                  allowedRoot: allowedLocalRoot
              ) else {
            return .discarded
        }
        workspace.openFile(url: resolved, targetPane: targetPane)
        return .handled
    }
}

// MARK: - Block Renderer

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let baseFontSize: CGFloat
    let baseDirectory: URL?
    let allowedLocalRoot: URL?
    let themePalette: ThemePalette
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        switch block {
        case .heading(_, let level, let text):
            headingView(level: level, text: text)
        case .paragraph(_, let text):
            paragraphContent(text, size: baseFontSize, color: ZedTheme.primaryText, lineSpacing: baseFontSize * 0.32)
        case .codeBlock(_, let language, let code):
            if MarkdownDocument.isMermaidLanguage(language) {
                MarkdownMermaidBlockView(
                    language: language,
                    code: code,
                    fontSize: max(11, baseFontSize - 1),
                    palette: themePalette
                )
            } else {
                MarkdownCodeBlockView(
                    language: language,
                    code: code,
                    fontSize: max(11, baseFontSize - 1),
                    palette: themePalette
                )
            }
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
                            allowedLocalRoot: allowedLocalRoot,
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
                allowedLocalRoot: allowedLocalRoot,
                baseFontSize: baseFontSize
            )
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 8) {
                    ForEach(items) { item in
                        MarkdownImageView(
                            item: item,
                            baseDirectory: baseDirectory,
                            allowedLocalRoot: allowedLocalRoot,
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
                            allowedLocalRoot: allowedLocalRoot,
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
                        allowedLocalRoot: allowedLocalRoot,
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
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var cachedHighlighted: AttributedString? = nil
    @State private var cachedHighlightKey: String = ""

    private var highlightCacheKey: String {
        "\(themeManager.activeThemeCacheKey)|\(fontSize)|\(language ?? "")|\(code.utf8.count)|\(code.hashValue)"
    }

    private var displayCode: AttributedString {
        if cachedHighlightKey == highlightCacheKey, let cachedHighlighted {
            return cachedHighlighted
        }
        var attr = AttributedString(code)
        attr.font = themeManager.editorSwiftUIFont(size: fontSize)
        attr.foregroundColor = Color(nsColor: ZedTheme.plainText)
        return attr
    }

    private func computeHighlightedCode() -> AttributedString {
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
        let languageLabel = (language?.isEmpty == false ? language : nil) ?? "text"
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(languageLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    didCopy = true
                    copyResetTask?.cancel()
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1400))
                        guard !Task.isCancelled else { return }
                        didCopy = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12))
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
                Text(displayCode)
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
        .task(id: highlightCacheKey) {
            let key = highlightCacheKey
            cachedHighlighted = computeHighlightedCode()
            cachedHighlightKey = key
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }
}

// MARK: - Local & Remote Image Renderer (Natural Sizing + Cached Async Fetch)

private struct MarkdownImageView: View {
    let item: MarkdownImageItem
    let baseDirectory: URL?
    let allowedLocalRoot: URL?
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
        return "\(allowedLocalRoot?.path ?? "")|\(baseDirectory?.path ?? "")::\(item.source)"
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
        let limits = displayLimits(for: image)
        VStack(alignment: .leading, spacing: 4) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: limits.maxWidth, maxHeight: limits.maxHeight, alignment: .leading)
                .cornerRadius(limits.isCompact ? 3 : 6)
            if !item.alt.isEmpty && !limits.isCompact {
                Text(item.alt)
                    .font(.system(size: max(10.5, baseFontSize - 2)))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
        }
    }

    private func placeholderView(label: String, showExternalIcon: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 13))
                .foregroundColor(Color(nsColor: showExternalIcon ? ZedTheme.function : ZedTheme.mutedText))
            Text(label)
                .font(.system(size: max(11, baseFontSize - 1)))
                .foregroundColor(Color(nsColor: showExternalIcon ? ZedTheme.function : ZedTheme.mutedText))
                .lineLimit(1)
            if showExternalIcon {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11.5))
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

    private func displayLimits(for image: NSImage) -> (maxWidth: CGFloat, maxHeight: CGFloat, isCompact: Bool) {
        let natural = image.size
        guard natural.width > 0 && natural.height > 0 else {
            return (120, 24, true)
        }
        let maxW: CGFloat = (item.requestedWidth ?? 0) > 0
            ? item.requestedWidth!
            : natural.width
        let maxH: CGFloat = min(natural.height, 520)
        let scaledH = natural.height * min(1.0, min(maxW / natural.width, maxH / natural.height))
        return (maxW, maxH, scaledH <= 40)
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
            // Only auto-fetch public HTTPS images to prevent plaintext leaks and SSRF.
            guard MarkdownPreviewSafety.isAllowedRemoteImageURL(remoteURL) else { return }
            var request = URLRequest(url: remoteURL, timeoutInterval: 10)
            request.setValue("SwiftFlash/1.0", forHTTPHeaderField: "User-Agent")
            let data = await Self.fetchBoundedRemoteImageData(request: request)
            // Construct NSImage on @MainActor to stay compatible with Swift 6.1 (macOS 15 SDK).
            guard !Task.isCancelled, loadKey == key,
                  let data,
                  let img = NSImage(data: data),
                  let cost = MarkdownPreviewSafety.decodedImagePixelCost(for: img, fallbackBytes: data.count) else {
                return
            }
            MarkdownImageCache.shared.setImage(img, forKey: key, cost: cost)
            loadedImage = img
            return
        }

        let source = item.source
        let baseDir = baseDirectory
        let rootDir = allowedLocalRoot
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard !Task.isCancelled,
                  let resolved = MarkdownPreviewSafety.resolvedLocalFileURL(
                      source: source,
                      baseDirectory: baseDir,
                      allowedRoot: rootDir
                  ),
                  let values = try? resolved.resourceValues(forKeys: [.fileSizeKey]),
                  let fileSize = values.fileSize,
                  fileSize > 0, fileSize <= MarkdownPreviewSafety.maxLocalImageBytes,
                  let fileData = try? Data(contentsOf: resolved) else {
                return nil
            }
            return fileData
        }.value
        guard !Task.isCancelled, loadKey == key,
              let data,
              let img = NSImage(data: data),
              let cost = MarkdownPreviewSafety.decodedImagePixelCost(for: img, fallbackBytes: data.count) else {
            return
        }
        MarkdownImageCache.shared.setImage(img, forKey: key, cost: cost)
        loadedImage = img
    }

    private static func fetchBoundedRemoteImageData(request: URLRequest) async -> Data? {
        guard let (bytes, response) = try? await sharedMarkdownImageSession.bytes(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              MarkdownPreviewSafety.isAllowedImageContentType(http.value(forHTTPHeaderField: "Content-Type")) else {
            return nil
        }
        if http.expectedContentLength > MarkdownPreviewSafety.maxRemoteImageBytes {
            return nil
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(http.expectedContentLength))
        }
        do {
            for try await byte in bytes {
                if Task.isCancelled { return nil }
                data.append(byte)
                if data.count > MarkdownPreviewSafety.maxRemoteImageBytes {
                    return nil
                }
            }
        } catch {
            return nil
        }
        return data
    }
}
