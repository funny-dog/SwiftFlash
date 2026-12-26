import AppKit
import XCTest
@testable import SwiftFlash

final class Batch4CompactLayoutAndTerminalDockTests: XCTestCase {
    @MainActor
    func testWindowLayoutStyleCompactPersistenceAndLegacyFallback() {
        let manager = ThemeManager.shared
        let defaults = UserDefaults.standard
        let originalStyle = manager.windowLayoutStyle
        let originalRaw = defaults.object(forKey: "swiftflash.windowLayoutStyle")
        defer {
            manager.windowLayoutStyle = originalStyle
            if let originalRaw {
                defaults.set(originalRaw, forKey: "swiftflash.windowLayoutStyle")
            } else {
                defaults.removeObject(forKey: "swiftflash.windowLayoutStyle")
            }
        }

        XCTAssertEqual(WindowLayoutStyle.defaultStyle, .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: nil), .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "legacy_unknown"), .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "classic"), .classic)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "floatingIslands"), .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "compact"), .compact)

        manager.windowLayoutStyle = .compact
        XCTAssertEqual(defaults.string(forKey: "swiftflash.windowLayoutStyle"), "compact")
        XCTAssertTrue(manager.windowLayoutStyle.isCompact)

        manager.windowLayoutStyle = .classic
        XCTAssertFalse(manager.windowLayoutStyle.isCompact)
        XCTAssertEqual(defaults.string(forKey: "swiftflash.windowLayoutStyle"), "classic")
    }

    @MainActor
    func testCompactLocalizationKeysExistInBothLanguages() {
        let requiredKeys = [
            "settings.layout.compact",
            "settings.layout.compactDesc",
            "compact.moreActions",
            "compact.layoutTitle",
            "compact.terminalInEditorBadge",
            "panel.dock.bottom",
            "panel.dock.right",
            "panel.dock.toggleHelp",
            "panel.maximize",
            "panel.restore",
            "panel.maximizeHelp",
            "panel.restoreHelp",
            "terminal.tab.title",
            "terminal.tab.moveToEditor",
            "terminal.tab.moveToEditorHelp",
            "terminal.tab.moveBackToPanel",
            "terminal.tab.moveBackToPanelKeepSession",
            "terminal.tab.moveBackTooltip",
            "terminal.tab.hostedInEditorMessage",
            "terminal.tab.focusInEditor",
            "terminal.tab.readOnlyHint",
            "terminal.tab.terminateSession",
            "terminal.tab.terminateAllSessions"
        ]
        for key in requiredKeys {
            XCTAssertNotNil(LocalizationManager.defaultEnglishStrings[key], "Missing EN key: \(key)")
            XCTAssertNotNil(LocalizationManager.fallbackSimplifiedChineseStrings[key], "Missing ZH key: \(key)")
        }
    }

    func testSessionPersistenceBackwardCompatibleWithCompactDockFields() throws {
        // Legacy JSON payload without Batch 4 fields must still decode cleanly.
        let legacyJSON = """
        {
          "projectPath": "/tmp/example",
          "openTabs": [],
          "activeFilePath": null,
          "secondaryFilePath": null,
          "isSplitEditorActive": false,
          "isSidebarVisible": true,
          "isTerminalVisible": true,
          "sidebarModeRaw": "Explorer",
          "bottomPanelTabRaw": "terminal",
          "updatedAt": 1700000000
        }
        """
        let decodedLegacy = try JSONDecoder().decode(PersistedProjectSession.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.toolPanelDockRaw)
        XCTAssertNil(decodedLegacy.toolPanelSideWidth)
        XCTAssertNil(decodedLegacy.isTerminalHostedInEditor)

        var updated = decodedLegacy
        updated.toolPanelDockRaw = ToolPanelDockPosition.right.rawValue
        updated.toolPanelSideWidth = 380
        updated.isTerminalHostedInEditor = true

        let roundTrip = try JSONDecoder().decode(PersistedProjectSession.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(roundTrip.toolPanelDockRaw, "right")
        XCTAssertEqual(roundTrip.toolPanelSideWidth, 380)
        XCTAssertEqual(roundTrip.isTerminalHostedInEditor, true)
    }

    @MainActor
    func testCompactLayoutGeometryDockingMaximizeAndRestore() throws {
        let manager = ThemeManager.shared
        let originalStyle = manager.windowLayoutStyle
        let originalBreadcrumbs = manager.showBreadcrumbs
        let tempSuite = "sf.batch4.geom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: tempSuite))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-b4-geom-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let sampleURL = tempDir.appendingPathComponent("Sample.swift")
        let sampleLines = (1...80).map { "let line\($0) = \($0) * 2" }.joined(separator: "\n") + "\n"
        try sampleLines.write(to: sampleURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.openFile(url: sampleURL)
        ws.isSidebarVisible = true
        ws.isTerminalVisible = true
        let rootVC = RootIDEViewController(workspace: ws)

        defer {
            rootVC.shutdownObservers()
            rootVC.mainSplitController.shutdownTerminal()
            ws.teardownResources()
            manager.windowLayoutStyle = originalStyle
            manager.showBreadcrumbs = originalBreadcrumbs
            defaults.removePersistentDomain(forName: tempSuite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = rootVC
        window.setContentSize(NSSize(width: 1200, height: 760))

        func pumpLayout(_ delay: TimeInterval = 0.2) {
            rootVC.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(delay))
            rootVC.view.layoutSubtreeIfNeeded()
        }

        manager.showBreadcrumbs = true
        let lineHeight = manager.computedLineHeight()

        func saveShot(_ name: String) throws {
            guard let dirPath = ProcessInfo.processInfo.environment["BATCH4_SCREENSHOT_DIR"], !dirPath.isEmpty else { return }
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            CATransaction.flush()
            rootVC.view.displayIfNeeded()
            let size = rootVC.view.bounds.size
            let scale: CGFloat = 2
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: nil,
                      width: Int(size.width * scale),
                      height: Int(size.height * scale),
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            ctx.scaleBy(x: scale, y: scale)
            if manager.windowLayoutStyle == .floatingIslands {
                ctx.setFillColor(NSColor(red: 0.20, green: 0.24, blue: 0.30, alpha: 1).cgColor)
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            if let rootLayer = rootVC.view.layer {
                rootLayer.render(in: ctx)
                if let cg = ctx.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try data.write(to: dirURL.appendingPathComponent("\(name).png"))
                    }
                }
            }
        }

        // 1. Floating Islands baseline (with terminal hidden for fair code-line comparison)
        ws.isTerminalVisible = false
        manager.windowLayoutStyle = .floatingIslands
        pumpLayout()
        try saveShot("01-floating-1200x760")
        let floatingEditorFrame = rootVC.mainSplitController.rightSplitController.editorWrapper.view.frame
        let floatingCodeHeight = floatingEditorFrame.height - 38 - 22 // tab bar + breadcrumb bar
        let floatingLines = Int(floor(floatingCodeHeight / lineHeight))

        // 2. Classic baseline
        manager.windowLayoutStyle = .classic
        pumpLayout()
        try saveShot("02-classic-1200x760")
        let classicEditorFrame = rootVC.mainSplitController.rightSplitController.editorWrapper.view.frame
        let classicCodeHeight = classicEditorFrame.height - 32 - 22 // tab bar + breadcrumb bar
        let classicLines = Int(floor(classicCodeHeight / lineHeight))

        // 3. Compact layout (no top header, no breadcrumb row, single bottom status bar)
        manager.windowLayoutStyle = .compact
        pumpLayout()
        try saveShot("03-compact-1200x760")
        let compactSplitFrame = rootVC.mainSplitController.view.frame
        let compactEditorFrame = rootVC.mainSplitController.rightSplitController.editorWrapper.view.frame
        let compactCodeHeight = compactEditorFrame.height - 32 // compact tab bar only
        let compactLines = Int(floor(compactCodeHeight / lineHeight))

        XCTAssertEqual(compactSplitFrame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(compactSplitFrame.maxX, rootVC.view.bounds.width, accuracy: 0.5)
        XCTAssertEqual(compactSplitFrame.height, rootVC.view.bounds.height - 26, accuracy: 0.5)
        XCTAssertGreaterThan(compactCodeHeight, floatingCodeHeight + 40, "Compact must reclaim top header + breadcrumb height over Floating Islands")
        XCTAssertGreaterThan(compactCodeHeight, classicCodeHeight + 40, "Compact must reclaim top header + breadcrumb height over Classic")
        XCTAssertGreaterThan(compactLines, floatingLines)
        XCTAssertGreaterThan(compactLines, classicLines)

        print("BATCH4_LINE_COMPARISON: windowContent=\(rootVC.view.bounds.size) lineHeight=\(lineHeight) floatingCodeH=\(floatingCodeHeight)(\(floatingLines) lines) classicCodeH=\(classicCodeHeight)(\(classicLines) lines) compactCodeH=\(compactCodeHeight)(\(compactLines) lines)")

        // 4. Dock bottom -> right -> maximize -> restore -> bottom
        ws.isTerminalVisible = true
        pumpLayout(0.3)
        try saveShot("04-compact-panel-bottom")
        let innerSplit = rootVC.mainSplitController.rightSplitController.splitContainer!
        XCTAssertEqual(innerSplit.axis, .vertical)
        innerSplit.secondPreferredThickness = 230
        pumpLayout()
        let savedBottomH = rootVC.mainSplitController.rightSplitController.currentBottomHeight

        ws.setToolPanelDockPosition(.right)
        pumpLayout()
        try saveShot("05-compact-panel-right")
        XCTAssertEqual(innerSplit.axis, .horizontal)
        innerSplit.secondPreferredThickness = 370
        pumpLayout()
        let savedRightW = rootVC.mainSplitController.rightSplitController.currentRightWidth

        ws.setToolPanelMaximized(true)
        pumpLayout()
        try saveShot("06-compact-panel-maximized")
        XCTAssertTrue(innerSplit.isSecondMaximized)
        XCTAssertTrue(innerSplit.firstView.isHidden)
        XCTAssertEqual(innerSplit.secondView.frame.width, innerSplit.bounds.width, accuracy: 0.5)
        XCTAssertEqual(innerSplit.secondView.frame.height, innerSplit.bounds.height, accuracy: 0.5)

        ws.setToolPanelMaximized(false)
        pumpLayout()
        XCTAssertFalse(innerSplit.isSecondMaximized)
        XCTAssertFalse(innerSplit.firstView.isHidden)
        XCTAssertEqual(innerSplit.axis, .horizontal)
        XCTAssertEqual(rootVC.mainSplitController.rightSplitController.currentRightWidth ?? 0, savedRightW ?? 0, accuracy: 0.5)

        ws.setToolPanelDockPosition(.bottom)
        pumpLayout()
        XCTAssertEqual(innerSplit.axis, .vertical)
        XCTAssertEqual(rootVC.mainSplitController.rightSplitController.currentBottomHeight ?? 0, savedBottomH ?? 0, accuracy: 0.5)

        // Check sidebar collapsed & narrow window overflow
        ws.isTerminalVisible = false
        ws.isSidebarVisible = false
        pumpLayout()
        try saveShot("07-compact-sidebar-collapsed")

        window.setContentSize(NSSize(width: 860, height: 560))
        pumpLayout()
        try saveShot("08-compact-narrow-860x560")

        // Check fullscreen flag removes traffic light spacer cleanly
        ws.isWindowFullScreen = true
        pumpLayout()
        try saveShot("09-compact-fullscreen-collapsed")
        ws.isWindowFullScreen = false

        // 5. Switching back to classic settles dock to bottom & clears maximize
        ws.isSidebarVisible = true
        ws.isTerminalVisible = true
        ws.setToolPanelDockPosition(.right)
        ws.setToolPanelMaximized(true)
        pumpLayout()
        manager.windowLayoutStyle = .classic
        pumpLayout()
        XCTAssertEqual(innerSplit.axis, .vertical)
        XCTAssertFalse(ws.isToolPanelMaximized)
        XCTAssertFalse(innerSplit.isSecondMaximized)
    }

    @MainActor
    func testTerminalRelocationPreservesPIDCwdHistoryScrollSearchAndSplit() async throws {
        let manager = ThemeManager.shared
        let originalStyle = manager.windowLayoutStyle
        let tempSuite = "sf.batch4.term.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: tempSuite))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-b4-term-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let codeFile = tempDir.appendingPathComponent("main.swift")
        try "print(\"hello\")\n".write(to: codeFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.openFile(url: codeFile)
        ws.isSidebarVisible = true
        ws.isTerminalVisible = true
        let rootVC = RootIDEViewController(workspace: ws)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = rootVC
        _ = rootVC.view
        rootVC.view.layoutSubtreeIfNeeded()
        let termManager = rootVC.mainSplitController.rightSplitController.terminalManager

        defer {
            rootVC.shutdownObservers()
            rootVC.mainSplitController.shutdownTerminal()
            ws.teardownResources()
            manager.windowLayoutStyle = originalStyle
            defaults.removePersistentDomain(forName: tempSuite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        manager.windowLayoutStyle = .compact
        try await Task.sleep(for: .milliseconds(100))

        let session = try XCTUnwrap(termManager.activeTab)
        session.startIfNeeded(cols: 90, rows: 24)
        session.sendCommand("seq 1 40 && echo BATCH4_KEEP_ALIVE_MARKER && pwd")

        // Wait briefly for the real shell to execute and produce output + scrollback
        var foundMarker = false
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(50))
            if session.emulator.plainScreenText().contains("BATCH4_KEEP_ALIVE_MARKER"),
               session.emulator.scrollback.count >= 5 {
                foundMarker = true
                break
            }
        }
        XCTAssertTrue(foundMarker, "Temporary shell should emit marker and scrollback before relocation (scrollback=\(session.emulator.scrollback.count))")

        let originalPID = session.childPID
        let originalCwd = session.currentDirectory.standardized.path
        XCTAssertGreaterThan(originalPID, 0)

        // Seed search (non-scrolling match query), scroll offset, and secondary split state
        session.searchQuery = "BATCH4_KEEP_ALIVE_MARKER"
        session.scrollOffsetRows = 3
        termManager.splitTerminal(axis: .horizontal, fallbackDirectory: tempDir)
        let originalSecondary = termManager.secondarySession
        XCTAssertNotNil(originalSecondary)

        // Guard: creating a tab while relocating must NOT spawn a replacement shell
        let tabCountBefore = termManager.tabs.count
        termManager.isRelocating = true
        let blocked = termManager.createTab(in: tempDir)
        XCTAssertTrue(blocked === session)
        XCTAssertEqual(termManager.tabs.count, tabCountBefore)
        termManager.isRelocating = false

        // Move terminal into editor tab bar
        ws.moveTerminalToEditorTab()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertTrue(ws.isTerminalHostedInEditor)
        let termEditorTab = try XCTUnwrap(ws.openTabs.first(where: \.isTerminalToolTab))
        XCTAssertFalse(termEditorTab.isDirty)
        XCTAssertFalse(ws.canReplacePreviewTab(termEditorTab, for: .primary))
        XCTAssertNil(ws.historyTab)
        ws.showFileHistory(for: termEditorTab)
        XCTAssertNil(ws.historyTab, "Terminal tool tab must never open file history")

        // Verify exact same shell session, PID, cwd, scrollback, search, scroll offset, and split!
        XCTAssertTrue(termManager.activeTab === session)
        XCTAssertEqual(session.childPID, originalPID)
        XCTAssertTrue(session.isAlive)
        XCTAssertEqual(session.currentDirectory.standardized.path, originalCwd)
        XCTAssertTrue(session.emulator.plainScreenText().contains("BATCH4_KEEP_ALIVE_MARKER"))
        XCTAssertEqual(session.searchQuery, "BATCH4_KEEP_ALIVE_MARKER")
        XCTAssertEqual(session.scrollOffsetRows, 3)
        XCTAssertEqual(termManager.splitAxis, .horizontal)
        XCTAssertTrue(termManager.secondarySession === originalSecondary)

        // Also verify openSearch state survives relocation without losing matches
        session.openSearch()
        XCTAssertTrue(session.isSearchVisible)
        let matchCountBeforeReturn = session.searchMatches.count
        XCTAssertGreaterThan(matchCountBeforeReturn, 0)

        // Closing the terminal editor tab must relocate back to panel WITHOUT terminating shell or adding to closedFiles
        let closeResult = ws.closeTab(id: termEditorTab.id)
        XCTAssertEqual(closeResult, .closed)
        XCTAssertFalse(ws.isTerminalHostedInEditor)
        XCTAssertNil(ws.terminalEditorTabID)
        XCTAssertTrue(ws.isTerminalVisible)
        XCTAssertEqual(ws.bottomPanelTab, .terminal)
        XCTAssertEqual(session.childPID, originalPID)
        XCTAssertTrue(session.isAlive)
        XCTAssertTrue(session.isSearchVisible)
        XCTAssertEqual(session.searchMatches.count, matchCountBeforeReturn)
        XCTAssertTrue(ws.closedFiles[tempDir.standardized.path]?.isEmpty ?? true)

        // Move back to editor, then switch layout to Floating Islands -> must safely return terminal to panel
        ws.moveTerminalToEditorTab()
        XCTAssertTrue(ws.isTerminalHostedInEditor)
        manager.windowLayoutStyle = .floatingIslands
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(ws.isTerminalHostedInEditor)
        XCTAssertNil(ws.terminalEditorTabID)
        XCTAssertEqual(session.childPID, originalPID)
        XCTAssertTrue(session.isAlive)
        XCTAssertTrue(session.emulator.plainScreenText().contains("BATCH4_KEEP_ALIVE_MARKER"))
        XCTAssertEqual(ws.effectiveToolPanelDockPosition, .bottom)
    }
}
