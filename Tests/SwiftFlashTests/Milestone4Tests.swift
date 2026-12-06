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
}
