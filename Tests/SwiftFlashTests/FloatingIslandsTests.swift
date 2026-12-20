import AppKit
import XCTest
@testable import SwiftFlash

final class FloatingIslandsTests: XCTestCase {
    @MainActor
    func testWindowLayoutStylePersistenceRoundTrip() {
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

        manager.windowLayoutStyle = .floatingIslands
        XCTAssertEqual(defaults.string(forKey: "swiftflash.windowLayoutStyle"), WindowLayoutStyle.floatingIslands.rawValue)

        manager.windowLayoutStyle = .classic
        XCTAssertEqual(defaults.string(forKey: "swiftflash.windowLayoutStyle"), WindowLayoutStyle.classic.rawValue)
    }

    func testWindowLayoutStyleDefaultsToFloatingIslands() {
        XCTAssertEqual(WindowLayoutStyle.defaultStyle, .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: nil), .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "unknown"), .floatingIslands)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "classic"), .classic)
        XCTAssertEqual(WindowLayoutStyle.resolve(rawValue: "floatingIslands"), .floatingIslands)
    }

    func testFloatingLayoutMetricsBoundaries() {
        let normal = FloatingLayoutMetrics.resolve(for: CGSize(width: 1040, height: 640), isFullScreen: false)
        XCTAssertFalse(normal.isCompact)
        XCTAssertFalse(normal.isFullScreen)
        XCTAssertEqual(normal.outerPadding, 10)
        XCTAssertEqual(normal.islandSpacing, 10)
        XCTAssertEqual(normal.headerHeight, 40)
        XCTAssertEqual(normal.cornerRadius, 14)
        XCTAssertEqual(normal.headerControlsOffsetY, 0)

        let narrowWidth = FloatingLayoutMetrics.resolve(for: CGSize(width: 1039, height: 700), isFullScreen: false)
        XCTAssertTrue(narrowWidth.isCompact)
        XCTAssertFalse(narrowWidth.isFullScreen)
        XCTAssertEqual(narrowWidth.outerPadding, 6)
        XCTAssertEqual(narrowWidth.islandSpacing, 6)
        XCTAssertEqual(narrowWidth.headerHeight, 36)
        XCTAssertEqual(narrowWidth.cornerRadius, 11)
        XCTAssertEqual(narrowWidth.headerControlsOffsetY, 0)

        let shortHeight = FloatingLayoutMetrics.resolve(for: CGSize(width: 1360, height: 639), isFullScreen: false)
        XCTAssertTrue(shortHeight.isCompact)
        XCTAssertLessThan(shortHeight.outerPadding, normal.outerPadding)

        let fullScreen = FloatingLayoutMetrics.resolve(for: CGSize(width: 1728, height: 1117), isFullScreen: true)
        XCTAssertTrue(fullScreen.isCompact)
        XCTAssertTrue(fullScreen.isFullScreen)
        XCTAssertEqual(fullScreen.islandSpacing, 6)
        XCTAssertEqual(fullScreen.cornerRadius, 11)
        XCTAssertEqual(fullScreen.headerControlsOffsetY, 0)
    }

    @MainActor
    func testIslandSplitContainerViewDividerAndCollapseBehavior() {
        let left = NSView()
        let right = NSView()
        let split = IslandSplitContainerView(axis: .horizontal, firstView: left, secondView: right)
        split.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        split.firstPreferredThickness = 244
        split.layoutSubtreeIfNeeded()

        XCTAssertFalse(split.isFloatingMode)
        XCTAssertEqual(split.dividerThickness, 1)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 1, accuracy: 0.5)
        XCTAssertEqual(split.layer?.masksToBounds, false)

        split.floatingSpacing = 10
        split.isFloatingMode = true
        XCTAssertEqual(split.dividerThickness, 10)
        XCTAssertEqual(split.dividerColor, .clear)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 10, accuracy: 0.5)

        split.floatingSpacing = 6
        XCTAssertEqual(split.dividerThickness, 6)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 6, accuracy: 0.5)

        split.isFirstCollapsed = true
        XCTAssertTrue(left.isHidden)
        XCTAssertEqual(right.frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(right.frame.width, 1000, accuracy: 0.5)

        split.isFirstCollapsed = false
        XCTAssertFalse(left.isHidden)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 6, accuracy: 0.5)

        split.isFloatingMode = false
        XCTAssertEqual(split.dividerThickness, 1)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 1, accuracy: 0.5)
    }

    @MainActor
    func testIslandDividerTrackingAreaAndBidirectionalHitTest() {
        let left = NSView()
        let right = NSView()
        let split = IslandSplitContainerView(axis: .horizontal, firstView: left, secondView: right)
        split.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        split.firstPreferredThickness = 244

        // Classic 1pt mode: symmetric extended hit zone & cursor tracking options on both edges.
        split.isFloatingMode = false
        split.layoutSubtreeIfNeeded()
        let classicDivider = split.dividerView
        let classicArea = classicDivider.trackingAreas.first
        XCTAssertNotNil(classicArea)
        if let options = classicArea?.options {
            XCTAssertTrue(options.contains(.cursorUpdate))
            XCTAssertTrue(options.contains(.mouseEnteredAndExited))
            XCTAssertTrue(options.contains(.mouseMoved))
            XCTAssertTrue(options.contains(.activeInKeyWindow))
        }
        XCTAssertTrue(split.hitTest(NSPoint(x: classicDivider.frame.minX - 2, y: 300)) === classicDivider)
        XCTAssertTrue(split.hitTest(NSPoint(x: classicDivider.frame.maxX + 2, y: 300)) === classicDivider)

        // Floating mode: covers full island gap plus 1pt on both sides.
        split.floatingSpacing = 10
        split.isFloatingMode = true
        split.layoutSubtreeIfNeeded()
        let floatingArea = classicDivider.trackingAreas.first
        XCTAssertNotNil(floatingArea)
        if let options = floatingArea?.options {
            XCTAssertTrue(options.contains(.cursorUpdate))
            XCTAssertTrue(options.contains(.mouseEnteredAndExited))
            XCTAssertTrue(options.contains(.mouseMoved))
        }
        XCTAssertTrue(split.hitTest(NSPoint(x: classicDivider.frame.minX - 0.5, y: 300)) === classicDivider)
        XCTAssertTrue(split.hitTest(NSPoint(x: classicDivider.frame.maxX + 0.5, y: 300)) === classicDivider)
    }

    @MainActor
    func testIslandHostContainerViewAppliesAndClearsStyle() {
        let child = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let container = IslandHostContainerView(kind: .editor, childView: child)
        container.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        container.layoutSubtreeIfNeeded()

        container.applyStyle(isFloating: true, cornerRadius: 14)
        XCTAssertEqual(container.layer?.cornerRadius, 14)
        XCTAssertEqual(container.layer?.cornerCurve, .continuous)
        XCTAssertEqual(container.layer?.masksToBounds, false)
        XCTAssertEqual(container.layer?.shadowOpacity, 1.0)
        XCTAssertGreaterThan(container.layer?.backgroundColor?.alpha ?? 0, 0.89)
        XCTAssertEqual(container.clipView.layer?.cornerRadius, 14)
        XCTAssertEqual(container.clipView.layer?.cornerCurve, .continuous)
        XCTAssertEqual(container.clipView.layer?.masksToBounds, true)

        container.applyStyle(isFloating: false, cornerRadius: 14)
        XCTAssertEqual(container.layer?.cornerRadius, 0)
        XCTAssertEqual(container.layer?.shadowOpacity, 0)
        XCTAssertEqual(container.layer?.backgroundColor?.alpha ?? 1, 0, accuracy: 0.001)
        XCTAssertEqual(container.clipView.layer?.cornerRadius, 0)
    }

    @MainActor
    func testIslandGlassPaletteKeepsHighEditorReadability() {
        let manager = ThemeManager.shared
        let originalTheme = manager.currentThemeID
        let originalPlugin = manager.activeThemePluginID
        defer {
            manager.activeThemePluginID = originalPlugin
            manager.currentThemeID = originalTheme
        }

        manager.selectBuiltInTheme(.zedOneDark)
        XCTAssertGreaterThanOrEqual(IslandGlassPalette.surfaceColor(for: .editor).alphaComponent, 0.90)
        XCTAssertLessThan(IslandGlassPalette.surfaceColor(for: .sidebar).alphaComponent, IslandGlassPalette.surfaceColor(for: .editor).alphaComponent)

        manager.selectBuiltInTheme(.zedOneLight)
        XCTAssertGreaterThanOrEqual(IslandGlassPalette.surfaceColor(for: .editor).alphaComponent, 0.90)
        XCTAssertLessThan(IslandGlassPalette.surfaceColor(for: .sidebar).alphaComponent, IslandGlassPalette.surfaceColor(for: .editor).alphaComponent)
    }

    @MainActor
    func testFloatingLocalizationKeysExistInBothLanguages() {
        let requiredKeys = [
            "settings.section.layout",
            "settings.layout.classic",
            "settings.layout.classicDesc",
            "settings.layout.floatingIslands",
            "settings.layout.floatingIslandsDesc",
            "floating.aiCommit",
            "floating.aiCommitHelp",
            "floating.terminal",
            "floating.lspReady",
            "floating.filesCountFormat",
            "floating.editorMetaHelp",
            "floating.aheadBehindHelp",
            "sidebar.tab.files",
            "sidebar.tab.git",
            "sidebar.tab.search"
        ]
        for key in requiredKeys {
            XCTAssertNotNil(LocalizationManager.defaultEnglishStrings[key], "Missing EN key: \(key)")
            XCTAssertNotNil(LocalizationManager.fallbackSimplifiedChineseStrings[key], "Missing ZH key: \(key)")
        }
    }

    @MainActor
    func testRootIDEViewControllerLayoutSwitchingFramesAndRealIslandGaps() {
        let manager = ThemeManager.shared
        let defaults = UserDefaults.standard
        let originalStyle = manager.windowLayoutStyle
        let originalRaw = defaults.object(forKey: "swiftflash.windowLayoutStyle")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-layout-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.isSidebarVisible = true
        ws.isTerminalVisible = true
        let rootVC = RootIDEViewController(workspace: ws)
        defer {
            rootVC.shutdownObservers()
            rootVC.mainSplitController.shutdownTerminal()
            ws.teardownResources()
            manager.windowLayoutStyle = originalStyle
            if let originalRaw {
                defaults.set(originalRaw, forKey: "swiftflash.windowLayoutStyle")
            } else {
                defaults.removeObject(forKey: "swiftflash.windowLayoutStyle")
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 840),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = rootVC

        let originalTerminalTab = rootVC.mainSplitController.rightSplitController.terminalManager.activeTab

        manager.windowLayoutStyle = .classic
        rootVC.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let classicContent = rootVC.view.bounds.size
        let classicSplit = rootVC.mainSplitController.view.frame
        let outerSplit = rootVC.mainSplitController.splitContainer!
        let innerSplit = rootVC.mainSplitController.rightSplitController.splitContainer!
        XCTAssertEqual(classicSplit.minX, 0, accuracy: 0.5)
        XCTAssertEqual(classicSplit.maxX, classicContent.width, accuracy: 0.5)
        XCTAssertEqual(classicSplit.height, classicContent.height - 38 - 26, accuracy: 0.5)
        XCTAssertEqual(outerSplit.secondView.frame.minX - outerSplit.firstView.frame.maxX, 1, accuracy: 0.5)
        XCTAssertEqual(innerSplit.firstView.frame.minY - innerSplit.secondView.frame.maxY, 1, accuracy: 0.5)

        manager.windowLayoutStyle = .floatingIslands
        window.setContentSize(NSSize(width: 1080, height: 700))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let normalContent = rootVC.view.bounds.size
        let floatingSplit = rootVC.mainSplitController.view.frame
        XCTAssertEqual(floatingSplit.minX, 10, accuracy: 0.5, "floating split left margin should be 10")
        XCTAssertEqual(floatingSplit.maxX, normalContent.width - 10, accuracy: 0.5, "floating split right margin should be 10")
        XCTAssertEqual(floatingSplit.minY, 10, accuracy: 0.5, "floating split bottom margin should be 10")
        XCTAssertEqual(floatingSplit.maxY, normalContent.height - 40, accuracy: 0.5, "floating split top should sit below 40pt header")
        XCTAssertEqual(outerSplit.secondView.frame.minX - outerSplit.firstView.frame.maxX, 10, accuracy: 0.5, "sidebar-to-editor gap must be 10pt")
        XCTAssertEqual(innerSplit.firstView.frame.minY - innerSplit.secondView.frame.maxY, 10, accuracy: 0.5, "editor-to-terminal gap must be 10pt")
        XCTAssertEqual(outerSplit.layer?.masksToBounds, false, "outer split must not clip island shadows")
        XCTAssertEqual(innerSplit.layer?.masksToBounds, false, "inner split must not clip island shadows")

        // Verify live terminal session instance survives layout switching
        XCTAssertTrue(rootVC.mainSplitController.rightSplitController.terminalManager.activeTab === originalTerminalTab)

        // Verify ensureSidebarVisible(mode: .git) never collapses an already-open Git sidebar
        ws.ensureGitPanelVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(ws.isSidebarVisible)
        XCTAssertEqual(ws.sidebarMode, .git)
        ws.ensureGitPanelVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(ws.isSidebarVisible, "ensureGitPanelVisible must keep an already-open Git sidebar visible")
        ws.onSelectSidebarModeAction?(.git)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(ws.isSidebarVisible, "selectOrToggleSidebar should still collapse when toggled")
        ws.ensureGitPanelVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(ws.isSidebarVisible)

        window.setContentSize(NSSize(width: 900, height: 560))
        rootVC.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let compactSplit = rootVC.mainSplitController.view.frame
        XCTAssertEqual(compactSplit.minX, 6, accuracy: 0.5, "compact split left margin should be 6")
        XCTAssertEqual(compactSplit.maxX, 894, accuracy: 0.5, "compact split right margin should be 6")
        XCTAssertEqual(compactSplit.minY, 6, accuracy: 0.5, "compact split bottom margin should be 6")
        XCTAssertEqual(compactSplit.maxY, 560 - 36, accuracy: 0.5, "compact split top should sit below 36pt header")
        XCTAssertEqual(outerSplit.secondView.frame.minX - outerSplit.firstView.frame.maxX, 6, accuracy: 0.5, "compact sidebar-to-editor gap must be 6pt")
        XCTAssertEqual(innerSplit.firstView.frame.minY - innerSplit.secondView.frame.maxY, 6, accuracy: 0.5, "compact editor-to-terminal gap must be 6pt")

        // Verify divider layer colors and clipping flags across floating vs classic transitions
        XCTAssertEqual(outerSplit.dividerView.layer?.masksToBounds, true)
        XCTAssertEqual(outerSplit.dividerView.layer?.backgroundColor?.alpha ?? 1, 0, accuracy: 0.001)
        manager.windowLayoutStyle = .classic
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(outerSplit.dividerView.layer?.backgroundColor?.alpha ?? 0, 0.9)

        // Verify classic mode renders header/sidebar/editor rather than a blank divider fill
        if let size = rootVC.view.bounds.size as CGSize?, size.width > 100, size.height > 100,
           let cs = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            rootVC.view.layer?.render(in: ctx)
            if let cg = ctx.makeImage() {
                let rep = NSBitmapImageRep(cgImage: cg)
                // Compare top header area vs sidebar vs editor — they must not all be a single flat border fill
                let headerCol = rep.colorAt(x: Int(size.width / 2), y: 18)?.usingColorSpace(.sRGB)
                let sidebarCol = rep.colorAt(x: 40, y: Int(size.height / 2))?.usingColorSpace(.sRGB)
                let editorCol = rep.colorAt(x: Int(size.width - 80), y: Int(size.height / 2))?.usingColorSpace(.sRGB)
                XCTAssertNotNil(headerCol)
                XCTAssertNotNil(sidebarCol)
                XCTAssertNotNil(editorCol)
                if let h = headerCol, let s = sidebarCol, let e = editorCol {
                    let maxDiff = max(
                        abs(h.redComponent - e.redComponent) + abs(h.greenComponent - e.greenComponent) + abs(h.blueComponent - e.blueComponent),
                        abs(s.redComponent - e.redComponent) + abs(s.greenComponent - e.greenComponent) + abs(s.blueComponent - e.blueComponent)
                    )
                    XCTAssertGreaterThan(maxDiff, 0.01, "Classic mode must render distinct chrome/sidebar/editor surfaces")
                }
            }
        }
    }

    @MainActor
    func testFloatingEditorAndTerminalDoNotPunchTransparentHoles() throws {
        let manager = ThemeManager.shared
        let origStyle = manager.windowLayoutStyle
        let origMode = manager.appearanceMode
        let origTheme = manager.currentThemeID
        let origPlugin = manager.activeThemePluginID
        manager.selectBuiltInTheme(.zedOneDark)
        manager.setAppearanceMode(.dark, systemIsDark: true)
        manager.windowLayoutStyle = .floatingIslands
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-hole-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let swiftFile = tempDir.appendingPathComponent("Sample.swift")
        try "import SwiftUI\nstruct Sample {}\n".write(to: swiftFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: .standard, restoreLastProjectIfNil: false)
        ws.openFile(url: swiftFile)
        ws.isSidebarVisible = true
        ws.isTerminalVisible = true
        let rootVC = RootIDEViewController(workspace: ws)
        defer {
            rootVC.shutdownObservers()
            rootVC.mainSplitController.shutdownTerminal()
            ws.teardownResources()
            manager.appearanceMode = origMode
            manager.windowLayoutStyle = origStyle
            manager.activeThemePluginID = origPlugin
            manager.currentThemeID = origTheme
            try? FileManager.default.removeItem(at: tempDir)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.contentViewController = rootVC

        manager.selectBuiltInTheme(.zedOneDark)
        manager.windowLayoutStyle = .floatingIslands
        rootVC.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        rootVC.view.layoutSubtreeIfNeeded()

        let vev = rootVC.view.subviews.first { $0 is NSVisualEffectView }
        vev?.isHidden = true
        defer { vev?.isHidden = false }

        let size = rootVC.view.bounds.size
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return XCTFail("Failed to allocate bitmap context")
        }
        // Bright red sentinel backdrop reveals any transparent punch-through hole immediately.
        ctx.setFillColor(NSColor(red: 1, green: 0, blue: 0, alpha: 1).cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        rootVC.view.layer?.render(in: ctx)
        guard let cg = ctx.makeImage() else { return XCTFail("Missing rendered image") }
        let rep = NSBitmapImageRep(cgImage: cg)

        let editorView = rootVC.mainSplitController.rightSplitController.editorWrapper.view
        let termView = rootVC.mainSplitController.rightSplitController.terminalWrapper.view
        let editorRect = rootVC.view.convert(editorView.bounds, from: editorView)
        let termRect = rootVC.view.convert(termView.bounds, from: termView)
        let sampleX = Int(termRect.midX)
        let editorBodyY = Int(size.height - editorRect.midY)
        let termHeaderY = Int(size.height - (termRect.maxY - 16))
        let termBodyY = Int(size.height - (termRect.minY + 60))

        let editorBody = try XCTUnwrap(rep.colorAt(x: sampleX, y: editorBodyY)?.usingColorSpace(.sRGB))
        let termHeader = try XCTUnwrap(rep.colorAt(x: sampleX, y: termHeaderY)?.usingColorSpace(.sRGB))
        let termBody = try XCTUnwrap(rep.colorAt(x: sampleX, y: termBodyY)?.usingColorSpace(.sRGB))

        XCTAssertLessThan(editorBody.redComponent, 0.35, "Editor body \(editorBody) at (\(sampleX),\(editorBodyY)) must stay covered by dark glass surface (size=\(size), editorRect=\(editorRect))")
        XCTAssertLessThan(termHeader.redComponent, 0.35, "Terminal header \(termHeader) at (\(sampleX),\(termHeaderY)) must stay visible (size=\(size), termRect=\(termRect))")
        XCTAssertLessThan(termBody.redComponent, 0.35, "Terminal body \(termBody) at (\(sampleX),\(termBodyY)) must stay covered by dark glass surface (size=\(size), termRect=\(termRect))")
    }

    @MainActor
    func testTriggerAICommitDraftFromHeaderOpensGitPanelInRepo() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-ai-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let file = tempDir.appendingPathComponent("note.txt")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        _ = GitService.runGit(["init", "-b", "main"], in: tempDir)
        _ = GitService.runGit(["config", "user.email", "t@t.com"], in: tempDir)
        _ = GitService.runGit(["config", "user.name", "T"], in: tempDir)
        _ = GitService.runGit(["add", "."], in: tempDir)
        _ = GitService.runGit(["commit", "-m", "init"], in: tempDir)
        try "hello world\n".write(to: file, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: tempDir, userDefaults: .standard, restoreLastProjectIfNil: false)
        ws.isSidebarVisible = false
        ws.sidebarMode = .explorer
        ws.gitChanges = []
        ws.gitDraft.commitMessage = ""
        defer {
            ws.teardownResources()
            try? FileManager.default.removeItem(at: tempDir)
        }

        if CommitMessageSettingsStore.shared.resolvedConfig() == nil {
            ws.triggerAICommitDraftFromHeader()
            XCTAssertTrue(ws.isSidebarVisible)
            XCTAssertEqual(ws.sidebarMode, .git)
            XCTAssertEqual(ws.gitPanelTab, .changes)
            for _ in 0..<25 {
                try await Task.sleep(for: .milliseconds(50))
                if !ws.gitDraft.commitMessage.isEmpty {
                    break
                }
            }
            XCTAssertFalse(ws.gitChanges.isEmpty, "Should have refreshed git changes asynchronously")
            XCTAssertFalse(ws.gitDraft.commitMessage.isEmpty, "Deferred draft generation should populate fallback draft once git changes arrive")
        } else {
            let exp = expectation(description: "git metadata refresh completion")
            ws.refreshGitMetadata(includeDetails: true) {
                exp.fulfill()
            }
            await fulfillment(of: [exp], timeout: 5.0)
            XCTAssertFalse(ws.gitChanges.isEmpty, "Should have refreshed git changes asynchronously")
        }
    }
}
