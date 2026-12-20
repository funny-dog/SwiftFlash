import AppKit
import SwiftUI
import WebKit

// MARK: - Mermaid Theme Payload

struct MermaidRenderTheme: Equatable, Sendable {
    let cacheKey: String
    let isDark: Bool
    let backgroundHex: String
    let primaryTextHex: String
    let secondaryTextHex: String
    let nodeBackgroundHex: String
    let borderHex: String
    let accentHex: String
    let fontFamily: String

    @MainActor
    static func current(themeManager: ThemeManager = .shared) -> MermaidRenderTheme {
        let isDark = ZedTheme.isDark
        return MermaidRenderTheme(
            cacheKey: themeManager.activeThemeCacheKey,
            isDark: isDark,
            backgroundHex: Self.hexString(from: ZedTheme.sidebarBackground),
            primaryTextHex: Self.hexString(from: ZedTheme.primaryText),
            secondaryTextHex: Self.hexString(from: ZedTheme.secondaryText),
            nodeBackgroundHex: Self.hexString(from: ZedTheme.activeTabBackground),
            borderHex: Self.hexString(from: ZedTheme.border),
            accentHex: Self.hexString(from: ZedTheme.function),
            fontFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', 'Helvetica Neue', sans-serif"
        )
    }

    private static func hexString(from color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int((rgb.redComponent * 255).rounded().clamped(to: 0...255))
        let g = Int((rgb.greenComponent * 255).rounded().clamped(to: 0...255))
        let b = Int((rgb.blueComponent * 255).rounded().clamped(to: 0...255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - Weak Script Message Proxy (Prevents Retain Cycles)

private final class MermaidScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var owner: MarkdownMermaidRenderer?

    init(owner: MarkdownMermaidRenderer) {
        self.owner = owner
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        let requestID = body["id"] as? Int ?? -1
        let ok = body["ok"] as? Bool ?? false
        let width = (body["width"] as? NSNumber)?.doubleValue ?? 0
        let height = (body["height"] as? NSNumber)?.doubleValue ?? 0
        let error = body["error"] as? String

        Task { @MainActor [weak owner] in
            owner?.handleBridgePayload(
                requestID: requestID,
                ok: ok,
                width: width,
                height: height,
                error: error
            )
        }
    }
}

// MARK: - Shared Offscreen Mermaid Renderer (Single WKWebView + Bounded NSCache)

@MainActor
final class MarkdownMermaidRenderer: NSObject, WKNavigationDelegate {
    enum RenderResult {
        case success(NSImage)
        case failure(String)
    }

    static let shared = MarkdownMermaidRenderer()

    static let maxSourceBytes = 200_000
    private static let maxSnapshotDimension: CGFloat = 2200
    private static let stagePadding: CGFloat = 16
    private static let renderTimeoutSeconds: UInt64 = 12

    private struct RenderJob {
        let id: Int
        let code: String
        let theme: MermaidRenderTheme
        let continuation: CheckedContinuation<RenderResult, Never>
    }

    private struct BridgeOutcome {
        let ok: Bool
        let width: CGFloat
        let height: CGFloat
        let error: String?
    }

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 48
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()

    private var hostWindow: NSWindow?
    private var webView: WKWebView?
    private var isPageLoaded = false
    private var pageLoadWaiters: [CheckedContinuation<Bool, Never>] = []
    private var bridgeWaiters: [Int: CheckedContinuation<BridgeOutcome, Never>] = [:]
    private var nextRequestID = 1
    private var pendingJobs: [RenderJob] = []
    private var isProcessingQueue = false
    private var cachedScriptSource: String?
    private var didAttemptLoadScript = false

    private override init() {
        super.init()
    }

    nonisolated static func cacheKey(code: String, themeKey: String) -> String {
        "\(themeKey)\n\u{0000}\n\(code)"
    }

    nonisolated static func bundledMermaidScriptURL() -> URL? {
        Bundle.module.url(forResource: "mermaid.min", withExtension: "js")
    }

    func cachedImage(code: String, themeKey: String) -> NSImage? {
        cache.object(forKey: Self.cacheKey(code: code, themeKey: themeKey) as NSString)
    }

    func render(code: String, theme: MermaidRenderTheme) async -> RenderResult {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure("Empty Mermaid diagram")
        }
        guard trimmed.utf8.count <= Self.maxSourceBytes else {
            return .failure("Diagram source exceeds \(Self.maxSourceBytes) bytes")
        }
        let key = Self.cacheKey(code: code, themeKey: theme.cacheKey)
        if let hit = cache.object(forKey: key as NSString) {
            return .success(hit)
        }

        let jobID = nextRequestID
        nextRequestID &+= 1

        let result = await withCheckedContinuation { continuation in
            pendingJobs.append(RenderJob(id: jobID, code: trimmed, theme: theme, continuation: continuation))
            drainQueueIfNeeded()
        }

        if case .success(let image) = result {
            let cost = estimatedByteCost(for: image)
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }
        return result
    }

    // MARK: - Serial Queue

    private func drainQueueIfNeeded() {
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.pendingJobs.isEmpty {
                let job = self.pendingJobs.removeFirst()
                let outcome = await self.executeJob(job)
                job.continuation.resume(returning: outcome)
            }
            self.isProcessingQueue = false
        }
    }

    private func executeJob(_ job: RenderJob) async -> RenderResult {
        guard await ensureWebViewReady() else {
            return .failure("Mermaid runtime unavailable")
        }
        guard let webView, let hostWindow else {
            return .failure("Mermaid renderer not initialized")
        }

        guard let themeData = try? JSONSerialization.data(withJSONObject: themeDictionary(for: job.theme)),
              let themeJSON = String(data: themeData, encoding: .utf8),
              let codeData = try? JSONSerialization.data(withJSONObject: [job.code]),
              let codeArrayJSON = String(data: codeData, encoding: .utf8) else {
            return .failure("Failed to encode Mermaid payload")
        }

        let js = "void window.__renderMermaid(\(job.id), (\(codeArrayJSON))[0], \(themeJSON));"

        let outcome = await withBridgeTimeout(requestID: job.id, script: js, webView: webView)
        guard outcome.ok else {
            return .failure(outcome.error ?? "Mermaid syntax error")
        }

        let rawW = max(120, outcome.width + Self.stagePadding * 2)
        let rawH = max(80, outcome.height + Self.stagePadding * 2)
        let scale = min(1.0, min(Self.maxSnapshotDimension / rawW, Self.maxSnapshotDimension / rawH))
        let targetW = ceil(rawW * scale)

        let targetSize = NSSize(width: rawW, height: rawH)
        hostWindow.setContentSize(targetSize)
        webView.setFrameSize(targetSize)

        // Allow WebKit compositor to settle at the updated viewport before taking the snapshot.
        try? await Task.sleep(for: .milliseconds(40))

        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: rawW, height: rawH)
        config.snapshotWidth = NSNumber(value: Double(targetW))
        config.afterScreenUpdates = true

        do {
            let image = try await takeSnapshot(webView: webView, configuration: config)
            return .success(image)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func withBridgeTimeout(
        requestID: Int,
        script: String,
        webView: WKWebView
    ) async -> BridgeOutcome {
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.renderTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.handleBridgePayload(
                requestID: requestID,
                ok: false,
                width: 0,
                height: 0,
                error: "Mermaid render timed out"
            )
        }

        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<BridgeOutcome, Never>) in
            bridgeWaiters[requestID] = continuation
            webView.evaluateJavaScript(script) { [weak self] _, error in
                if let error {
                    Task { @MainActor [weak self] in
                        self?.handleBridgePayload(
                            requestID: requestID,
                            ok: false,
                            width: 0,
                            height: 0,
                            error: error.localizedDescription
                        )
                    }
                }
            }
        }
        timeoutTask.cancel()
        return outcome
    }

    func handleBridgePayload(
        requestID: Int,
        ok: Bool,
        width: Double,
        height: Double,
        error: String?
    ) {
        guard let waiter = bridgeWaiters.removeValue(forKey: requestID) else { return }
        waiter.resume(
            returning: BridgeOutcome(
                ok: ok,
                width: CGFloat(width),
                height: CGFloat(height),
                error: error
            )
        )
    }

    private func takeSnapshot(
        webView: WKWebView,
        configuration: WKSnapshotConfiguration
    ) async throws -> NSImage {
        try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(
                        throwing: error ?? NSError(
                            domain: "dev.swiftflash.mermaid",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Snapshot returned empty image"]
                        )
                    )
                }
            }
        }
    }

    // MARK: - Sandboxed Offscreen WebView Bootstrap

    private func ensureWebViewReady() async -> Bool {
        if webView != nil && isPageLoaded {
            return true
        }
        guard let scriptSource = loadBundledScript() else {
            return false
        }

        if webView == nil {
            let contentController = WKUserContentController()
            let mermaidScript = WKUserScript(
                source: scriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            contentController.addUserScript(mermaidScript)
            contentController.add(MermaidScriptMessageProxy(owner: self), name: "mermaidBridge")

            let config = WKWebViewConfiguration()
            config.userContentController = contentController
            config.websiteDataStore = .nonPersistent()
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
            config.mediaTypesRequiringUserActionForPlayback = .all

            let initialFrame = NSRect(x: 0, y: 0, width: 1200, height: 800)
            let wv = WKWebView(frame: initialFrame, configuration: config)
            wv.navigationDelegate = self
            wv.setValue(false, forKey: "drawsBackground")

            // Offscreen transparent host window so WebKit maintains an active backing store for takeSnapshot.
            let win = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 1200, height: 800),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.isOpaque = false
            win.backgroundColor = .clear
            win.alphaValue = 0.01
            win.ignoresMouseEvents = true
            win.hasShadow = false
            win.collectionBehavior = [.transient, .ignoresCycle, .stationary]
            win.contentView = wv
            win.orderBack(nil)

            self.hostWindow = win
            self.webView = wv
            self.isPageLoaded = false
            wv.loadHTMLString(Self.hostHTML, baseURL: nil)
        }

        if isPageLoaded {
            return true
        }
        return await withCheckedContinuation { continuation in
            pageLoadWaiters.append(continuation)
        }
    }

    private func loadBundledScript() -> String? {
        if let cachedScriptSource {
            return cachedScriptSource
        }
        if didAttemptLoadScript {
            return nil
        }
        didAttemptLoadScript = true
        guard let url = Self.bundledMermaidScriptURL(),
              let data = try? Data(contentsOf: url),
              let source = String(data: data, encoding: .utf8) else {
            return nil
        }
        cachedScriptSource = source
        return source
    }

    // MARK: - WKNavigationDelegate (Strict Offline Sandbox)

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let isInitialLoad = url == nil || url?.absoluteString == "about:blank"
        decisionHandler(isInitialLoad ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isPageLoaded = true
        let waiters = pageLoadWaiters
        pageLoadWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let waiters = pageLoadWaiters
        pageLoadWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: false)
        }
    }

    // MARK: - Helpers

    private func themeDictionary(for theme: MermaidRenderTheme) -> [String: Any] {
        [
            "isDark": theme.isDark,
            "background": theme.backgroundHex,
            "fontFamily": theme.fontFamily,
            "themeVariables": [
                "darkMode": theme.isDark,
                "background": theme.backgroundHex,
                "primaryColor": theme.nodeBackgroundHex,
                "primaryTextColor": theme.primaryTextHex,
                "primaryBorderColor": theme.accentHex,
                "mainBkg": theme.nodeBackgroundHex,
                "nodeBorder": theme.accentHex,
                "nodeTextColor": theme.primaryTextHex,
                "textColor": theme.primaryTextHex,
                "lineColor": theme.secondaryTextHex,
                "secondaryColor": theme.backgroundHex,
                "secondaryTextColor": theme.primaryTextHex,
                "secondaryBorderColor": theme.borderHex,
                "tertiaryColor": theme.backgroundHex,
                "tertiaryTextColor": theme.primaryTextHex,
                "tertiaryBorderColor": theme.borderHex,
                "clusterBkg": theme.isDark ? "#111827" : "#F3F4F6",
                "clusterBorder": theme.borderHex,
                "titleColor": theme.primaryTextHex,
                "edgeLabelBackground": theme.backgroundHex,
                "actorBkg": theme.nodeBackgroundHex,
                "actorBorder": theme.accentHex,
                "actorTextColor": theme.primaryTextHex,
                "signalColor": theme.secondaryTextHex,
                "signalTextColor": theme.primaryTextHex,
                "labelBoxBkgColor": theme.nodeBackgroundHex,
                "labelBoxBorderColor": theme.borderHex,
                "labelTextColor": theme.primaryTextHex,
                "noteBkgColor": theme.nodeBackgroundHex,
                "noteTextColor": theme.primaryTextHex,
                "noteBorderColor": theme.borderHex,
                "fontFamily": theme.fontFamily
            ]
        ]
    }

    private func estimatedByteCost(for image: NSImage) -> Int {
        var maxPixels = 0
        for rep in image.representations where rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
            let (pixels, overflow) = rep.pixelsWide.multipliedReportingOverflow(by: rep.pixelsHigh)
            if !overflow {
                maxPixels = max(maxPixels, pixels)
            }
        }
        return max(1024, maxPixels * 4)
    }

    private static let hostHTML: String = """
    <!DOCTYPE html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none';">
      <style>
        html, body {
          margin: 0;
          padding: 0;
          background: transparent;
          overflow: hidden;
        }
        #stage {
          display: inline-block;
          padding: 16px;
          box-sizing: border-box;
        }
        #stage svg {
          display: block;
          max-width: none !important;
        }
      </style>
    </head>
    <body>
      <div id="stage"></div>
      <script>
        (function() {
          function post(payload) {
            try {
              window.webkit.messageHandlers.mermaidBridge.postMessage(payload);
            } catch (_) {}
          }

          function clearStaleMermaidNodes() {
            const stage = document.getElementById('stage');
            stage.innerHTML = '';
            document.querySelectorAll('[id^="dmmd_"]').forEach(el => el.remove());
          }

          function waitForLayout() {
            return new Promise(resolve => {
              const stage = document.getElementById('stage');
              if (stage) { void stage.offsetHeight; }
              setTimeout(resolve, 25);
            });
          }

          window.__renderMermaid = async function(reqId, code, themeConfig) {
            try {
              if (!window.mermaid) {
                throw new Error('mermaid runtime not loaded');
              }
              clearStaleMermaidNodes();
              document.body.style.background = themeConfig.background || 'transparent';

              window.mermaid.initialize({
                startOnLoad: false,
                securityLevel: 'strict',
                theme: 'base',
                themeVariables: themeConfig.themeVariables || {},
                fontFamily: themeConfig.fontFamily,
                flowchart: { useMaxWidth: false, htmlLabels: true, curve: 'basis', nodeSpacing: 36, rankSpacing: 44, padding: 12 },
                sequence: { useMaxWidth: false, wrap: false, actorMargin: 56 },
                state: { useMaxWidth: false },
                er: { useMaxWidth: false },
                gantt: { useMaxWidth: false }
              });

              const { svg } = await window.mermaid.render('mmd_' + reqId, code);
              const stage = document.getElementById('stage');
              stage.innerHTML = svg;
              await waitForLayout();

              const svgEl = stage.querySelector('svg');
              if (!svgEl) {
                throw new Error('Mermaid produced no SVG output');
              }
              const rect = svgEl.getBoundingClientRect();
              let width = rect.width;
              let height = rect.height;
              if ((!width || !height) && svgEl.viewBox && svgEl.viewBox.baseVal) {
                width = svgEl.viewBox.baseVal.width;
                height = svgEl.viewBox.baseVal.height;
              }
              if (!width || !height) {
                throw new Error('Unable to measure SVG dimensions');
              }
              post({ id: reqId, ok: true, width: Math.ceil(width), height: Math.ceil(height) });
            } catch (err) {
              clearStaleMermaidNodes();
              post({ id: reqId, ok: false, error: err && err.message ? err.message : String(err) });
            }
          };
        })();
      </script>
    </body>
    </html>
    """
}

// MARK: - SwiftUI Mermaid Diagram Block View

struct MarkdownMermaidBlockView: View {
    let language: String?
    let code: String
    let fontSize: CGFloat
    let palette: ThemePalette

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var renderedImage: NSImage? = nil
    @State private var errorMessage: String? = nil
    @State private var showSource = false
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var renderKey: String {
        MarkdownMermaidRenderer.cacheKey(code: code, themeKey: themeManager.activeThemeCacheKey)
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            if showSource {
                sourceView
            } else if let image = renderedImage {
                diagramView(image)
            } else if let errorMessage {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        Text("\(L10n("editor.markdown.mermaidRenderFailed")): \(errorMessage)")
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .lineLimit(3)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: ZedTheme.typeName).opacity(0.08))
                    .overlay(alignment: .bottom) {
                        ChromeHairline(opacity: 0.35)
                    }
                    sourceView
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n("editor.markdown.mermaidRendering"))
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: ZedTheme.border).opacity(0.7), lineWidth: 1)
        )
        .task(id: renderKey) {
            let theme = MermaidRenderTheme.current(themeManager: themeManager)
            if let cached = MarkdownMermaidRenderer.shared.cachedImage(code: code, themeKey: theme.cacheKey) {
                renderedImage = cached
                errorMessage = nil
                return
            }
            errorMessage = nil
            let result = await MarkdownMermaidRenderer.shared.render(code: code, theme: theme)
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let image):
                renderedImage = image
                errorMessage = nil
            case .failure(let message):
                renderedImage = nil
                errorMessage = message
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                Text((language?.isEmpty == false ? language : nil) ?? "mermaid")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }

            Spacer()

            Button {
                showSource.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showSource ? "chart.bar.doc.horizontal" : "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 10.5))
                    Text(L10n(showSource ? "editor.markdown.mermaidShowDiagram" : "editor.markdown.mermaidShowSource"))
                        .font(.system(size: 10.5))
                }
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.65))
                )
            }
            .buttonStyle(.plain)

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
    }

    private func diagramView(_ image: NSImage) -> some View {
        let natural = image.size
        let displayWidth = max(120, natural.width)
        let displayHeight = max(80, natural.height)
        return ScrollView(.horizontal, showsIndicators: true) {
            Image(nsImage: image)
                .interpolation(.high)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: displayWidth, height: displayHeight, alignment: .leading)
                .padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceView: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(code)
                .font(themeManager.editorSwiftUIFont(size: fontSize))
                .foregroundColor(Color(nsColor: ZedTheme.plainText))
                .lineSpacing(fontSize * 0.25)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
