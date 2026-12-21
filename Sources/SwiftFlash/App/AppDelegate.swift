import AppKit
import Combine

// MARK: - Per-Window IDE Controller (Multi-Window Support)

@MainActor
final class IDEWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let workspace: WorkspaceState
    let rootController: RootIDEViewController

    private var titleCancellable: AnyCancellable?
    private var themeCancellable: AnyCancellable?
    private var hasShutDown = false
    var onDidClose: ((IDEWindowController) -> Void)?

    init(
        workspace: WorkspaceState,
        cascadeFrom previousWindow: NSWindow? = nil
    ) {
        self.workspace = workspace
        self.rootController = RootIDEViewController(workspace: workspace)

        let initialRect = Self.resolveInitialWindowRect(cascadeFrom: previousWindow)
        self.window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        // Critical: IDEWindowController owns `window` strongly via Swift ARC (not NSWindowController).
        // Leaving NSWindow's default `isReleasedWhenClosed == true` causes AppKit to over-release
        // the window in `AutoreleasePoolPage::releaseUntil` during close/quit (SIGSEGV).
        window.isReleasedWhenClosed = false
        window.delegate = self
        workspace.hostWindow = window
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 820, height: 520)
        window.contentViewController = rootController
        applyWindowSurfaceStyle(
            isFloating: ThemeManager.shared.windowLayoutStyle == .floatingIslands,
            backgroundColor: ZedTheme.background
        )
        updateWindowTitle()

        let primarySignals = workspace.$rootURL
            .combineLatest(workspace.$activeTabID, workspace.$openTabs, workspace.$hasWorkspaceOpen)
            .map { _ in () }
        let splitSignals = workspace.$secondaryTabID
            .combineLatest(workspace.$focusedEditorPane, workspace.$isSplitEditorActive)
            .map { _ in () }
        titleCancellable = primarySignals
            .merge(with: splitSignals)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateWindowTitle()
            }

        let tm = ThemeManager.shared
        themeCancellable = Publishers.CombineLatest3(
            tm.$currentThemeID,
            tm.$activeThemePluginID,
            tm.$windowLayoutStyle
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, newStyle in
            self?.applyWindowSurfaceStyle(
                isFloating: newStyle == .floatingIslands,
                backgroundColor: ZedTheme.background
            )
        }
    }

    func applyWindowSurfaceStyle(isFloating: Bool, backgroundColor: NSColor) {
        if isFloating {
            window.isOpaque = false
            window.backgroundColor = .clear
        } else {
            window.isOpaque = true
            window.backgroundColor = backgroundColor
        }
        window.invalidateShadow()
    }

    private static func resolveInitialWindowRect(cascadeFrom previousWindow: NSWindow?) -> NSRect {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let prev = previousWindow {
            let offset: CGFloat = 28
            var rect = prev.frame
            rect.origin.x = min(screenFrame.maxX - rect.width, rect.origin.x + offset)
            rect.origin.y = max(screenFrame.minY, rect.origin.y - offset)
            return rect
        }

        if let saved = SessionPersistence.loadWindowFrame(),
           saved.width >= 820,
           saved.height >= 520 {
            let candidate = NSRect(x: saved.x, y: saved.y, width: saved.width, height: saved.height)
            if let screen = NSScreen.screens.max(by: {
                $0.visibleFrame.intersection(candidate).width < $1.visibleFrame.intersection(candidate).width
            }), screen.visibleFrame.intersects(candidate) {
                let bounds = screen.visibleFrame
                let width = min(candidate.width, bounds.width)
                let height = min(candidate.height, bounds.height)
                return NSRect(x: min(max(candidate.minX, bounds.minX), bounds.maxX - width),
                              y: min(max(candidate.minY, bounds.minY), bounds.maxY - height),
                              width: width, height: height)
            }
        }

        let width = min(1360, screenFrame.width * 0.88)
        let height = min(860, screenFrame.height * 0.88)
        let originX = screenFrame.midX - width / 2
        let originY = screenFrame.midY - height / 2
        return NSRect(x: originX, y: originY, width: width, height: height)
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func updateWindowTitle() {
        let tab = workspace.focusedTab ?? workspace.activeTab
        guard workspace.hasWorkspaceOpen else {
            if let tab {
                let dirtyMark = tab.isDirty ? " •" : ""
                window.title = "\(tab.title)\(dirtyMark) — SwiftFlash"
            } else {
                window.title = "SwiftFlash"
            }
            return
        }
        let folderName = workspace.rootURL.lastPathComponent
        if let tab {
            let dirtyMark = tab.isDirty ? " •" : ""
            window.title = "\(tab.title)\(dirtyMark) — \(folderName) (SwiftFlash)"
        } else {
            window.title = "\(folderName) — SwiftFlash"
        }
    }

    func persistWindowGeometry() {
        let f = window.frame
        SessionPersistence.saveWindowFrame(
            PersistedWindowFrame(x: f.origin.x, y: f.origin.y, width: f.width, height: f.height)
        )
    }

    func shutdownWindowResources() {
        guard !hasShutDown else { return }
        hasShutDown = true
        titleCancellable?.cancel()
        titleCancellable = nil
        themeCancellable?.cancel()
        themeCancellable = nil
        persistWindowGeometry()
        rootController.shutdownObservers()
        workspace.teardownResources()
        rootController.mainSplitController.shutdownTerminal()
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        workspace.confirmTerminationWithUnsavedChanges()
    }

    func windowWillClose(_ notification: Notification) {
        workspace.activeOverlay = .none
        shutdownWindowResources()
        window.delegate = nil
        let callback = onDidClose
        onDidClose = nil
        // Defer dropping the controller reference until AppKit finishes unwinding the close transaction.
        DispatchQueue.main.async { [self] in
            callback?(self)
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        persistWindowGeometry()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !hasShutDown, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        workspace.handleWindowFocusLost()
    }

    func windowDidMove(_ notification: Notification) {
        persistWindowGeometry()
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var windowControllers: [IDEWindowController] = []
    private var themeCancellable: AnyCancellable?
    private var systemAppearanceObserver: NSObjectProtocol?
    private var pendingOpenURLs: [URL] = []
    private var hasFinishedLaunching = false
    private var scriptsMenu: NSMenu?
    private var recentMenu: NSMenu?
    private var checkForUpdatesMenuItem: NSMenuItem?
    private var isRestartingPrepared = false
    private var tabMonitor: Any?

    var workspaces: [WorkspaceState] { windowControllers.map(\.workspace) }

    private var activeController: IDEWindowController? {
        if let keyWin = NSApp.keyWindow,
           let matched = windowControllers.first(where: { $0.window === keyWin }) {
            return matched
        }
        return windowControllers.last
    }

    private var activeWorkspace: WorkspaceState? {
        activeController?.workspace
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = LocalizationManager.shared
        _ = PluginManager.shared
        NSApp.setActivationPolicy(.regular)
        tabMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let ws = self?.activeWorkspace else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if !flags.contains(.control), !ws.cyclingTabs.isEmpty {
                ws.cyclingTabs.removeAll()
                ws.trackFocusedFile()
            }
            guard event.type == .keyDown, NSApp.modalWindow == nil, event.window === ws.hostWindow, ws.activeOverlay == .none,
                  let editor = event.window?.firstResponder as? FlashTextView, !editor.hasMarkedText() else { return event }
            if flags == [.command, .shift], event.characters == "+",
               !ShortcutStore.shared.isCustomized("zoomInAction:") {
                self?.zoomInAction(nil)
                return nil
            }
            guard event.keyCode == 48, flags == [.control] || flags == [.control, .shift] else { return event }
            ws.cycleTabs(reverse: flags.contains(.shift))
            return nil
        }
        applyAppThemeAppearance()
        applySystemAppIcon()

        systemAppearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                ThemeManager.shared.handleSystemAppearanceChanged()
                self?.applySystemAppIcon()
            }
        }

        let launchURLs = Self.parseLaunchArguments(Array(CommandLine.arguments.dropFirst())) + pendingOpenURLs
        pendingOpenURLs.removeAll()

        var initialFolder: URL?
        var remainingURLs: [URL] = []
        var extraDirectories: [URL] = []
        for url in launchURLs {
            if let target = WorkspaceState.parseExternalURL(url) {
                var isDir: ObjCBool = false
                let stdURL = target.url.standardized
                if FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDir), isDir.boolValue {
                    if initialFolder == nil {
                        initialFolder = stdURL
                        continue
                    } else if stdURL.path == initialFolder?.path {
                        continue
                    } else {
                        extraDirectories.append(stdURL)
                        continue
                    }
                }
            }
            remainingURLs.append(url)
        }

        buildMainMenu()

        let mainController = createWindow(
            initialURL: initialFolder,
            restoreLastProjectIfNil: initialFolder == nil && remainingURLs.isEmpty
        )

        let tm = ThemeManager.shared
        themeCancellable = Publishers.CombineLatest3(
            tm.$currentThemeID,
            tm.$activeThemePluginID,
            tm.$windowLayoutStyle
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.applyAppThemeAppearance()
        }

        hasFinishedLaunching = true
        Task { [weak mainController] in
            if let workspace = mainController?.workspace { await DraftRecovery.offer(to: workspace) }
        }

        // Register extra directories into window switcher without re-reloading `initialFolder`.
        for extraDir in extraDirectories {
            if !mainController.workspace.windowProjects.contains(where: { $0.standardized.path == extraDir.path }) {
                mainController.workspace.windowProjects.append(extraDir)
            }
            mainController.workspace.recordRecentProject(extraDir)
        }
        if !remainingURLs.isEmpty {
            mainController.workspace.openExternalURLs(remainingURLs)
        }
        AutoUpdateManager.shared.startBackgroundPollingIfEligible()
    }

    @discardableResult
    func createWindow(initialURL: URL?, restoreLastProjectIfNil: Bool) -> IDEWindowController {
        let ws = WorkspaceState(
            initialURL: initialURL,
            userDefaults: .standard,
            restoreLastProjectIfNil: restoreLastProjectIfNil
        )
        ws.onNewWindowRequested = { [weak self] in
            self?.newWindowAction(nil)
        }
        ws.onOpenFolderInNewWindowRequested = { [weak self] in
            self?.openFolderInNewWindowAction(nil)
        }
        ws.onOpenProjectInNewWindowRequested = { [weak self] url in
            _ = self?.createWindow(initialURL: url, restoreLastProjectIfNil: false)
        }

        let controller = IDEWindowController(workspace: ws, cascadeFrom: activeController?.window)
        controller.onDidClose = { [weak self] closed in
            self?.windowControllers.removeAll { $0 === closed }
        }
        windowControllers.append(controller)
        controller.show()
        return controller
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard hasFinishedLaunching, let controller = activeController else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        var fileURLs: [URL] = []
        for url in urls {
            if let target = WorkspaceState.parseExternalURL(url) {
                var isDir: ObjCBool = false
                let stdURL = target.url.standardized
                if FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDir), isDir.boolValue {
                    if let existing = windowControllers.first(where: {
                        $0.workspace.hasWorkspaceOpen && $0.workspace.rootURL.standardized.path == stdURL.path
                    }) {
                        existing.show()
                    } else if controller.workspace.hasWorkspaceOpen {
                        createWindow(initialURL: stdURL, restoreLastProjectIfNil: false)
                    } else {
                        controller.workspace.switchProject(to: stdURL)
                        controller.show()
                    }
                    continue
                }
            }
            fileURLs.append(url)
        }
        if !fileURLs.isEmpty {
            controller.workspace.openExternalURLs(fileURLs)
            controller.show()
        }
    }

    func prepareForRestart() -> Bool {
        for controller in windowControllers {
            if !controller.workspace.confirmTerminationWithUnsavedChanges() {
                return false
            }
        }
        for controller in windowControllers {
            controller.persistWindowGeometry()
            controller.workspace.persistCurrentProjectSession()
        }
        isRestartingPrepared = true
        return true
    }

    func cancelPreparedRestart() {
        isRestartingPrepared = false
    }

    private func applyAppThemeAppearance() {
        let isDark = ThemeManager.shared.palette.isDark
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let bg = ZedTheme.background
        NSApp.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        for controller in windowControllers {
            controller.applyWindowSurfaceStyle(isFloating: isFloating, backgroundColor: bg)
        }
    }

    private func applySystemAppIcon() {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        let isSystemDark = (style == "Dark")
        let resourceName = isSystemDark ? "AppIcon-Dark" : "AppIcon-Light"

        if let url = Bundle.module.url(forResource: resourceName, withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
            return
        }
        if let url = Bundle.main.url(forResource: resourceName, withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isRestartingPrepared {
            return .terminateNow
        }
        for controller in windowControllers {
            if !controller.workspace.confirmTerminationWithUnsavedChanges() {
                return .terminateCancel
            }
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        AutoUpdateManager.shared.stopBackgroundPolling()
        if let tabMonitor { NSEvent.removeMonitor(tabMonitor) }
        themeCancellable?.cancel()
        themeCancellable = nil
        if let systemAppearanceObserver {
            DistributedNotificationCenter.default().removeObserver(systemAppearanceObserver)
            self.systemAppearanceObserver = nil
        }
        let controllers = windowControllers
        for controller in controllers {
            controller.window.delegate = nil
            controller.shutdownWindowResources()
        }
        LocalFileHistory.shared.flush()
        LSPManager.shared.shutdownAll()
    }

    nonisolated static func parseLaunchArguments(_ arguments: [String]) -> [URL] {
        var urls: [URL] = []
        let fm = FileManager.default
        for arg in arguments {
            guard !arg.isEmpty else { continue }
            let lower = arg.lowercased()
            if lower.hasPrefix("swiftflash://") || lower.hasPrefix("file://") {
                if let url = URL(string: arg) {
                    urls.append(url)
                } else if let encoded = arg.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
                          let url = URL(string: encoded) {
                    urls.append(url)
                }
                continue
            }
            let fileURL = URL(fileURLWithPath: arg).standardized
            let exists = fm.fileExists(atPath: fileURL.path)
            if arg.hasPrefix("-") && !exists {
                continue
            }
            if exists {
                urls.append(fileURL)
                continue
            }
            // Support `path/to/file.swift:42` and `path/to/file.swift:42:10` CLI syntax.
            let resolved = WorkspaceState.resolvePathAndLineSuffix(fileURL.path)
            if resolved.line != nil, fm.fileExists(atPath: resolved.path) {
                var components = URLComponents()
                components.scheme = "swiftflash"
                components.host = "open"
                var items = [URLQueryItem(name: "path", value: resolved.path)]
                if let line = resolved.line {
                    items.append(URLQueryItem(name: "line", value: String(line)))
                }
                if let col = resolved.column {
                    items.append(URLQueryItem(name: "column", value: String(col)))
                }
                components.queryItems = items
                if let schemeURL = components.url {
                    urls.append(schemeURL)
                }
            }
        }
        return urls
    }

    // MARK: - `flash` CLI Installer

    nonisolated static func flashCLIWrapperScript(appBundlePath: String = "/Applications/SwiftFlash.app") -> String {
        let quotedBundle = ProjectTaskDetector.shellQuoted(appBundlePath)
        return """
        #!/usr/bin/env bash
        set -euo pipefail

        DEFAULT_APP_BUNDLE=\(quotedBundle)
        APP_BUNDLE="${SWIFTFLASH_APP_BUNDLE:-$DEFAULT_APP_BUNDLE}"
        if [ ! -d "$APP_BUNDLE" ]; then
          APP_BUNDLE="/Applications/SwiftFlash.app"
        fi
        if [ ! -d "$APP_BUNDLE" ]; then
          echo "SwiftFlash.app not found at $APP_BUNDLE" >&2
          exit 1
        fi

        if [ "$#" -eq 0 ]; then
          open -a "$APP_BUNDLE"
          exit 0
        fi

        ARGS=()
        for raw in "$@"; do
          if [[ "$raw" == swiftflash://* ]] || [[ "$raw" == file://* ]]; then
            ARGS+=("$raw")
            continue
          fi
          base="$raw"
          line=""
          col=""
          if [ ! -e "$base" ] && [[ "$raw" =~ ^(.+):([0-9]+):([0-9]+)$ ]]; then
            if [ -e "${BASH_REMATCH[1]}" ]; then
              base="${BASH_REMATCH[1]}"
              line="${BASH_REMATCH[2]}"
              col="${BASH_REMATCH[3]}"
            fi
          elif [ ! -e "$base" ] && [[ "$raw" =~ ^(.+):([0-9]+)$ ]]; then
            if [ -e "${BASH_REMATCH[1]}" ]; then
              base="${BASH_REMATCH[1]}"
              line="${BASH_REMATCH[2]}"
            fi
          fi
          abs_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$base")"
          if [ -n "$line" ]; then
            encoded="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe="/"))' "$abs_path")"
            if [ -n "$col" ]; then
              ARGS+=("swiftflash://file${encoded}:${line}:${col}")
            else
              ARGS+=("swiftflash://file${encoded}:${line}")
            fi
          else
            ARGS+=("$abs_path")
          fi
        done

        open -a "$APP_BUNDLE" "${ARGS[@]}"
        """
    }

    static func installFlashCLI() -> Result<String, Error> {
        let targetPath = "/usr/local/bin/flash"
        let bundlePath = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL.path
            : "/Applications/SwiftFlash.app"
        let script = flashCLIWrapperScript(appBundlePath: bundlePath)

        let fm = FileManager.default
        let binDir = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        if fm.isWritableFile(atPath: binDir.path) {
            do {
                try script.write(toFile: targetPath, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetPath)
                return .success(targetPath)
            } catch {
                return .failure(error)
            }
        }

        // Write to a temporary script and elevate with macOS standard administrator authorization prompt.
        let tempURL = fm.temporaryDirectory.appendingPathComponent("swiftflash-cli-\(UUID().uuidString).sh")
        do {
            try script.write(to: tempURL, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: tempURL) }
            let shellCmd = "mkdir -p /usr/local/bin && install -m 755 \(ProjectTaskDetector.shellQuoted(tempURL.path)) /usr/local/bin/flash"
            let escapedAppleScript = shellCmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let res = ProcessRunner.run(
                executablePath: "/usr/bin/osascript",
                arguments: ["-e", "do shell script \"\(escapedAppleScript)\" with administrator privileges"],
                timeoutSeconds: 60
            )
            if res.exitCode == 0 {
                return .success(targetPath)
            }
            let errMsg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(NSError(
                domain: "SwiftFlashCLI",
                code: Int(res.exitCode),
                userInfo: [NSLocalizedDescriptionKey: errMsg.isEmpty ? "Installation cancelled" : errMsg]
            ))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Menu Actions

    @objc private func newWindowAction(_ sender: Any?) {
        createWindow(initialURL: nil, restoreLastProjectIfNil: false)
    }

    @objc private func openFolderInNewWindowAction(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n("dialog.openFolder.prompt")
        panel.message = L10n("dialog.openFolder.message")
        if panel.runModal() == .OK, let url = panel.url {
            createWindow(initialURL: url, restoreLastProjectIfNil: false)
        }
    }

    @objc private func openFolderAction(_ sender: Any?) {
        activeWorkspace?.openFolderPanel()
    }

    @objc private func openFilesAction(_ sender: Any?) { activeWorkspace?.openFilesPanel() }
    @objc private func compareFilesAction(_ sender: Any?) { activeWorkspace?.chooseFilesToCompare() }
    @objc private func saveAsAction(_ sender: Any?) { activeWorkspace?.saveAs() }
    @objc private func saveAllAction(_ sender: Any?) {
        guard let ws = activeWorkspace else { return }
        Task { await ws.saveAll() }
    }
    @objc private func revertAction(_ sender: Any?) {
        if let tab = activeWorkspace?.focusedTab { activeWorkspace?.revertFile(tab) }
    }
    @objc private func reopenAction(_ sender: Any?) { activeWorkspace?.reopenClosedFile() }
    @objc private func openRecent(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { activeWorkspace?.openFile(url: url) }
    }
    @objc private func clearRecent(_ item: NSMenuItem) { activeWorkspace?.recentFiles = [] }

    @objc private func newFileAction(_ sender: Any?) {
        activeWorkspace?.createNewUntitledFile()
    }

    @objc private func saveFileAction(_ sender: Any?) {
        activeWorkspace?.saveActiveTabWithOptionalFormatting()
    }

    @objc private func closeTabAction(_ sender: Any?) {
        if let keyWin = NSApp.keyWindow,
           !windowControllers.contains(where: { $0.window === keyWin }) {
            keyWin.performClose(sender)
            return
        }
        guard let controller = activeController else { return }
        if controller.workspace.openTabs.isEmpty {
            controller.window.performClose(sender)
        } else {
            controller.workspace.closeActiveTab()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if action == #selector(toggleWrapAction(_:)) {
            menuItem.state = (activeWorkspace?.effectiveWordWrap ?? ThemeManager.shared.editing.wrap) ? .on : .off
            if activeWorkspace?.projectSettings.wordWrap != nil { return false }
        }
        let responder = NSApp.keyWindow?.firstResponder
        if let id = menuItem.identifier?.rawValue, ShortcutStore.shared.isCustomized(id),
           (responder is PTYTerminalNSView || responder is NSTextView || NSApp.modalWindow != nil || SwitcherKeyboardSupport.hasActiveMarkedText()) {
            return false
        }
        let isEditorFocused = responder is FlashTextView
        let isTerminalFocused = responder is PTYTerminalNSView

        switch action {
        case #selector(saveAsAction(_:)), #selector(saveFileAction(_:)):
            return activeWorkspace?.focusedTab.map { $0.virtualKey == nil } ?? false
        case #selector(revertAction(_:)):
            return activeWorkspace?.focusedTab?.url != nil
        case #selector(editorCommandAction(_:)), #selector(toggleCommentAction(_:)),
             #selector(selectNextOccurrenceAction(_:)),
             #selector(deleteLineAction(_:)),
             #selector(formatDocumentAction(_:)),
             #selector(formatSelectionAction(_:)),
             #selector(triggerCompletionAction(_:)),
             #selector(goToDefinitionAction(_:)),
             #selector(goToDeclarationAction(_:)),
             #selector(goToTypeDefinitionAction(_:)),
             #selector(goToImplementationAction(_:)),
             #selector(peekDefinitionAction(_:)),
             #selector(findReferencesAction(_:)),
             #selector(showHoverAction(_:)),
             #selector(quickFixAction(_:)),
             #selector(renameSymbolAction(_:)):
            return isEditorFocused
        case #selector(navigateBackAction(_:)),
             #selector(navigateForwardAction(_:)):
            return !isTerminalFocused && activeWorkspace != nil
        case #selector(runUserScriptMenuAction(_:)):
            return activeWorkspace != nil
        default:
            return true
        }
    }

    @objc private func quickOpenAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.quickOpen)
    }

    @objc private func commandPaletteAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.commandPalette)
    }

    @objc private func symbolOutlineAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.symbolOutline)
    }

    @objc private func workspaceSymbolsAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.workspaceSymbols)
    }

    @objc private func switchProjectAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.projectSwitcher)
    }

    @objc private func switchWorktreeAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.worktreeSwitcher)
    }

    @objc private func switchBranchAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.branchSwitcher)
    }

    @objc private func openSettingsAction(_ sender: Any?) {
        activeWorkspace?.toggleOverlay(.settings)
    }

    @objc func checkForUpdatesAction(_ sender: Any?) {
        let updater = AutoUpdateManager.shared
        if updater.readyRelease != nil {
            updater.restartAndApplyUpdate()
            return
        }
        Task { @MainActor [weak self] in
            await updater.checkForUpdates(userInitiated: true)
            guard let self else { return }
            switch updater.state {
            case .upToDate:
                let msg = L10n("update.status.upToDateFormat", updater.currentVersionString)
                if let ws = self.activeWorkspace {
                    ws.statusMessage = msg
                } else {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = L10n("command.checkForUpdates")
                    alert.informativeText = msg
                    alert.addButton(withTitle: L10n("common.done"))
                    alert.runModal()
                }
            case .readyToRestart(let release):
                self.activeWorkspace?.statusMessage = L10n("update.status.readyFormat", release.version)
            case .failed(let errorMessage):
                let msg = L10n("update.status.failedFormat", errorMessage)
                if let ws = self.activeWorkspace {
                    ws.statusMessage = msg
                } else {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = L10n("command.checkForUpdates")
                    alert.informativeText = msg
                    alert.addButton(withTitle: L10n("common.done"))
                    alert.runModal()
                }
            case .idle, .checking, .downloading:
                break
            }
        }
    }

    @objc private func zoomInAction(_ sender: Any?) {
        ThemeManager.shared.increaseFontSize()
    }

    @objc private func zoomOutAction(_ sender: Any?) {
        ThemeManager.shared.decreaseFontSize()
    }

    @objc private func resetZoomAction(_ sender: Any?) {
        ThemeManager.shared.resetFontSize()
    }

    @objc private func globalSearchAction(_ sender: Any?) {
        activeController?.rootController.mainSplitController.ensureSidebarVisible(mode: .search)
        activeWorkspace?.searchFocusNonce &+= 1
    }

    @objc private func toggleGitPanelAction(_ sender: Any?) {
        activeController?.rootController.mainSplitController.selectOrToggleSidebar(mode: .git)
    }

    @objc private func viewGitDiffAction(_ sender: Any?) {
        activeWorkspace?.openGitDiffInEditor()
    }

    @objc private func toggleWrapAction(_ sender: Any?) {
        guard activeWorkspace?.projectSettings.wordWrap == nil else { return }
        ThemeManager.shared.editing.wrap.toggle()
    }

    @objc private func scrollToLineStartAction(_ sender: Any?) {
        activeWorkspace?.scrollFocusedEditorToLineStart()
    }

    @objc private func editorCommandAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? EditorCommand, let ws = activeWorkspace else { return }
        ws.handlers(for: ws.focusedEditorPane)?.performEdit?(command)
    }

    @objc private func toggleSidebarAction(_ sender: Any?) {
        activeController?.rootController.mainSplitController.toggleSidebar()
    }

    @objc private func toggleSplitEditorAction(_ sender: Any?) {
        activeWorkspace?.toggleSplitEditor()
    }

    @objc private func toggleMarkdownPreviewAction(_ sender: Any?) {
        activeWorkspace?.toggleMarkdownPreview()
    }

    @objc private func toggleTerminalAction(_ sender: Any?) {
        activeController?.rootController.mainSplitController.toggleTerminal()
    }

    @objc private func newTerminalTabAction(_ sender: Any?) {
        activeWorkspace?.onNewTerminalTabAction?()
    }

    @objc private func toggleCommentAction(_ sender: Any?) {
        activeWorkspace?.onToggleCommentRequested?()
    }

    @objc private func selectNextOccurrenceAction(_ sender: Any?) {
        activeWorkspace?.onSelectNextOccurrenceAction?()
    }

    @objc private func deleteLineAction(_ sender: Any?) {
        activeWorkspace?.onDeleteLinesAction?()
    }

    @objc private func formatDocumentAction(_ sender: Any?) {
        activeWorkspace?.formatActiveDocument()
    }

    @objc private func formatSelectionAction(_ sender: Any?) {
        activeWorkspace?.formatSelectionOrDocument()
    }

    @objc private func findAction(_ sender: Any?) {
        activeWorkspace?.presentFindBar(replace: false)
    }

    @objc private func findReplaceAction(_ sender: Any?) {
        activeWorkspace?.presentFindBar(replace: true)
    }

    @objc private func findNextAction(_ sender: Any?) {
        activeWorkspace?.findNextInActiveFile()
    }

    @objc private func findPreviousAction(_ sender: Any?) {
        activeWorkspace?.findPreviousInActiveFile()
    }

    @objc private func goToLineAction(_ sender: Any?) {
        activeWorkspace?.presentGoToLine()
    }

    @objc private func navigateBackAction(_ sender: Any?) {
        activeWorkspace?.navigateBack()
    }

    @objc private func navigateForwardAction(_ sender: Any?) {
        activeWorkspace?.navigateForward()
    }

    @objc private func previousTabAction(_ sender: Any?) {
        activeWorkspace?.selectAdjacentTab(delta: -1)
    }

    @objc private func nextTabAction(_ sender: Any?) {
        activeWorkspace?.selectAdjacentTab(delta: 1)
    }

    @objc private func selectTabNumberAction(_ sender: NSMenuItem) {
        activeWorkspace?.selectTabAtIndex(sender.tag)
    }

    @objc private func triggerCompletionAction(_ sender: Any?) {
        activeWorkspace?.onRequestCompletionAction?()
    }

    @objc private func showHoverAction(_ sender: Any?) {
        activeWorkspace?.onShowHoverAction?()
    }

    @objc private func goToDefinitionAction(_ sender: Any?) {
        activeWorkspace?.onGoToDefinitionAction?()
    }

    @objc private func goToDeclarationAction(_ sender: Any?) {
        activeWorkspace?.onGoToDeclarationAction?()
    }

    @objc private func goToTypeDefinitionAction(_ sender: Any?) {
        activeWorkspace?.onGoToTypeDefinitionAction?()
    }

    @objc private func goToImplementationAction(_ sender: Any?) {
        activeWorkspace?.onGoToImplementationAction?()
    }

    @objc private func peekDefinitionAction(_ sender: Any?) {
        activeWorkspace?.onPeekDefinitionAction?()
    }

    @objc private func findReferencesAction(_ sender: Any?) {
        activeWorkspace?.onFindReferencesAction?()
    }

    @objc private func quickFixAction(_ sender: Any?) {
        activeWorkspace?.onRequestCodeActionsAction?()
    }

    @objc private func renameSymbolAction(_ sender: Any?) {
        activeWorkspace?.onRequestRenameAction?()
    }

    @objc private func nextDiagnosticAction(_ sender: Any?) {
        _ = activeWorkspace?.jumpToDiagnostic(next: true)
    }

    @objc private func previousDiagnosticAction(_ sender: Any?) {
        _ = activeWorkspace?.jumpToDiagnostic(next: false)
    }

    @objc private func runProjectAction(_ sender: Any?) {
        activeWorkspace?.runDefaultRunTask()
    }

    @objc private func testProjectAction(_ sender: Any?) {
        activeWorkspace?.runDefaultTestTask()
    }

    @objc private func stopTaskAction(_ sender: Any?) {
        activeWorkspace?.stopRunningTask()
    }

    @objc private func showProblemsAction(_ sender: Any?) {
        activeWorkspace?.showBottomPanel(.problems)
    }

    @objc private func nextSearchResultAction(_ sender: Any?) {
        activeWorkspace?.selectNextSearchResult()
    }

    @objc private func previousSearchResultAction(_ sender: Any?) {
        activeWorkspace?.selectPreviousSearchResult()
    }

    @objc private func replacePreviewAction(_ sender: Any?) {
        activeWorkspace?.startReplace(.preview)
    }

    @objc private func nextMergeConflictAction(_ sender: Any?) {
        activeWorkspace?.jumpToAdjacentMergeConflict(next: true)
    }

    @objc private func previousMergeConflictAction(_ sender: Any?) {
        activeWorkspace?.jumpToAdjacentMergeConflict(next: false)
    }

    @objc func splitTerminalRightAction(_ sender: Any?) {
        guard let ws = activeWorkspace, let ctrl = activeController else { return }
        ws.showBottomPanel(.terminal)
        ctrl.rootController.mainSplitController.rightSplitController.terminalManager.splitTerminal(axis: .horizontal, fallbackDirectory: ws.rootURL)
    }

    @objc func splitTerminalDownAction(_ sender: Any?) {
        guard let ws = activeWorkspace, let ctrl = activeController else { return }
        ws.showBottomPanel(.terminal)
        ctrl.rootController.mainSplitController.rightSplitController.terminalManager.splitTerminal(axis: .vertical, fallbackDirectory: ws.rootURL)
    }

    @objc private func rerunLastTaskAction(_ sender: Any?) {
        activeWorkspace?.rerunLastTask()
    }

    @objc private func reloadProjectSettingsAction(_ sender: Any?) {
        activeWorkspace?.reloadProjectSettings()
    }

    @objc private func showReferencesAction(_ sender: Any?) {
        activeWorkspace?.showBottomPanel(.references)
    }

    // MARK: - Main Menu Bar Construction

    private func buildMainMenu() {
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        // App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.delegate = self
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: L10n("menu.app.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let updateItem = NSMenuItem(title: L10n("menu.app.checkForUpdates"), action: #selector(checkForUpdatesAction(_:)), keyEquivalent: "")
        updateItem.target = self
        appMenu.addItem(updateItem)
        self.checkForUpdatesMenuItem = updateItem
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(makeItem(L10n("menu.app.settings"), action: #selector(openSettingsAction(_:)), key: ","))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: L10n("menu.app.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // File Menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: L10n("menu.file"))
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(makeItem(L10n("menu.file.new"), action: #selector(newFileAction(_:)), key: "n"))
        fileMenu.addItem(makeItem(L10n("menu.file.newWindow"), action: #selector(newWindowAction(_:)), key: "N"))
        fileMenu.addItem(makeItem(L10n("file.open"), action: #selector(openFilesAction(_:)), key: "o"))
        fileMenu.addItem(makeItem(L10n("compare.title"), action: #selector(compareFilesAction(_:)), key: ""))
        fileMenu.addItem(makeItem(L10n("menu.file.openFolder"), action: #selector(openFolderAction(_:)), key: ""))
        let recent = NSMenu(title: L10n("file.recent"))
        recent.delegate = self
        recentMenu = recent
        fileMenu.addItem(withTitle: recent.title, action: nil, keyEquivalent: "").submenu = recent
        fileMenu.addItem(NSMenuItem(title: L10n("menu.file.openFolderNewWindow"), action: #selector(openFolderInNewWindowAction(_:)), keyEquivalent: ""))
        let switchProjItem = NSMenuItem(title: L10n("menu.file.switchProject"), action: #selector(switchProjectAction(_:)), keyEquivalent: "o")
        switchProjItem.keyEquivalentModifierMask = [.control, .command]
        fileMenu.addItem(switchProjItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(makeItem(L10n("menu.file.save"), action: #selector(saveFileAction(_:)), key: "s"))
        fileMenu.addItem(makeItem(L10n("file.saveAs"), action: #selector(saveAsAction(_:)), key: "S"))
        let saveAll = makeItem(L10n("file.saveAll"), action: #selector(saveAllAction(_:)), key: "s")
        saveAll.keyEquivalentModifierMask = [.option, .command]
        fileMenu.addItem(saveAll)
        fileMenu.addItem(makeItem(L10n("file.revert"), action: #selector(revertAction(_:)), key: ""))
        fileMenu.addItem(makeItem(L10n("tab.reopen"), action: #selector(reopenAction(_:)), key: "T"))
        fileMenu.addItem(makeItem(L10n("menu.file.closeTab"), action: #selector(closeTabAction(_:)), key: "w"))

        // Edit Menu
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L10n("menu.edit"))
        editMenuItem.submenu = editMenu
        editMenu.addItem(makeItem(L10n("menu.edit.undo"), action: Selector(("undo:")), key: "z"))
        editMenu.addItem(makeItem(L10n("menu.edit.redo"), action: Selector(("redo:")), key: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(makeItem(L10n("menu.edit.cut"), action: #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(makeItem(L10n("menu.edit.copy"), action: #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(makeItem(L10n("menu.edit.paste"), action: #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(makeItem(L10n("menu.edit.selectAll"), action: #selector(NSText.selectAll(_:)), key: "a"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(makeItem(L10n("menu.edit.toggleComment"), action: #selector(toggleCommentAction(_:)), key: "/"))
        editMenu.addItem(makeItem(L10n("menu.edit.selectNextOccurrence"), action: #selector(selectNextOccurrenceAction(_:)), key: "d"))
        editMenu.addItem(makeItem(L10n("menu.edit.deleteLine"), action: #selector(deleteLineAction(_:)), key: "K"))
        let formatItem = NSMenuItem(title: L10n("menu.edit.formatDocument"), action: #selector(formatDocumentAction(_:)), keyEquivalent: "f")
        formatItem.keyEquivalentModifierMask = [.option, .shift]
        editMenu.addItem(formatItem)
        editMenu.addItem(NSMenuItem(title: L10n("menu.edit.formatSelection"), action: #selector(formatSelectionAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(makeItem(L10n("menu.edit.find"), action: #selector(findAction(_:)), key: "f"))
        let findReplaceItem = NSMenuItem(title: L10n("menu.edit.findReplace"), action: #selector(findReplaceAction(_:)), keyEquivalent: "f")
        findReplaceItem.keyEquivalentModifierMask = [.option, .command]
        editMenu.addItem(findReplaceItem)
        editMenu.addItem(makeItem(L10n("menu.edit.findNext"), action: #selector(findNextAction(_:)), key: "g"))
        editMenu.addItem(makeItem(L10n("menu.edit.findPrevious"), action: #selector(findPreviousAction(_:)), key: "G"))
        editMenu.addItem(makeItem(L10n("menu.edit.findInWorkspace"), action: #selector(globalSearchAction(_:)), key: "F"))
        editMenu.addItem(NSMenuItem(title: L10n("search.nextResult"), action: #selector(nextSearchResultAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("search.prevResult"), action: #selector(previousSearchResultAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("search.replacePreview.title"), action: #selector(replacePreviewAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem.separator())
        let completionItem = NSMenuItem(title: L10n("menu.edit.triggerCompletion"), action: #selector(triggerCompletionAction(_:)), keyEquivalent: " ")
        completionItem.keyEquivalentModifierMask = [.control]
        editMenu.addItem(completionItem)
        editMenu.addItem(makeItem(L10n("menu.edit.showHover"), action: #selector(showHoverAction(_:)), key: "k"))
        editMenu.addItem(NSMenuItem(title: L10n("menu.edit.goToDefinition"), action: #selector(goToDefinitionAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.go.declaration"), action: #selector(goToDeclarationAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.go.typeDefinition"), action: #selector(goToTypeDefinitionAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.go.implementation"), action: #selector(goToImplementationAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("lsp.navigation.peekDefinition"), action: #selector(peekDefinitionAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.edit.findReferences"), action: #selector(findReferencesAction(_:)), keyEquivalent: ""))
        let quickFixItem = NSMenuItem(title: L10n("menu.edit.quickFix"), action: #selector(quickFixAction(_:)), keyEquivalent: "\r")
        quickFixItem.keyEquivalentModifierMask = [.option]
        editMenu.addItem(quickFixItem)
        editMenu.addItem(NSMenuItem(title: L10n("menu.edit.renameSymbol"), action: #selector(renameSymbolAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.go.nextProblem"), action: #selector(nextDiagnosticAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("menu.go.previousProblem"), action: #selector(previousDiagnosticAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("git.conflict.next"), action: #selector(nextMergeConflictAction(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: L10n("git.conflict.prev"), action: #selector(previousMergeConflictAction(_:)), keyEquivalent: ""))

        editMenu.addItem(.separator())
        for command in EditorCommand.allCases {
            let item = makeItem(L10n(command.key), action: #selector(editorCommandAction(_:)), key: command == .selectMatches ? "L" : "")
            item.representedObject = command
            editMenu.addItem(item)
        }

        // Go Menu
        let goMenuItem = NSMenuItem()
        mainMenu.addItem(goMenuItem)
        let goMenu = NSMenu(title: L10n("menu.go"))
        goMenuItem.submenu = goMenu
        let backItem = NSMenuItem(title: L10n("menu.go.back"), action: #selector(navigateBackAction(_:)), keyEquivalent: "-")
        backItem.keyEquivalentModifierMask = [.control]
        goMenu.addItem(backItem)
        let fwdItem = NSMenuItem(title: L10n("menu.go.forward"), action: #selector(navigateForwardAction(_:)), keyEquivalent: "-")
        fwdItem.keyEquivalentModifierMask = [.control, .shift]
        goMenu.addItem(fwdItem)
        goMenu.addItem(NSMenuItem.separator())
        goMenu.addItem(makeItem(L10n("menu.view.quickOpen"), action: #selector(quickOpenAction(_:)), key: "p"))
        goMenu.addItem(makeItem(L10n("symbols.title"), action: #selector(symbolOutlineAction(_:)), key: "O"))
        goMenu.addItem(makeItem(L10n("symbols.workspaceTitle"), action: #selector(workspaceSymbolsAction(_:)), key: "t"))
        goMenu.addItem(makeItem(L10n("menu.edit.goToLine"), action: #selector(goToLineAction(_:)), key: "l"))
        goMenu.addItem(NSMenuItem.separator())
        let prevTabItem = NSMenuItem(title: L10n("menu.go.previousTab"), action: #selector(previousTabAction(_:)), keyEquivalent: "[")
        prevTabItem.keyEquivalentModifierMask = [.command, .shift]
        goMenu.addItem(prevTabItem)
        let nextTabItem = NSMenuItem(title: L10n("menu.go.nextTab"), action: #selector(nextTabAction(_:)), keyEquivalent: "]")
        nextTabItem.keyEquivalentModifierMask = [.command, .shift]
        goMenu.addItem(nextTabItem)
        for num in 1...9 {
            let item = NSMenuItem(title: "Tab \(num)", action: #selector(selectTabNumberAction(_:)), keyEquivalent: "\(num)")
            item.keyEquivalentModifierMask = [.command]
            item.tag = num - 1
            item.isHidden = true
            goMenu.addItem(item)
        }

        // View Menu
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: L10n("menu.view"))
        viewMenuItem.submenu = viewMenu
        viewMenu.addItem(makeItem(L10n("commandPalette.title"), action: #selector(commandPaletteAction(_:)), key: "P"))
        viewMenu.addItem(makeItem(L10n("menu.view.toggleSplitEditor"), action: #selector(toggleSplitEditorAction(_:)), key: "\\"))
        viewMenu.addItem(makeItem(L10n("menu.view.toggleMarkdownPreview"), action: #selector(toggleMarkdownPreviewAction(_:)), key: "V"))
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(makeItem(L10n("menu.view.switchWorktree"), action: #selector(switchWorktreeAction(_:)), key: "W"))
        viewMenu.addItem(makeItem(L10n("menu.view.switchBranch"), action: #selector(switchBranchAction(_:)), key: "B"))
        viewMenu.addItem(NSMenuItem.separator())
        let wrap = makeItem(L10n("editing.wrap"), action: #selector(toggleWrapAction(_:)), key: "z")
        wrap.keyEquivalentModifierMask = [.option]
        viewMenu.addItem(wrap)
        viewMenu.addItem(NSMenuItem(title: L10n("command.scrollToLineStart"), action: #selector(scrollToLineStartAction(_:)), keyEquivalent: ""))
        viewMenu.addItem(makeItem(L10n("menu.view.zoomIn"), action: #selector(zoomInAction(_:)), key: "="))
        viewMenu.addItem(makeItem(L10n("menu.view.zoomOut"), action: #selector(zoomOutAction(_:)), key: "-"))
        viewMenu.addItem(makeItem(L10n("menu.view.resetZoom"), action: #selector(resetZoomAction(_:)), key: "0"))
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(makeItem(L10n("menu.view.toggleSidebar"), action: #selector(toggleSidebarAction(_:)), key: "b"))
        let toggleGitItem = NSMenuItem(title: L10n("menu.view.toggleGitPanel"), action: #selector(toggleGitPanelAction(_:)), keyEquivalent: "g")
        toggleGitItem.keyEquivalentModifierMask = [.control, .shift]
        viewMenu.addItem(toggleGitItem)
        let viewDiffItem = NSMenuItem(title: L10n("menu.view.viewGitDiff"), action: #selector(viewGitDiffAction(_:)), keyEquivalent: "d")
        viewDiffItem.keyEquivalentModifierMask = [.control, .command]
        viewMenu.addItem(viewDiffItem)
        viewMenu.addItem(makeItem(L10n("menu.view.toggleTerminal"), action: #selector(toggleTerminalAction(_:)), key: "j"))
        let newTermItem = NSMenuItem(title: L10n("terminal.newTab"), action: #selector(newTerminalTabAction(_:)), keyEquivalent: "`")
        newTermItem.keyEquivalentModifierMask = [.control, .shift]
        viewMenu.addItem(newTermItem)
        viewMenu.addItem(NSMenuItem(title: L10n("terminal.split.right"), action: #selector(splitTerminalRightAction(_:)), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: L10n("terminal.split.down"), action: #selector(splitTerminalDownAction(_:)), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: L10n("menu.view.showProblems"), action: #selector(showProblemsAction(_:)), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: L10n("menu.view.showReferences"), action: #selector(showReferencesAction(_:)), keyEquivalent: ""))

        // Run Menu
        let runMenuItem = NSMenuItem()
        mainMenu.addItem(runMenuItem)
        let runMenu = NSMenu(title: L10n("menu.run"))
        runMenuItem.submenu = runMenu
        runMenu.addItem(makeItem(L10n("menu.run.run"), action: #selector(runProjectAction(_:)), key: "r"))
        runMenu.addItem(NSMenuItem(title: L10n("runner.rerunLast"), action: #selector(rerunLastTaskAction(_:)), keyEquivalent: ""))
        runMenu.addItem(makeItem(L10n("menu.run.test"), action: #selector(testProjectAction(_:)), key: "u"))
        runMenu.addItem(makeItem(L10n("menu.run.stop"), action: #selector(stopTaskAction(_:)), key: "."))
        runMenu.addItem(NSMenuItem.separator())
        runMenu.addItem(NSMenuItem(title: L10n("settings.reloadProject"), action: #selector(reloadProjectSettingsAction(_:)), keyEquivalent: ""))

        // Scripts Menu (CotEditor-style zero-runtime user scripts, scanned on demand)
        let scriptsMenuItem = NSMenuItem()
        mainMenu.addItem(scriptsMenuItem)
        let dynamicScriptsMenu = NSMenu(title: L10n("menu.scripts"))
        dynamicScriptsMenu.delegate = self
        scriptsMenuItem.submenu = dynamicScriptsMenu
        self.scriptsMenu = dynamicScriptsMenu
        rebuildScriptsMenu(dynamicScriptsMenu)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu
        ShortcutStore.shared.install(in: mainMenu)
    }

    private func makeItem(_ title: String, action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if key.count == 1, let ch = key.first, ch.isUppercase {
            item.keyEquivalentModifierMask = [.command, .shift]
        } else {
            item.keyEquivalentModifierMask = [.command]
        }
        return item
    }

    // MARK: - Dynamic User Scripts Menu (NSMenuDelegate)

    func menuNeedsUpdate(_ menu: NSMenu) {
        if let updateItem = checkForUpdatesMenuItem, menu === updateItem.menu {
            if let release = AutoUpdateManager.shared.readyRelease {
                updateItem.title = L10n("menu.app.restartToUpdateFormat", release.version)
            } else {
                updateItem.title = L10n("menu.app.checkForUpdates")
            }
        }
        if menu === recentMenu {
            menu.removeAllItems()
            for url in activeWorkspace?.recentFiles ?? [] {
                let item = menu.addItem(withTitle: (url.path as NSString).abbreviatingWithTildeInPath,
                                        action: #selector(openRecent(_:)), keyEquivalent: "")
                item.representedObject = url
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: L10n("file.clearRecent"), action: #selector(clearRecent(_:)), keyEquivalent: "")
        }
        if menu === scriptsMenu {
            rebuildScriptsMenu(menu)
        }
    }

    private func rebuildScriptsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let scripts = UserScriptRunner.discoverScripts()
        if scripts.isEmpty {
            let emptyItem = NSMenuItem(title: L10n("scripts.menu.empty"), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for script in scripts {
                let item = NSMenuItem(
                    title: script.name,
                    action: #selector(runUserScriptMenuAction(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = script
                menu.addItem(item)
            }
        }
        menu.addItem(NSMenuItem.separator())
        let openFolderItem = NSMenuItem(
            title: L10n("scripts.menu.openFolder"),
            action: #selector(openScriptsFolderAction(_:)),
            keyEquivalent: ""
        )
        openFolderItem.target = self
        menu.addItem(openFolderItem)
    }

    @objc private func runUserScriptMenuAction(_ sender: NSMenuItem) {
        guard let script = sender.representedObject as? UserScriptItem else { return }
        activeWorkspace?.runUserScript(script)
    }

    @objc private func openScriptsFolderAction(_ sender: Any?) {
        UserScriptRunner.openScriptsFolder()
    }
}
