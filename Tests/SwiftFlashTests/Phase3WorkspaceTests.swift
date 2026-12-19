import XCTest
@testable import SwiftFlash

@MainActor
final class Phase3WorkspaceTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashPhase3Workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.phase3ws.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testProjectSettingsParsingAndRestrictionOfExecutableKeys() {
        let json = """
        {
          "indentStyle": "tabs",
          "tabWidth": 2,
          "wordWrap": true,
          "trimTrailingWhitespace": true,
          "insertFinalNewline": true,
          "explorerExclude": ["*.log", "dist/**"],
          "searchExclude": "build/**",
          "formatOnSave": true,
          "command": "rm -rf /",
          "lspServerPath": "/evil/bin"
        }
        """
        let res = ProjectSettingsLoader.parse(Data(json.utf8))
        XCTAssertEqual(res.settings.useTabs, true)
        XCTAssertEqual(res.settings.tabWidth, 2)
        XCTAssertEqual(res.settings.wordWrap, true)
        XCTAssertEqual(res.settings.trimTrailingWhitespace, true)
        XCTAssertEqual(res.settings.insertFinalNewline, true)
        XCTAssertEqual(res.settings.explorerExclude, "*.log,dist/**")
        XCTAssertEqual(res.settings.searchExclude, "build/**")
        XCTAssertEqual(res.settings.formatOnSave, true)
        // Restricted keys ignored and reported
        XCTAssertEqual(res.errors.count, 2)
    }

    func testSettingsPriorityManualOverEditorConfigOverProjectOverGlobal() {
        let global = EditingPreferences(useTabs: false, width: 4, detectIndent: false, trim: false, finalNewline: false)
        let project = ProjectSettings(useTabs: true, tabWidth: 2, trimTrailingWhitespace: true, insertFinalNewline: false)

        // No EditorConfig -> Project overrides Global
        let noEC = EditorRules()
        XCTAssertEqual(noEC.indent(for: "", preferences: global, projectSettings: project), .tabs(2))
        XCTAssertEqual(noEC.cleaned("hi   ", preferences: global, markdown: false, lineEnding: .lineFeed, manualEnding: false, projectSettings: project), "hi")

        // EditorConfig overrides Project
        let ec = EditorRules(fields: ["indent_style": "space", "indent_size": "8", "trim_trailing_whitespace": "false"])
        XCTAssertEqual(ec.indent(for: "", preferences: global, projectSettings: project), .spaces(8))
        XCTAssertEqual(ec.cleaned("hi   ", preferences: global, markdown: false, lineEnding: .lineFeed, manualEnding: false, projectSettings: project), "hi   ")
    }

    func testRecentProjectsPinRemoveClearAndSameNameDisambiguation() throws {
        let p1 = tempDir.appendingPathComponent("alpha/app", isDirectory: true)
        let p2 = tempDir.appendingPathComponent("beta/app", isDirectory: true)
        try FileManager.default.createDirectory(at: p1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: p2, withIntermediateDirectories: true)

        let ws = WorkspaceState(initialURL: p1, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.recordRecentProject(p2)
        ws.togglePinProject(p1)

        let sorted = ws.sortedRecentProjects([p2, p1])
        XCTAssertEqual(sorted.first?.standardized.path, p1.standardized.path)
        XCTAssertTrue(ws.displayNameForProject(p1, among: [p1, p2]).contains("alpha"))
        XCTAssertTrue(ws.displayNameForProject(p2, among: [p1, p2]).contains("beta"))

        ws.clearRecentProjects(keepPinned: true)
        XCTAssertEqual(ws.recentProjects.map { $0.standardized.path }, [p1.standardized.path])

        ws.removeRecentProject(p1)
        XCTAssertTrue(ws.recentProjects.isEmpty)
        XCTAssertFalse(ws.isProjectPinned(p1))
    }

    func testSessionPersistenceBackwardCompatibilityAndCorruptFallback() throws {
        // Legacy JSON missing all Phase 3 optional fields must still decode cleanly
        let legacyJSON = """
        {
          "\(tempDir.standardized.path)": {
            "projectPath": "\(tempDir.standardized.path)",
            "openTabs": [{ "path": "/tmp/a.swift", "cursorLine": 5, "cursorColumn": 2 }],
            "activeFilePath": "/tmp/a.swift",
            "secondaryFilePath": null,
            "isSplitEditorActive": false,
            "isSidebarVisible": true,
            "isTerminalVisible": false,
            "sidebarModeRaw": "Explorer",
            "bottomPanelTabRaw": "terminal",
            "updatedAt": 1700000000
          }
        }
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "swiftflash.persistedProjectSessions.v1")
        let loaded = SessionPersistence.loadSession(for: tempDir, userDefaults: defaults)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.openTabs.first?.cursorLine, 5)
        XCTAssertNil(loaded?.sidebarWidth)
        XCTAssertNil(loaded?.terminalLayout)

        // Corrupt JSON falls back safely
        defaults.set(Data("not json{{{".utf8), forKey: "swiftflash.persistedProjectSessions.v1")
        XCTAssertNil(SessionPersistence.loadSession(for: tempDir, userDefaults: defaults))

        // Full Phase 3 session round-trip
        let full = PersistedProjectSession(
            projectPath: tempDir.standardized.path,
            openTabs: [PersistedTabRecord(path: "/tmp/a.swift", cursorLine: 10, cursorColumn: 3, scrollOffsetY: 42.0, pinned: true)],
            activeFilePath: "/tmp/a.swift",
            secondaryFilePath: nil,
            isSplitEditorActive: false,
            isSidebarVisible: true,
            isTerminalVisible: true,
            sidebarModeRaw: "Explorer",
            bottomPanelTabRaw: "run",
            updatedAt: 1700000010,
            sidebarWidth: 280,
            bottomPanelHeight: 240,
            expandedFolderPaths: [tempDir.standardized.path + "/src"],
            lastRunTaskID: "spm-run",
            lastTestTaskID: "spm-test",
            terminalLayout: PersistedTerminalLayout(
                tabDirectories: [tempDir.standardized.path],
                tabTitles: ["Dev"],
                activeTabIndex: 0,
                splitAxis: "horizontal",
                splitRatio: 0.5,
                secondaryDirectory: tempDir.standardized.path
            )
        )
        SessionPersistence.saveSession(full, userDefaults: defaults)
        let roundTrip = SessionPersistence.loadSession(for: tempDir, userDefaults: defaults)
        XCTAssertEqual(roundTrip, full)
    }
}
