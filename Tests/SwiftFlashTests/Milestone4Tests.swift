import Foundation
import XCTest
@testable import SwiftFlash

final class Milestone4Tests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Task 4.1: Community Theme Plugins & Custom languages.json

    func testCommunityThemeJSONSchemaMaps28SlotsAndPluginManifestDecodesTheme() throws {
        let themeJSON = """
        {
          "name": "Nord Aurora",
          "isDark": true,
          "colors": {
            "background": "#2E3440",
            "sidebarBackground": "0x272C36",
            "keyword": "#81A1C1",
            "string": "#A3BE8C",
            "function": "#88C0D0",
            "comment": "#616E88"
          }
        }
        """
        let schema = try JSONDecoder().decode(CustomThemeJSONSchema.self, from: Data(themeJSON.utf8))
        let palette = schema.makePalette()
        XCTAssertTrue(palette.isDark)
        XCTAssertEqual(palette.backgroundHex, 0x2E3440)
        XCTAssertEqual(palette.sidebarBackgroundHex, 0x272C36)
        XCTAssertEqual(palette.keywordHex, 0x81A1C1)
        XCTAssertEqual(palette.stringHex, 0xA3BE8C)
        XCTAssertEqual(palette.functionHex, 0x88C0D0)
        XCTAssertEqual(palette.commentHex, 0x616E88)
        // Unspecified slot falls back cleanly to dark base theme
        XCTAssertEqual(palette.borderHex, ThemePalette.palette(for: .zedOneDark).borderHex)

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "id": "theme-nord-aurora",
          "name": "Nord Aurora",
          "version": "1.0.0",
          "type": "theme",
          "contributes": {
            "theme": {
              "displayName": "Nord Aurora",
              "themeFile": "theme.json",
              "isDark": true
            }
          }
        }
        """
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(manifestJSON.utf8))
        XCTAssertEqual(manifest.type, .theme)
        XCTAssertEqual(manifest.contributes?.theme?.themeFile, "theme.json")
    }

    @MainActor
    func testAllBuiltInThemesAndDuplicateTokenHexesResolveWithoutCrash() throws {
        for themeID in ThemeID.allCases {
            let palette = ThemePalette.palette(for: themeID)
            let resolved = ResolvedThemeColors(palette: palette)
            XCTAssertEqual(resolved.tokenColorLookup[palette.plainTextHex], resolved.plainText)
            XCTAssertEqual(resolved.tokenColorLookup[palette.keywordHex], resolved.keyword)
            XCTAssertEqual(resolved.tokenColorLookup[palette.typeNameHex], resolved.typeName)
            XCTAssertEqual(resolved.tokenColorLookup[palette.functionHex], resolved.function)
            XCTAssertEqual(resolved.tokenColorLookup[palette.stringHex], resolved.string)
            XCTAssertEqual(resolved.tokenColorLookup[palette.commentHex], resolved.comment)
            XCTAssertEqual(resolved.tokenColorLookup[palette.numberHex], resolved.number)
            XCTAssertEqual(resolved.tokenColorLookup[palette.attributeHex], resolved.attribute)
            XCTAssertEqual(resolved.tokenColorLookup[palette.operatorHex], resolved.operatorColor)
        }

        let duplicateThemeJSON = """
        {
          "name": "Duplicate Slots",
          "isDark": true,
          "colors": {
            "keyword": "#F47067",
            "attribute": "#F47067",
            "number": "#6CB6FF",
            "operator": "#6CB6FF"
          }
        }
        """
        let schema = try JSONDecoder().decode(CustomThemeJSONSchema.self, from: Data(duplicateThemeJSON.utf8))
        let resolvedCustom = ResolvedThemeColors(palette: schema.makePalette())
        XCTAssertNotNil(resolvedCustom.tokenColorLookup[0xF47067])
        XCTAssertNotNil(resolvedCustom.tokenColorLookup[0x6CB6FF])

        let manager = ThemeManager.shared
        let originalTheme = manager.currentThemeID
        let originalPlugin = manager.activeThemePluginID
        defer {
            manager.currentThemeID = originalTheme
            manager.activeThemePluginID = originalPlugin
        }
        manager.selectBuiltInTheme(.githubDarkDimmed)
        XCTAssertEqual(manager.currentThemeID, .githubDarkDimmed)
        XCTAssertNil(manager.activeThemePluginID)
        XCTAssertEqual(manager.resolvedColors.palette.id, .githubDarkDimmed)

        // Verify newly added warm editorial & minimalist neutral themes and brand-free naming.
        let forbiddenTokens = ["claude", "anthropic", "apple", "xcode", "cupertino", "macos"]
        for themeID in ThemeID.allCases {
            let lowered = themeID.rawValue.lowercased()
            for token in forbiddenTokens {
                XCTAssertFalse(lowered.contains(token), "Theme name '\(themeID.rawValue)' should avoid branded token '\(token)'")
            }
        }
        XCTAssertFalse(ThemePalette.palette(for: .parchmentLight).isDark)
        XCTAssertTrue(ThemePalette.palette(for: .terracottaDark).isDark)
        XCTAssertFalse(ThemePalette.palette(for: .porcelainLight).isDark)
        XCTAssertTrue(ThemePalette.palette(for: .graphiteDark).isDark)
        for themeID in [ThemeID.parchmentLight, .terracottaDark, .porcelainLight, .graphiteDark] {
            manager.selectBuiltInTheme(themeID)
            XCTAssertEqual(manager.currentThemeID, themeID)
            XCTAssertEqual(manager.resolvedColors.palette.id, themeID)
        }
    }

    @MainActor
    func testEveryThemeFamilyHasLightAndDarkModesAndFollowsSystem() {
        let manager = ThemeManager.shared
        let originalMode = manager.appearanceMode
        let originalTheme = manager.currentThemeID
        let originalPlugin = manager.activeThemePluginID
        defer {
            manager.appearanceMode = originalMode
            manager.activeThemePluginID = originalPlugin
            manager.currentThemeID = originalTheme
        }

        for family in ThemeFamily.allCases {
            XCTAssertFalse(ThemePalette.palette(for: family.lightThemeID).isDark, "\(family.rawValue) light variant should be light")
            XCTAssertTrue(ThemePalette.palette(for: family.darkThemeID).isDark, "\(family.rawValue) dark variant should be dark")
            XCTAssertEqual(family.lightThemeID.family, family)
            XCTAssertEqual(family.darkThemeID.family, family)
        }
        for themeID in ThemeID.allCases {
            let fam = themeID.family
            XCTAssertTrue(fam.lightThemeID == themeID || fam.darkThemeID == themeID)
        }

        manager.activeThemePluginID = nil
        manager.selectThemeFamily(.parchment, systemIsDark: false)
        manager.setAppearanceMode(.light, systemIsDark: true)
        XCTAssertEqual(manager.currentThemeID, .parchmentLight)

        manager.setAppearanceMode(.dark, systemIsDark: false)
        XCTAssertEqual(manager.currentThemeID, .terracottaDark)

        manager.setAppearanceMode(.system, systemIsDark: false)
        XCTAssertEqual(manager.currentThemeID, .parchmentLight)
        manager.handleSystemAppearanceChanged(systemIsDark: true)
        XCTAssertEqual(manager.currentThemeID, .terracottaDark)

        manager.selectThemeFamily(.tokyoNight, systemIsDark: false)
        XCTAssertEqual(manager.currentThemeID, .tokyoNightLight)
        manager.handleSystemAppearanceChanged(systemIsDark: true)
        XCTAssertEqual(manager.currentThemeID, .tokyoNight)
    }

    @MainActor
    func testCustomLanguagesJSONDrivesSyntaxHighlightingAndStdioLSP() throws {
        let dir = try makeTempDir("m4-t41-langs")
        defer {
            CustomLanguageRegistry.shared.resetToEmpty()
            try? FileManager.default.removeItem(at: dir)
        }

        let configURL = dir.appendingPathComponent("languages.json")
        let json = """
        {
          "languages": [
            {
              "id": "zig",
              "name": "Zig",
              "extensions": [".zig"],
              "lineComment": "//",
              "keywords": ["const", "pub", "fn", "comptime"],
              "lsp": {
                "id": "zls",
                "displayName": "Zig Language Server",
                "command": "zls",
                "args": ["--enable-debug-log"]
              }
            },
            {
              "id": "lua",
              "name": "Lua",
              "extensions": ["lua"],
              "lineComment": "--",
              "keywords": ["local", "function", "end", "return"],
              "lsp": {
                "command": "lua-language-server",
                "args": []
              }
            }
          ]
        }
        """
        try json.write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(CustomLanguageRegistry.shared.reload(from: configURL))

        let zigURL = dir.appendingPathComponent("main.zig")
        let luaURL = dir.appendingPathComponent("init.lua")
        let zigCfg = try XCTUnwrap(CustomLanguageRegistry.shared.config(forURL: zigURL))
        let luaCfg = try XCTUnwrap(CustomLanguageRegistry.shared.config(forURL: luaURL))

        // Verify LSP discovery & language ID resolution without recompiling SwiftFlash
        let zigLSP = try XCTUnwrap(LSPManager.shared.serverDefinition(for: .plainText, url: zigURL))
        XCTAssertEqual(zigLSP.id, "zls")
        XCTAssertEqual(zigLSP.executableName, "zls")
        XCTAssertEqual(zigLSP.arguments, ["--enable-debug-log"])
        XCTAssertEqual(LSPManager.shared.lspLanguageID(for: .plainText, url: zigURL), "zig")

        // Verify custom keyword + custom `--` line comment highlighting in SyntaxHighlighter
        let palette = ThemePalette.palette(for: .zedOneDark)
        let luaCode = "local x = 1 -- lua comment\nreturn x\n"
        let nsLua = luaCode as NSString
        let tokens = SyntaxHighlighter.shared.tokenize(
            slice: luaCode,
            baseOffset: 0,
            language: .plainText,
            palette: palette,
            customLanguage: luaCfg
        )
        let localRange = nsLua.range(of: "local")
        let commentRange = nsLua.range(of: "-- lua comment")
        XCTAssertTrue(tokens.contains { $0.range == localRange && $0.colorHex == palette.keywordHex })
        XCTAssertTrue(tokens.contains { $0.range == commentRange && $0.colorHex == palette.commentHex })

        // Verify Zig custom keywords highlight properly
        let zigCode = "pub fn main() void {}\n"
        let zigTokens = SyntaxHighlighter.shared.tokenize(
            slice: zigCode,
            baseOffset: 0,
            language: .plainText,
            palette: palette,
            customLanguage: zigCfg
        )
        XCTAssertTrue(zigTokens.contains { $0.range == (zigCode as NSString).range(of: "pub") && $0.colorHex == palette.keywordHex })
    }

    // MARK: - Task 4.2: CotEditor-style Zero-Runtime User Scripts

    func testUserScriptOutputModeParsingAndDiscovery() throws {
        XCTAssertEqual(
            UserScriptRunner.parseOutputMode(from: "#!/bin/sh\n# %%%{SwiftFlashOutput=ReplaceSelection}%%%\ntr a-z A-Z\n"),
            .replaceSelection
        )
        XCTAssertEqual(
            UserScriptRunner.parseOutputMode(from: "// %%%{SwiftFlashOutput=ReplaceAllText}%%%\nprint(1)\n"),
            .replaceAllText
        )
        XCTAssertEqual(
            UserScriptRunner.parseOutputMode(from: "# %%%{SwiftFlashOutput=AppendToOutputPanel}%%%\necho hi\n"),
            .appendToOutputPanel
        )
        XCTAssertEqual(
            UserScriptRunner.parseOutputMode(from: "-- %%%{SwiftFlashOutput=Discard}%%%\n"),
            .discard
        )
        // Default mode when directive is omitted
        XCTAssertEqual(
            UserScriptRunner.parseOutputMode(from: "#!/bin/sh\necho hello\n"),
            .appendToOutputPanel
        )

        let dir = try makeTempDir("m4-t42-discover")
        defer { try? FileManager.default.removeItem(at: dir) }

        let execScript = dir.appendingPathComponent("Uppercase Selection.sh")
        try "#!/bin/sh\n# %%%{SwiftFlashOutput=ReplaceSelection}%%%\ntr a-z A-Z\n"
            .write(to: execScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execScript.path)

        let pyScript = dir.appendingPathComponent("Analyze.py")
        try "# %%%{SwiftFlashOutput=AppendToOutputPanel}%%%\nprint('ok')\n"
            .write(to: pyScript, atomically: true, encoding: .utf8)

        // Hidden file and non-executable plain text file should be ignored
        let hidden = dir.appendingPathComponent(".hidden.sh")
        try "#!/bin/sh\necho no\n".write(to: hidden, atomically: true, encoding: .utf8)
        let readme = dir.appendingPathComponent("README.txt")
        try "not a script".write(to: readme, atomically: true, encoding: .utf8)

        let discovered = UserScriptRunner.discoverScripts(in: dir)
        XCTAssertEqual(discovered.map(\.name), ["Analyze", "Uppercase Selection"])
        XCTAssertEqual(discovered[0].outputMode, .appendToOutputPanel)
        XCTAssertEqual(discovered[1].outputMode, .replaceSelection)
    }

    @MainActor
    func testUserScriptCannotOverwriteCanonicallyEquivalentEdit() async throws {
        let dir = try makeTempDir("unicode-script")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("output.sh")
        try Data("#!/bin/sh\nprintf replaced\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let suite = "swiftflash-script-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults)
        defer { ws.teardownResources() }
        ws.createNewUntitledFile()
        for mode in [UserScriptOutputMode.replaceSelection, .replaceAllText] {
            ws.updateActiveTabContent("é")
            let task = ws.runUserScript(UserScriptItem(id: url.path, name: "output", url: url, outputMode: mode))
            ws.updateActiveTabContent("e\u{301}")
            let result = await task.value
            XCTAssertEqual(result?.exitCode, 0)
            XCTAssertEqual(Array(ws.focusedTab!.content.utf8), Array("e\u{301}".utf8))
        }
    }

    @MainActor
    func testUserScriptExecutionPassesContextEnvReplacesSelectionWithUndoAndOutputsPanel() async throws {
        let dir = try makeTempDir("m4-t42-exec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("sample.swift")
        let initialText = "let greeting = \"hello world\"\nlet nextLine = 42\n"
        try initialText.write(to: fileURL, atomically: true, encoding: .utf8)

        let suiteName = "swiftflash-m4-t42-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ws = WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false)
        ws.openFile(url: fileURL)
        let tab = try XCTUnwrap(ws.activeTab)

        let editor = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        editor.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        editor.syncWithTab(tab)
        ws.registerEditorHandlers(
            EditorPaneHandlers(
                replaceText: { [weak editor] range, replacement in
                    editor?.replaceRange(range, with: replacement)
                },
                replaceAllText: { [weak editor] newText in
                    editor?.replaceEntireDocument(with: newText)
                },
                selectedRange: { [weak editor] in
                    editor?.textView.selectionManager.textSelections.first?.range ?? NSRange(location: 0, length: 0)
                }
            ),
            for: .primary
        )

        // Select `"hello world"` on line 1
        let targetRange = (initialText as NSString).range(of: "hello world")
        editor.textView.selectionManager.setSelectedRange(targetRange)
        ws.editorStatus.cursorLine = 2

        // 1. ReplaceSelection script: uppercases stdin and appends line number from env
        let replaceScriptURL = dir.appendingPathComponent("UpperWithLine.sh")
        let replaceScriptBody = """
        #!/bin/sh
        # %%%{SwiftFlashOutput=ReplaceSelection}%%%
        printf '%s:L%s' "$(tr 'a-z' 'A-Z')" "$SWIFTFLASH_LINE"
        """
        try replaceScriptBody.write(to: replaceScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: replaceScriptURL.path)

        let replaceScript = UserScriptItem(
            id: replaceScriptURL.path,
            name: "UpperWithLine",
            url: replaceScriptURL,
            outputMode: .replaceSelection
        )

        let res1 = await ws.runUserScript(replaceScript).value
        XCTAssertEqual(res1?.exitCode, 0)
        XCTAssertEqual(editor.textView.string, "let greeting = \"HELLO WORLD:L2\"\nlet nextLine = 42\n")

        // Verify single Undo (⌘Z) atomically restores the pre-script content
        editor.textView._undoManager?.undo()
        XCTAssertEqual(editor.textView.string, initialText)

        // Move caret to line 2 (`let nextLine = 42`) and verify live cursorLine flows to SWIFTFLASH_LINE
        let line2Range = (initialText as NSString).range(of: "nextLine")
        editor.textView.selectionManager.setSelectedRange(NSRange(location: line2Range.location, length: 0))
        ws.editorStatus.cursorLine = 2

        // 2. AppendToOutputPanel script: verifies SWIFTFLASH_FILEPATH & SWIFTFLASH_WORKSPACE
        let infoScriptURL = dir.appendingPathComponent("InspectEnv.sh")
        let infoScriptBody = """
        #!/bin/sh
        # %%%{SwiftFlashOutput=AppendToOutputPanel}%%%
        echo "FILE=$SWIFTFLASH_FILEPATH"
        echo "WS=$SWIFTFLASH_WORKSPACE"
        echo "LINE=$SWIFTFLASH_LINE"
        """
        try infoScriptBody.write(to: infoScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: infoScriptURL.path)

        let infoScript = UserScriptItem(
            id: infoScriptURL.path,
            name: "InspectEnv",
            url: infoScriptURL,
            outputMode: .appendToOutputPanel
        )

        let res2 = await ws.runUserScript(infoScript).value
        XCTAssertEqual(res2?.exitCode, 0)
        XCTAssertEqual(ws.bottomPanelTab, .run)
        let outputJoined = ws.taskRunner.outputLines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(outputJoined.contains("FILE=\(fileURL.standardized.path)"))
        XCTAssertTrue(outputJoined.contains("WS=\(dir.standardized.path)"))
        XCTAssertTrue(outputJoined.contains("LINE=2"))
    }
}
