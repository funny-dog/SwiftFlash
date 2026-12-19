import Foundation
import XCTest
@testable import SwiftFlash

final class Milestone3Tests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.test.m3.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    // MARK: - Task 3.1: SwiftPM & Single-File Swift Script Workflow

    func testSourceKitLSPInitializeParamsEnablesBackgroundIndexing() throws {
        let dir = try makeTempDir("m3-t31-init")
        defer { try? FileManager.default.removeItem(at: dir) }

        let skParams = LSPServerConnection.buildInitializeParams(serverID: "sourcekit-lsp", workspaceRoot: dir)
        let initOpts = try XCTUnwrap(skParams["initializationOptions"] as? [String: Any])
        XCTAssertEqual(initOpts["backgroundIndexing"] as? Bool, true)
        XCTAssertEqual(initOpts["backgroundPreparationMode"] as? String, "build")

        let pyParams = LSPServerConnection.buildInitializeParams(serverID: "pyright", workspaceRoot: dir)
        XCTAssertNil(pyParams["initializationOptions"])
    }

    func testSwiftPMDumpPackageTargetParsingAndTaskGeneration() throws {
        let json = """
        {
          "name": "DemoPkg",
          "targets": [
            {"name": "DemoCLI", "type": "executable"},
            {"name": "DemoCore", "type": "regular"},
            {"name": "DemoCoreTests", "type": "test"}
          ]
        }
        """
        let targets = ProjectTaskDetector.parseSwiftPMDumpPackageJSON(Data(json.utf8))
        XCTAssertEqual(targets, [
            SwiftPMTargetInfo(name: "DemoCLI", type: "executable"),
            SwiftPMTargetInfo(name: "DemoCoreTests", type: "test")
        ])

        let tasks = ProjectTaskDetector.tasks(fromSwiftPMTargets: targets)
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(tasks[0].command, "swift run DemoCLI")
        XCTAssertEqual(tasks[0].kind, .run)
        XCTAssertEqual(tasks[1].command, "swift test --filter DemoCoreTests")
        XCTAssertEqual(tasks[1].kind, .test)
    }

    func testSwiftTestDetectionFindsXCTestAndSwiftTestingFunctions() {
        let source = """
        import XCTest
        import Testing

        final class AuthTests: XCTestCase {
            func helper() {}

            func testLoginSuccess() {
                XCTAssertTrue(true)
            }
        }

        struct MathSuite {
            @Test("adds numbers")
            func additionWorks() {
                #expect(1 + 1 == 2)
            }
        }
        """
        let tests = ProjectTaskDetector.detectSwiftTests(in: source)
        XCTAssertEqual(tests.count, 2)
        XCTAssertEqual(tests[0].suiteName, "AuthTests")
        XCTAssertEqual(tests[0].testName, "testLoginSuccess")
        XCTAssertEqual(tests[0].lineIndex, 6)
        XCTAssertEqual(tests[0].filterExpression, "AuthTests/testLoginSuccess")

        XCTAssertEqual(tests[1].suiteName, "MathSuite")
        XCTAssertEqual(tests[1].testName, "additionWorks")
        XCTAssertEqual(tests[1].lineIndex, 13)
        XCTAssertEqual(tests[1].filterExpression, "MathSuite/additionWorks")
    }

    func testSwiftShebangScriptDetectionAndTaskCreation() throws {
        let dir = try makeTempDir("m3-t31-shebang")
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("deploy-tool")
        let body = "#!/usr/bin/env swift\nimport Foundation\nprint(\"hello\")\n"
        try body.write(to: scriptURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(CodeLanguage.detect(from: scriptURL, content: body), .swift)
        XCTAssertTrue(ProjectTaskDetector.fileHasSwiftShebang(scriptURL))

        let tasks = ProjectTaskDetector.detectTasks(in: dir, activeFileURL: scriptURL)
        XCTAssertTrue(tasks.contains(where: { $0.id == "file-swift-shebang" && $0.command.hasPrefix("swift ") }))
    }

    // MARK: - Task 3.2: Single-Process Git Status, Gutter Diff Hunks & Virtual Diff Jump

    func testGitPorcelainV2SingleProcessParserExtractsBranchAheadBehindAndFiles() throws {
        let dir = try makeTempDir("m3-t32-v2")
        defer { try? FileManager.default.removeItem(at: dir) }

        let output = """
        # branch.oid 1234567890abcdef
        # branch.head feature/fast-git
        # branch.upstream origin/feature/fast-git
        # branch.ab +3 -1
        1 .M N... 100644 100644 100644 aaa bbb Sources/App.swift
        1 M. N... 100644 100644 100644 aaa bbb Sources/Staged.swift
        2 R. N... 100644 100644 100644 aaa bbb R100 Sources/NewName.swift\tSources/OldName.swift
        ? Notes/todo.md
        ! build/
        ! SwiftFlash.dmg
        ! .build/
        """
        let parsed = GitService.parsePorcelainV2(output, repoTopLevel: dir)
        XCTAssertEqual(parsed.branch, "feature/fast-git")
        XCTAssertEqual(parsed.aheadCount, 3)
        XCTAssertEqual(parsed.behindCount, 1)
        XCTAssertEqual(parsed.changes.count, 4)
        XCTAssertEqual(parsed.changes[0].relativePath, "Sources/App.swift")
        XCTAssertTrue(parsed.changes[0].hasUnstagedChanges)
        XCTAssertFalse(parsed.changes[0].isStaged)
        XCTAssertEqual(parsed.changes[1].relativePath, "Sources/Staged.swift")
        XCTAssertTrue(parsed.changes[1].isStaged)
        XCTAssertEqual(parsed.changes[2].relativePath, "Sources/NewName.swift")
        XCTAssertEqual(parsed.changes[3].relativePath, "Notes/todo.md")
        XCTAssertTrue(parsed.changes[3].isUntracked)
        XCTAssertEqual(
            parsed.ignoredPaths,
            Set([
                dir.appendingPathComponent("build").standardized.path,
                dir.appendingPathComponent("SwiftFlash.dmg").standardized.path,
                dir.appendingPathComponent(".build").standardized.path
            ])
        )
    }

    func testGitLightStatusIncludesIgnoredEntriesFromGitignore() throws {
        let dir = try makeTempDir("m3-t32-gitignore")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(GitService.runGit(["init"], in: dir).exitCode, 0)
        try "build/\n*.dmg\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let buildDir = dir.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        try "artifact".write(to: buildDir.appendingPathComponent("app.bin"), atomically: true, encoding: .utf8)
        try "disk".write(to: dir.appendingPathComponent("SwiftFlash.dmg"), atomically: true, encoding: .utf8)
        try "tracked".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let resolvedDir = dir.resolvingSymlinksInPath().standardized
        let light = try XCTUnwrap(GitService.fetchLightStatusSnapshot(in: dir, knownTopLevel: dir))
        let normalized = GitService.normalizedIgnoredPaths(light.ignoredPaths, rootURL: dir)
        XCTAssertTrue(light.ignoredPaths.contains(resolvedDir.appendingPathComponent("build").standardized.path))
        XCTAssertTrue(light.ignoredPaths.contains(resolvedDir.appendingPathComponent("SwiftFlash.dmg").standardized.path))
        XCTAssertFalse(light.ignoredPaths.contains(resolvedDir.appendingPathComponent("README.md").standardized.path))
        XCTAssertTrue(normalized.contains(dir.appendingPathComponent("build").standardized.path))
        XCTAssertTrue(normalized.contains(dir.appendingPathComponent("SwiftFlash.dmg").standardized.path))
        XCTAssertFalse(light.ignoredPaths.contains(resolvedDir.appendingPathComponent("build/app.bin").standardized.path))
    }

    func testGitUnifiedZeroDiffHunksStageAndRevertInRealTempRepo() throws {
        let dir = try makeTempDir("m3-t32-hunks")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(GitService.runGit(["init"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.email", "test@swiftflash.dev"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["config", "user.name", "SwiftFlash Test"], in: dir).exitCode, 0)

        let fileURL = dir.appendingPathComponent("Demo.swift")
        let original = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"
        try original.write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.runGit(["add", "Demo.swift"], in: dir).exitCode, 0)
        XCTAssertEqual(GitService.runGit(["commit", "-m", "initial"], in: dir).exitCode, 0)

        // Modify line 2 (hunk 1) and add a new line after line 7 (hunk 2)
        let modified = "line1\nLINE_TWO_EDITED\nline3\nline4\nline5\nline6\nline7\nADDED_LINE\nline8\n"
        try modified.write(to: fileURL, atomically: true, encoding: .utf8)

        let light = try XCTUnwrap(GitService.fetchLightStatusSnapshot(in: dir, knownTopLevel: dir))
        XCTAssertEqual(light.changes.count, 1)
        XCTAssertFalse(light.includesDetails)

        let hunks = GitService.fetchFileDiffHunks(for: fileURL, repoTopLevel: dir)
        XCTAssertEqual(hunks.count, 2)
        XCTAssertEqual(hunks[0].kind, .modified)
        XCTAssertEqual(hunks[0].affectedNewLineIndices, 1...1)
        XCTAssertEqual(hunks[1].kind, .added)
        XCTAssertEqual(hunks[1].affectedNewLineIndices, 7...7)

        // Stage ONLY hunk 0
        let stageRes = GitService.stageHunk(hunks[0], relativePath: "Demo.swift", in: dir)
        XCTAssertEqual(stageRes.exitCode, 0, "stageHunk failed: \(stageRes.stderr)")
        let cachedDiff = GitService.runGit(["diff", "--cached"], in: dir).stdout
        XCTAssertTrue(cachedDiff.contains("LINE_TWO_EDITED"))
        XCTAssertFalse(cachedDiff.contains("ADDED_LINE"))

        // Revert ONLY hunk 1
        let revertRes = GitService.revertHunk(hunks[1], relativePath: "Demo.swift", in: dir)
        XCTAssertEqual(revertRes.exitCode, 0, "revertHunk failed: \(revertRes.stderr)")
        let afterRevert = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(afterRevert.contains("LINE_TWO_EDITED"))
        XCTAssertFalse(afterRevert.contains("ADDED_LINE"))
    }

    func testParseDiffSourceLocationJumpsToExactSourceLine() throws {
        let dir = try makeTempDir("m3-t32-diffjump")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Main.swift")
        try "a\nb\nc\nd\ne\nf\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let diffText = """
        diff --git a/Main.swift b/Main.swift
        --- a/Main.swift
        +++ b/Main.swift
        @@ -10,4 +12,5 @@ func demo() {
         context1
        -deletedOld
        +addedLine1
        +addedLine2
         context2
        """
        // Line index 6 is `+addedLine1` -> newStart(12) + 1 (context1) = 13 (deletedOld does not increment newLine)
        let loc1 = GitService.parseDiffSourceLocation(in: diffText, atLineIndex: 6, repoTopLevel: dir)
        XCTAssertEqual(loc1?.url.standardized.path, fileURL.standardized.path)
        XCTAssertEqual(loc1?.line, 13)

        // Line index 7 is `+addedLine2` -> line 14
        let loc2 = GitService.parseDiffSourceLocation(in: diffText, atLineIndex: 7, repoTopLevel: dir)
        XCTAssertEqual(loc2?.line, 14)
    }

    // MARK: - Task 3.3: 128-Line Lexical Checkpoints, Semantic Tokens & Large File Mode

    func testLexicalCheckpointTablePreventsLongBlockCommentAndTripleQuoteInversion() {
        let palette = ThemePalette.palette(for: .zedOneDark)

        // > 6000 chars / 220 lines inside a single block comment
        var lines: [String] = ["/*"]
        for i in 1...220 {
            lines.append("   func notReallyAFunction\(i)() { let fakeKeyword = \"str\" } // filler \(i)")
        }
        lines.append("*/")
        lines.append("let realCode = 42")
        let doc = lines.joined(separator: "\n")
        let nsDoc = doc as NSString

        let table = LexicalCheckpointTable.build(for: nsDoc, language: .swift)
        XCTAssertGreaterThanOrEqual(table.states.count, 2)
        XCTAssertEqual(table.states[1], .blockComment) // checkpoint at line 128 is inside block comment

        // Slice starting around line 160 (far past the opening `/*`)
        let midMarkerRange = nsDoc.range(of: "func notReallyAFunction160")
        let sliceRange = nsDoc.lineRange(for: midMarkerRange)
        let entryState = table.entryState(atUTF16Offset: sliceRange.location, in: nsDoc, language: .swift)
        XCTAssertEqual(entryState, .blockComment)

        let slice = nsDoc.substring(with: sliceRange)
        let tokens = SyntaxHighlighter.shared.tokenize(
            slice: slice,
            baseOffset: sliceRange.location,
            language: .swift,
            palette: palette,
            initialState: entryState
        )
        XCTAssertEqual(tokens.count, 1)
        XCTAssertEqual(tokens[0].colorHex, palette.commentHex)

        // Verify triple-quoted string checkpoint too
        var tLines: [String] = ["let poem = \"\"\""]
        for i in 1...150 {
            tLines.append("line \(i) func keywordInsideString() -> Int")
        }
        tLines.append("\"\"\"")
        let tDoc = tLines.joined(separator: "\n") as NSString
        let tTable = LexicalCheckpointTable.build(for: tDoc, language: .swift)
        XCTAssertEqual(tTable.states[1], .tripleDoubleQuote)
    }

    func testCCharLiteralAndEscapedEOLDoNotCorruptLexing() {
        let palette = ThemePalette.palette(for: .zedOneDark)
        let cCode = "int marker = '/*';\nint answer = 42;\n"
        let nsC = cCode as NSString
        let tokens = SyntaxHighlighter.shared.tokenize(slice: cCode, baseOffset: 0, language: .c, palette: palette)

        let answerKeywordRange = nsC.range(of: "int", options: .backwards)
        let numberRange = nsC.range(of: "42")
        XCTAssertTrue(tokens.contains { $0.range == answerKeywordRange && $0.colorHex == palette.keywordHex })
        XCTAssertTrue(tokens.contains { $0.range == numberRange && $0.colorHex == palette.numberHex })
        XCTAssertFalse(tokens.contains { $0.colorHex == palette.commentHex })

        // Escaped EOL at end of string must not crash or run out of bounds
        let escapedEOL = "const char *s = \"hello \\\nworld\";\nint ok = 1;\n"
        let escapedTokens = SyntaxHighlighter.shared.tokenize(slice: escapedEOL, baseOffset: 0, language: .c, palette: palette)
        XCTAssertTrue(escapedTokens.contains { $0.colorHex == palette.stringHex })
        XCTAssertTrue(escapedTokens.contains { $0.colorHex == palette.numberHex })
    }

    func testLSPSemanticTokensRangeDecodingAndColorMapping() {
        let initResult: [String: Any] = [
            "capabilities": [
                "semanticTokensProvider": [
                    "range": true,
                    "legend": [
                        "tokenTypes": ["type", "function", "property", "macro"],
                        "tokenModifiers": ["declaration"]
                    ]
                ]
            ]
        ]
        let cap = LSPPayloadParser.parseSemanticTokensCapability(from: initResult)
        XCTAssertTrue(cap.supportsRange)
        let legend = cap.legend!
        // Token 1: line 2, char 4, len 8, type 0 ("type")
        // Token 2: line 2 (+0), char 16 (+12), len 5, type 1 ("function")
        // Token 3: line 5 (+3), char 2, len 6, type 2 ("property")
        let raw = [2, 4, 8, 0, 0, 0, 12, 5, 1, 0, 3, 2, 6, 2, 0]
        let decoded = LSPPayloadParser.decodeSemanticTokens(data: raw, legend: legend)
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0], LSPSemanticToken(line: 2, startChar: 4, length: 8, tokenType: "type"))
        XCTAssertEqual(decoded[1], LSPSemanticToken(line: 2, startChar: 16, length: 5, tokenType: "function"))
        XCTAssertEqual(decoded[2], LSPSemanticToken(line: 5, startChar: 2, length: 6, tokenType: "property"))

        let palette = ThemePalette.palette(for: .zedOneDark)
        XCTAssertEqual(SyntaxHighlighter.semanticTokenColorHex(for: "type", palette: palette), palette.typeNameHex)
        XCTAssertEqual(SyntaxHighlighter.semanticTokenColorHex(for: "function", palette: palette), palette.functionHex)
        XCTAssertEqual(SyntaxHighlighter.semanticTokenColorHex(for: "property", palette: palette), palette.attributeHex)
    }

    @MainActor
    func testSwiftSyntaxHighlighterColorsMembersAndParameterLabels() {
        let palette = ThemePalette.palette(for: .zedGruvboxDark)
        let code = """
        let package = Package(
            name: "SwiftFlash",
            platforms: [.macOS(.v14)]
        )
        """
        let tokens = SyntaxHighlighter.shared.tokenize(slice: code, baseOffset: 0, language: .swift, palette: palette)
        let ns = code as NSString
        func color(of tokenText: String) -> UInt32? {
            let r = ns.range(of: tokenText)
            return tokens.last(where: { $0.range == r })?.colorHex
        }
        XCTAssertEqual(color(of: "let"), palette.keywordHex)
        XCTAssertEqual(color(of: "Package"), palette.typeNameHex)
        XCTAssertEqual(color(of: "name"), palette.operatorHex)
        XCTAssertEqual(color(of: "platforms"), palette.operatorHex)
        XCTAssertEqual(color(of: "macOS"), palette.functionHex)
        XCTAssertEqual(color(of: "v14"), palette.operatorHex)
        XCTAssertEqual(color(of: "\"SwiftFlash\""), palette.stringHex)
        let manager = ThemeManager.shared
        let prevFamily = manager.editorFontFamily
        defer { manager.editorFontFamily = prevFamily }
        manager.editorFontFamily = "SF Mono"
        XCTAssertTrue(manager.editorFont(size: 16).isFixedPitch)
        XCTAssertEqual(ThemeID.fromPersistedValue("Gruvbox Dark"), .zedGruvboxDark)
    }

    @MainActor
    func testLargeFileModeActivatesAbove5MBAndPausesHeavyWork() async throws {
        let dir = try makeTempDir("m3-t33-large")
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeURL = dir.appendingPathComponent("huge.log")
        // Create a 5.2 MB plain log file (exceeds 5 MB threshold, below 50 MB ceiling)
        let line = "2026-12-06 INFO swiftflash-worker processed batch #12345 ok\n"
        let repeated = String(repeating: line, count: 92_000) // ~5.5 MB
        try repeated.write(to: largeURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: largeURL)
        let pending = try XCTUnwrap(ws.openTasks[largeURL.standardized])
        await pending.value
        let tab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "huge.log" }))
        XCTAssertTrue(tab.isLargeFileMode)
        XCTAssertTrue(ws.activeDocumentSymbols.isEmpty)

        let container = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        container.syncWithTab(tab)
        container.scheduleViewportHighlight(debounceMs: 0)
        XCTAssertEqual(container.viewportHighlightApplyCount, 0)
    }

    // MARK: - Task 3.4: Multi-Cursor Completion, SignatureHelp, Workspace Symbols & @Observable State Isolation

    @MainActor
    func testMultiCursorCommentIndentDuplicateMoveAndAutoPair() {
        let tv = FlashTextView(
            string: "alpha\nbeta\ngamma\ndelta\n",
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .white,
            lineHeightMultiplier: 1.4,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        tv.currentLanguage = .swift
        tv.indentStyle = .spaces(2)

        // Two cursors on line 0 ("alpha") and line 2 ("gamma")
        let locAlpha = (tv.string as NSString).range(of: "alpha").location
        let locGamma = (tv.string as NSString).range(of: "gamma").location
        tv.selectionManager.setSelectedRanges([
            NSRange(location: locAlpha, length: 0),
            NSRange(location: locGamma, length: 0)
        ])

        // 1. Multi-cursor toggleComment -> comments both lines, second call uncomments both
        tv.toggleComment()
        XCTAssertEqual(tv.string, "// alpha\nbeta\n// gamma\ndelta\n")
        XCTAssertEqual(tv.selectionManager.textSelections.count, 2)
        tv.toggleComment()
        XCTAssertEqual(tv.string, "alpha\nbeta\ngamma\ndelta\n")

        // 2. Multi-cursor indent & unindent
        tv.indentSelectedLines(unindent: false)
        XCTAssertEqual(tv.string, "  alpha\nbeta\n  gamma\ndelta\n")
        tv.indentSelectedLines(unindent: true)
        XCTAssertEqual(tv.string, "alpha\nbeta\ngamma\ndelta\n")

        // 3. Multi-cursor auto-pair `(` wraps/inserts at both cursors with synced offsets
        let endAlpha = (tv.string as NSString).range(of: "alpha").max
        let endGamma = (tv.string as NSString).range(of: "gamma").max
        tv.selectionManager.setSelectedRanges([
            NSRange(location: endAlpha, length: 0),
            NSRange(location: endGamma, length: 0)
        ])
        XCTAssertTrue(tv.handleAutoPairCharacter("("))
        XCTAssertEqual(tv.string, "alpha()\nbeta\ngamma()\ndelta\n")
        XCTAssertEqual(tv.selectionManager.textSelections.count, 2)

        // 4. Multi-cursor duplicate lines down
        tv.duplicateSelectedLines(up: false)
        XCTAssertEqual(tv.string, "alpha()\nalpha()\nbeta\ngamma()\ngamma()\ndelta\n")

        // 5. Multi-cursor move lines up
        tv.selectionManager.setSelectedRanges([
            NSRange(location: (tv.string as NSString).range(of: "beta").location, length: 0),
            NSRange(location: (tv.string as NSString).range(of: "delta").location, length: 0)
        ])
        tv.moveSelectedLines(up: true)
        XCTAssertEqual(tv.string, "alpha()\nbeta\nalpha()\ngamma()\ndelta\ngamma()\n")
    }

    func testLSPSignatureHelpAndWorkspaceSymbolParsing() throws {
        let sigPayload: [String: Any] = [
            "activeSignature": 0,
            "activeParameter": 1,
            "signatures": [
                [
                    "label": "connect(host: String, port: Int, tls: Bool)",
                    "parameters": [
                        ["label": "host: String"],
                        ["label": [22, 31]],
                        ["label": "tls: Bool"]
                    ],
                    "documentation": ["kind": "markdown", "value": "Opens a network socket"]
                ]
            ]
        ]
        let sig = try XCTUnwrap(LSPPayloadParser.parseSignatureHelp(from: sigPayload))
        XCTAssertEqual(sig.parameters.map(\.label), ["host: String", "port: Int", "tls: Bool"])
        XCTAssertEqual(sig.activeParameter, 1)
        let formatted = sig.formattedDisplayString()
        XCTAssertTrue(formatted.contains("«port: Int»"))
        XCTAssertTrue(formatted.contains("Opens a network socket"))

        let wsSymPayload: [[String: Any]] = [
            [
                "name": "WorkspaceState",
                "kind": 5,
                "containerName": "SwiftFlash",
                "location": [
                    "uri": "file:///tmp/WorkspaceState.swift",
                    "range": [
                        "start": ["line": 32, "character": 0],
                        "end": ["line": 32, "character": 14]
                    ]
                ]
            ]
        ]
        let syms = LSPPayloadParser.parseWorkspaceSymbols(from: wsSymPayload)
        XCTAssertEqual(syms.count, 1)
        XCTAssertEqual(syms[0].name, "WorkspaceState")
        XCTAssertEqual(syms[0].kind, .class)
        XCTAssertEqual(syms[0].location.range.start.line, 32)
    }

    @MainActor
    func testObservableSearchAndGitDraftDoNotTriggerWorkspaceObjectWillChange() throws {
        let dir = try makeTempDir("m3-t34-obs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let swiftFile = dir.appendingPathComponent("Alpha.swift")
        let mdFile = dir.appendingPathComponent("README.md")
        try "let a = 1\n".write(to: swiftFile, atomically: true, encoding: .utf8)
        try "# hello\n".write(to: mdFile, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        var publishCount = 0
        let cancellable = ws.objectWillChange.sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        ws.searchQuery = "hello"
        ws.globalReplaceQuery = "world"
        ws.searchCaseSensitive = true
        ws.gitCommitMessage = "feat: fast search"
        ws.gitCommitActionMode = .commitStaged

        XCTAssertEqual(publishCount, 0, "High-frequency @Observable search/git draft edits must not trigger WorkspaceState objectWillChange")

        // Verify precompiled glob matcher & fast file scan
        let matcher = WorkspaceSearchEngine.CompiledGlobMatcher(rawGlobs: "*.swift, Sources/**")
        XCTAssertTrue(matcher.matches(relativePath: "Alpha.swift"))
        XCTAssertTrue(matcher.matches(relativePath: "Sources/Foo/Bar.txt"))
        XCTAssertFalse(matcher.matches(relativePath: "README.md"))

        let scanned = WorkspaceState.scanAllFiles(under: dir, limit: 100)
        XCTAssertEqual(Set(scanned.map(\.lastPathComponent)), Set(["Alpha.swift", "README.md"]))
    }
}
