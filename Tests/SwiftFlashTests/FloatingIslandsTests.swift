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

    func testFloatingLayoutMetricsBoundaries() {
        let normal = FloatingLayoutMetrics.resolve(for: CGSize(width: 1040, height: 640), isFullScreen: false)
        XCTAssertFalse(normal.isCompact)
        XCTAssertEqual(normal.outerPadding, 10)
        XCTAssertEqual(normal.islandSpacing, 10)
        XCTAssertEqual(normal.headerHeight, 42)
        XCTAssertEqual(normal.cornerRadius, 14)

        let narrowWidth = FloatingLayoutMetrics.resolve(for: CGSize(width: 1039, height: 700), isFullScreen: false)
        XCTAssertTrue(narrowWidth.isCompact)
        XCTAssertEqual(narrowWidth.outerPadding, 6)
        XCTAssertEqual(narrowWidth.islandSpacing, 6)
        XCTAssertEqual(narrowWidth.headerHeight, 38)
        XCTAssertEqual(narrowWidth.cornerRadius, 11)

        let shortHeight = FloatingLayoutMetrics.resolve(for: CGSize(width: 1360, height: 639), isFullScreen: false)
        XCTAssertTrue(shortHeight.isCompact)
        XCTAssertLessThan(shortHeight.outerPadding, normal.outerPadding)

        let fullScreen = FloatingLayoutMetrics.resolve(for: CGSize(width: 1728, height: 1117), isFullScreen: true)
        XCTAssertTrue(fullScreen.isCompact)
        XCTAssertEqual(fullScreen.islandSpacing, 6)
        XCTAssertEqual(fullScreen.cornerRadius, 11)
    }

    @MainActor
    func testFloatingAwareSplitViewDividerBehavior() {
        let split = FloatingAwareSplitView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        XCTAssertFalse(split.isFloatingMode)
        XCTAssertEqual(split.dividerThickness, 1)

        split.floatingSpacing = 10
        split.isFloatingMode = true
        XCTAssertEqual(split.dividerThickness, 10)
        XCTAssertEqual(split.dividerColor, .clear)

        split.floatingSpacing = 6
        XCTAssertEqual(split.dividerThickness, 6)

        split.isFloatingMode = false
        XCTAssertEqual(split.dividerThickness, 1)
    }

    @MainActor
    func testIslandHostContainerViewAppliesAndClearsStyle() {
        let child = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let container = IslandHostContainerView(kind: .editor, childView: child)
        container.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        container.layoutSubtreeIfNeeded()

        container.applyStyle(isFloating: true, cornerRadius: 14)
        XCTAssertEqual(container.clipView.layer?.cornerRadius, 14)
        XCTAssertEqual(container.clipView.layer?.masksToBounds, true)
        XCTAssertEqual(container.layer?.masksToBounds, false)
        XCTAssertEqual(container.layer?.shadowOpacity, 1.0)
        XCTAssertNotNil(container.layer?.shadowPath)

        container.applyStyle(isFloating: false, cornerRadius: 14)
        XCTAssertEqual(container.clipView.layer?.cornerRadius, 0)
        XCTAssertEqual(container.layer?.shadowOpacity, 0)
        XCTAssertNil(container.layer?.shadowPath)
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
    func testRootIDEViewControllerLayoutSwitchingFrames() {
        let manager = ThemeManager.shared
        let defaults = UserDefaults.standard
        let originalStyle = manager.windowLayoutStyle
        let originalRaw = defaults.object(forKey: "swiftflash.windowLayoutStyle")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-layout-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let ws = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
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

        manager.windowLayoutStyle = .classic
        rootVC.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let classicSplit = rootVC.mainSplitController.view.frame
        XCTAssertEqual(classicSplit.minX, 0, accuracy: 0.5)
        XCTAssertEqual(classicSplit.maxX, 1320, accuracy: 0.5)
        XCTAssertEqual(classicSplit.height, 840 - 38 - 26, accuracy: 0.5)

        manager.windowLayoutStyle = .floatingIslands
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let floatingSplit = rootVC.mainSplitController.view.frame
        XCTAssertEqual(floatingSplit.minX, 10, accuracy: 0.5, "floating split left margin should be 10")
        XCTAssertEqual(floatingSplit.maxX, 1310, accuracy: 0.5, "floating split right margin should be 10")
        XCTAssertEqual(floatingSplit.minY, 10, accuracy: 0.5, "floating split bottom margin should be 10")
        XCTAssertEqual(floatingSplit.maxY, 840 - 42 - 4, accuracy: 0.5, "floating split top should sit below 42pt header + 4pt gap")

        window.setContentSize(NSSize(width: 900, height: 560))
        rootVC.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        rootVC.view.layoutSubtreeIfNeeded()
        let compactSplit = rootVC.mainSplitController.view.frame
        XCTAssertEqual(compactSplit.minX, 6, accuracy: 0.5, "compact split left margin should be 6")
        XCTAssertEqual(compactSplit.maxX, 894, accuracy: 0.5, "compact split right margin should be 6")
        XCTAssertEqual(compactSplit.minY, 6, accuracy: 0.5, "compact split bottom margin should be 6")
        XCTAssertEqual(compactSplit.maxY, 560 - 38 - 3, accuracy: 0.5, "compact split top should sit below 38pt header + 3pt gap")
    }
}
