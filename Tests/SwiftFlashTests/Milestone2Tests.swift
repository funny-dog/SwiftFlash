@preconcurrency import CodeEditTextView
import Foundation
import XCTest
@testable import SwiftFlash

final class Milestone2Tests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.test.m2.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    // MARK: - Task 2.1: Indent, LineEnding, Encoding & `flash` CLI

    func testIndentStyleAndLineEndingDetection() {
        XCTAssertEqual(IndentStyle.detect(in: "func a() {\n  let x = 1\n  if true {\n    print(x)\n  }\n}\n"), .spaces(2))
        XCTAssertEqual(IndentStyle.detect(in: "func a() {\n    let x = 1\n    if true {\n        print(x)\n    }\n}\n"), .spaces(4))
        XCTAssertEqual(IndentStyle.detect(in: "func a() {\n\tlet x = 1\n\tif true {\n\t\tprint(x)\n\t}\n}\n"), .tabs(4))

        XCTAssertEqual(LineEnding.detect(in: "a\nb\nc\n"), .lineFeed)
        XCTAssertEqual(LineEnding.detect(in: "a\r\nb\r\nc\r\n"), .carriageReturnLineFeed)
        XCTAssertEqual(LineEnding.detect(in: "a\rb\rc\r"), .carriageReturn)
    }

    @MainActor
    func testConvertLineEndingAndSwitchEncodingRoundTrip() throws {
        let dir = try makeTempDir("m2-t21-encoding")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Test.swift")
        try "let a = 1\r\nlet b = 2\r\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: fileURL)
        guard let tab = ws.openTabs.first(where: { $0.url?.lastPathComponent == "Test.swift" }) else {
            XCTFail("Expected Test.swift tab")
            return
        }
        XCTAssertEqual(tab.lineEnding, .carriageReturnLineFeed)
        XCTAssertEqual(tab.encoding, .utf8)

        // Convert CRLF -> LF
        ws.convertLineEnding(to: .lineFeed, for: tab.id)
        let afterLF = ws.openTabs.first(where: { $0.id == tab.id })!
        XCTAssertEqual(afterLF.lineEnding, .lineFeed)
        XCTAssertEqual(afterLF.content, "let a = 1\nlet b = 2\n")
        XCTAssertTrue(afterLF.isDirty)

        // Save with UTF-16 LE encoding and verify BOM & content on disk
        XCTAssertTrue(ws.saveTabWithEncoding(.utf16LittleEndian, for: tab.id))
        let diskBytes = try Data(contentsOf: fileURL)
        XCTAssertEqual(Array(diskBytes.prefix(2)), [0xFF, 0xFE])
        XCTAssertEqual(WorkspaceState.decodeTextFile(diskBytes), "let a = 1\nlet b = 2\n")

        // Reopen with UTF-16 LE cleanly
        ws.reopenTab(id: tab.id, withEncoding: .utf16LittleEndian)
        let reopened = ws.openTabs.first(where: { $0.id == tab.id })!
        XCTAssertEqual(reopened.encoding, .utf16LittleEndian)
        XCTAssertEqual(reopened.content, "let a = 1\nlet b = 2\n")
    }

    func testParseLaunchArgumentsSupportsPathLineColumnAndCLIWrapperIsValidBash() throws {
        let dir = try makeTempDir("m2-t21-cli")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("App.swift")
        try "line1\nline2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = AppDelegate.parseLaunchArguments(["\(fileURL.path):50:12"])
        XCTAssertEqual(parsed.count, 1)
        let target = WorkspaceState.parseExternalURL(parsed[0])
        XCTAssertEqual(target?.url.standardized.path, fileURL.standardized.path)
        XCTAssertEqual(target?.line, 50)
        XCTAssertEqual(target?.column, 12)

        // Verify generated `flash` wrapper script has valid bash syntax (`bash -n`)
        let script = AppDelegate.flashCLIWrapperScript(appBundlePath: "/Applications/SwiftFlash.app")
        let scriptURL = dir.appendingPathComponent("flash")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let check = ProcessRunner.run(executablePath: "/bin/bash", arguments: ["-n", scriptURL.path], timeoutSeconds: 5)
        XCTAssertEqual(check.exitCode, 0, "Generated flash CLI wrapper failed bash -n: \(check.stderr)")
    }

    // MARK: - Task 2.2: Bracket Matching, Invisible Characters & Code Folding

    func testBracketMatcherSkipsStringsAndComments() {
        let code = """
        func demo() {
            let s = "}" // }
            /* } */
            return
        }
        """ as NSString
        let openBraceIdx = code.range(of: "{").location
        let closeBraceIdx = code.length - 1
        let pair = BracketMatcher.matchingPair(in: code, cursorOffset: openBraceIdx + 1)
        XCTAssertEqual(pair?.0, NSRange(location: openBraceIdx, length: 1))
        XCTAssertEqual(pair?.1, NSRange(location: closeBraceIdx, length: 1))

        let reversePair = BracketMatcher.matchingPair(in: code, cursorOffset: closeBraceIdx + 1)
        XCTAssertEqual(reversePair?.0, NSRange(location: openBraceIdx, length: 1))
        XCTAssertEqual(reversePair?.1, NSRange(location: closeBraceIdx, length: 1))
    }

    @MainActor
    func testCodeFoldingAndUnfoldingRestoresLineHeightsSafely() {
        var lines = ["func huge() {"]
        for i in 1...60 {
            lines.append("    let x\(i) = \(i)")
        }
        lines.append("}")
        let source = lines.joined(separator: "\n")

        let tv = FlashTextView(
            string: source,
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
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tv.layoutManager.layoutLines()

        let unfoldedHeight = tv.layoutManager.estimatedHeight()
        let folds = CodeFoldEngine.computeFoldableRanges(in: source as NSString)
        XCTAssertEqual(folds.count, 1)
        XCTAssertEqual(folds[0].startLine, 0)
        XCTAssertEqual(folds[0].endLine, 61)

        let attachment = FoldPlaceholderAttachment(startLine: folds[0].startLine)
        tv.layoutManager.attachments.add(attachment, for: folds[0].foldCharacterRange)
        tv.layoutManager.layoutLines()

        // Interior lines must collapse so total document height shrinks dramatically
        // and visibleLines skips folded interior indices (preventing gutter overlap).
        let foldedHeight = tv.layoutManager.estimatedHeight()
        XCTAssertLessThan(foldedHeight, unfoldedHeight * 0.25)
        let visibleIndicesWhenFolded = Set(tv.layoutManager.visibleLines().map(\.index))
        XCTAssertTrue(visibleIndicesWhenFolded.contains(0))
        XCTAssertFalse(visibleIndicesWhenFolded.contains(5))
        XCTAssertEqual(tv.layoutManager.textLineForIndex(5)?.index, 0)

        // Removing fold restores full document height and interior line visibility
        tv.layoutManager.attachments.remove(atOffset: folds[0].foldCharacterRange.location)
        tv.layoutManager.layoutLines()
        XCTAssertEqual(tv.layoutManager.estimatedHeight(), unfoldedHeight, accuracy: 2.0)
        XCTAssertEqual(tv.layoutManager.textLineForIndex(5)?.index, 5)
        XCTAssertGreaterThan(tv.layoutManager.textLineForIndex(5)?.height ?? 0, 0)

        // Fold again and delete overlapping text: must auto-remove fold and restore heights without crash
        tv.layoutManager.attachments.add(FoldPlaceholderAttachment(startLine: 0), for: folds[0].foldCharacterRange)
        tv.layoutManager.layoutLines()
        XCTAssertLessThan(tv.layoutManager.estimatedHeight(), unfoldedHeight * 0.25)
        tv.replaceCharacters(in: NSRange(location: folds[0].foldCharacterRange.location + 2, length: 10), with: "")
        tv.layoutManager.layoutLines()
        XCTAssertTrue(tv.layoutManager.attachments.allAttachments.isEmpty)
        XCTAssertGreaterThan(tv.layoutManager.estimatedHeight(), unfoldedHeight * 0.8)
        XCTAssertEqual(tv.layoutManager.textLineForIndex(5)?.index, 5)
        XCTAssertGreaterThan(tv.layoutManager.textLineForIndex(5)?.height ?? 0, 0)
    }

    @MainActor
    func testInvisibleCharactersDelegateTogglesCleanly() {
        let delegate = FlashInvisibleCharactersDelegate()
        let r = NSRange(location: 0, length: 1)
        XCTAssertNil(delegate.invisibleStyle(for: 0x0020, at: r, lineRange: r))

        delegate.isEnabled = true
        XCTAssertTrue(delegate.invisibleStyleShouldClearCache())
        XCTAssertNotNil(delegate.invisibleStyle(for: 0x0020, at: r, lineRange: r))
        XCTAssertNotNil(delegate.invisibleStyle(for: 0x0009, at: r, lineRange: r))
        XCTAssertNotNil(delegate.invisibleStyle(for: 0x000A, at: r, lineRange: r))
    }

    // MARK: - Task 2.3: Incremental LSP Sync, F8 Diagnostics, Quick Fix & Rename

    func testLSPIncrementalSyncCodeActionAndRenameProtocolFlow() async throws {
        let dir = try makeTempDir("m2-t23-lsp")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mockScript = dir.appendingPathComponent("mock_lsp.py")
        let logFile = dir.appendingPathComponent("didchange.json")
        let fileURL = dir.appendingPathComponent("Sample.swift")
        try "let oldName = 1\nprint(oldName)\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let pyCode = """
        import json, sys

        log_path = sys.argv[1]
        sample_uri = sys.argv[2]

        def read_msg():
            headers = {}
            while True:
                line = sys.stdin.buffer.readline()
                if not line:
                    return None
                if line in (b"\\r\\n", b"\\n"):
                    break
                k, _, v = line.decode("utf-8").partition(":")
                headers[k.strip().lower()] = v.strip()
            length = int(headers.get("content-length", "0"))
            body = sys.stdin.buffer.read(length)
            return json.loads(body.decode("utf-8"))

        def send_msg(obj):
            raw = json.dumps(obj).encode("utf-8")
            sys.stdout.buffer.write(f"Content-Length: {len(raw)}\\r\\n\\r\\n".encode("utf-8") + raw)
            sys.stdout.buffer.flush()

        while True:
            msg = read_msg()
            if msg is None:
                break
            method = msg.get("method")
            req_id = msg.get("id")
            if method == "initialize":
                send_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "capabilities": {
                            "textDocumentSync": {"openClose": True, "change": 2}
                        }
                    }
                })
            elif method == "textDocument/didChange":
                with open(log_path, "w") as f:
                    json.dump(msg.get("params", {}), f)
            elif method == "textDocument/codeAction":
                send_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": [
                        {
                            "title": "Add import Foundation",
                            "kind": "quickfix",
                            "isPreferred": True,
                            "edit": {
                                "changes": {
                                    sample_uri: [
                                        {
                                            "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}},
                                            "newText": "import Foundation\\n"
                                        }
                                    ]
                                }
                            }
                        }
                    ]
                })
            elif method == "textDocument/prepareRename":
                send_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "range": {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 11}},
                        "placeholder": "oldName"
                    }
                })
            elif method == "textDocument/rename":
                new_name = msg["params"]["newName"]
                send_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "documentChanges": [
                            {
                                "textDocument": {"uri": sample_uri, "version": 1},
                                "edits": [
                                    {
                                        "range": {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 11}},
                                        "newText": new_name
                                    },
                                    {
                                        "range": {"start": {"line": 1, "character": 6}, "end": {"line": 1, "character": 13}},
                                        "newText": new_name
                                    }
                                ]
                            }
                        ]
                    }
                })
        """
        try pyCode.write(to: mockScript, atomically: true, encoding: .utf8)

        let conn = try LSPServerConnection(
            serverID: "mock-incremental",
            executablePath: "/usr/bin/python3",
            arguments: [mockScript.path, logFile.path, fileURL.absoluteString],
            workspaceRoot: dir
        )
        defer { conn.shutdownNow() }

        try await conn.initialize()
        XCTAssertTrue(conn.supportsIncrementalSync)
        XCTAssertEqual(conn.textDocumentSyncKind, .incremental)

        conn.didOpen(url: fileURL, languageID: "swift", version: 1, text: "let oldName = 1\nprint(oldName)\n")
        conn.didChangeIncremental(
            url: fileURL,
            version: 2,
            changes: [
                LSPContentChangeEvent(
                    range: LSPRange(start: LSPPosition(line: 0, character: 14), end: LSPPosition(line: 0, character: 15)),
                    text: "42"
                )
            ]
        )

        let actions = try await conn.codeAction(
            url: fileURL,
            range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 3)),
            diagnostics: []
        )
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions[0].title, "Add import Foundation")
        XCTAssertTrue(actions[0].isPreferred)

        let prep = try await conn.prepareRename(url: fileURL, line: 0, character: 5)
        XCTAssertEqual(prep?.placeholder, "oldName")

        let renameEdit = try await conn.rename(url: fileURL, line: 0, character: 5, newName: "newName")
        XCTAssertEqual(renameEdit?.changesByURI[fileURL.absoluteString]?.count, 2)

        // Confirm the incremental didChange carried a range object (not a full-document dump)
        let loggedData = try Data(contentsOf: logFile)
        let loggedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: loggedData) as? [String: Any])
        let contentChanges = try XCTUnwrap(loggedJSON["contentChanges"] as? [[String: Any]])
        XCTAssertEqual(contentChanges.count, 1)
        XCTAssertNotNil(contentChanges[0]["range"])
        XCTAssertEqual(contentChanges[0]["text"] as? String, "42")
    }

    @MainActor
    func testApplyWorkspaceEditPreservesOpenTabUndoAndUnopenedEncoding() throws {
        let dir = try makeTempDir("m2-t23-apply")
        defer { try? FileManager.default.removeItem(at: dir) }

        let openURL = dir.appendingPathComponent("Open.swift")
        let closedURL = dir.appendingPathComponent("Closed.strings")
        try "let oldName = 1\nprint(oldName)\n".write(to: openURL, atomically: true, encoding: .utf8)
        let closedBytes = try XCTUnwrap(WorkspaceState.encodeText("\"oldName\" = \"val\";\n", encoding: .utf16LittleEndian))
        try closedBytes.write(to: closedURL)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: openURL)
        let openTab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "Open.swift" }))

        let container = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        container.syncWithTab(openTab)
        var handlers = EditorPaneHandlers()
        handlers.applyTextEdits = { [weak container] tabID, edits in
            container?.applyLSPTextEdits(tabID: tabID, edits: edits) ?? false
        }
        ws.registerEditorHandlers(handlers, for: .primary)

        let edit = LSPWorkspaceEdit(changesByURI: [
            openURL.absoluteString: [
                LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 11)), newText: "renamed"),
                LSPTextEdit(range: LSPRange(start: LSPPosition(line: 1, character: 6), end: LSPPosition(line: 1, character: 13)), newText: "renamed")
            ],
            closedURL.absoluteString: [
                LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 8)), newText: "renamed")
            ]
        ])

        let touched = ws.applyWorkspaceEdit(edit, description: "Rename")
        XCTAssertEqual(touched, 2)
        XCTAssertEqual(container.textView.string, "let renamed = 1\nprint(renamed)\n")

        // Single Cmd+Z undo must revert both edits in the open editor atomically
        container.textView._undoManager?.undo()
        XCTAssertEqual(container.textView.string, "let oldName = 1\nprint(oldName)\n")

        // Unopened UTF-16 LE file on disk must preserve BOM + updated content
        let diskBytes = try Data(contentsOf: closedURL)
        XCTAssertEqual(Array(diskBytes.prefix(2)), [0xFF, 0xFE])
        XCTAssertEqual(WorkspaceState.decodeTextFile(diskBytes), "\"renamed\" = \"val\";\n")
    }

    @MainActor
    func testJumpToDiagnosticCyclesForwardAndBackward() throws {
        let dir = try makeTempDir("m2-t23-diag")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Diag.swift")
        try "line1\nline2\nline3\nline4\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: fileURL)

        let d1 = LSPDiagnostic(
            range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 5)),
            severity: .warning,
            code: nil,
            source: "swift",
            message: "First warning"
        )
        let d2 = LSPDiagnostic(
            range: LSPRange(start: LSPPosition(line: 2, character: 0), end: LSPPosition(line: 2, character: 5)),
            severity: .error,
            code: nil,
            source: "swift",
            message: "Second error"
        )
        ws.diagnosticsByFile[fileURL.standardized.path] = [d1, d2]

        var shownMessages: [String] = []
        var handlers = EditorPaneHandlers()
        handlers.showDiagnosticPopover = { diag in
            shownMessages.append(diag.message)
        }
        ws.registerEditorHandlers(handlers, for: .primary)

        ws.editorStatus.cursorLine = 1
        ws.editorStatus.cursorColumn = 1
        let firstJump = ws.jumpToDiagnostic(next: true)
        XCTAssertEqual(firstJump?.diagnostic.message, "Second error")
        XCTAssertEqual(shownMessages.last, "Second error")

        // Simulate cursor now at line 3 and jump backward to d1
        ws.editorStatus.cursorLine = 3
        ws.editorStatus.cursorColumn = 1
        let prevJump = ws.jumpToDiagnostic(next: false)
        XCTAssertEqual(prevJump?.diagnostic.message, "First warning")
        XCTAssertEqual(shownMessages.last, "First warning")
    }

    // MARK: - Task 2.4: PTY Cmd+Click Wrapped Paths & Editor Render Caching

    func testVT100LogicalLineTextStitchesSoftWrappedFilePathForCmdClick() throws {
        let dir = try makeTempDir("m2-t24-pty-click")
        defer { try? FileManager.default.removeItem(at: dir) }

        let subDir = dir.appendingPathComponent("Sources/DeepModule", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let targetFile = subDir.appendingPathComponent("VeryLongControllerName.swift")
        try "let ok = true\n".write(to: targetFile, atomically: true, encoding: .utf8)

        // 24-column terminal forces the relative path + :42:7 error to wrap across multiple rows
        let emu = VT100TerminalEmulator(cols: 24, rows: 8)
        emu.feed(string: "Sources/DeepModule/VeryLongControllerName.swift:42:7: error: fail\r\n")

        let stitched = emu.logicalLineText(atCombinedRow: 1)
        let parsed = OutputLocationParser.parseLocation(from: stitched, workspaceRoot: dir)
        XCTAssertEqual(parsed?.url.standardized.path, targetFile.standardized.path)
        XCTAssertEqual(parsed?.line, 42)
        XCTAssertEqual(parsed?.column, 7)
    }

    func testCompletionIdentifierCacheKeyStaysStableWhileTypingCurrentWord() {
        let doc1 = "let alphaValue = 1\nlet beta = al\nfunc gamma() {}\n"
        let doc2 = "let alphaValue = 1\nlet beta = alp\nfunc gamma() {}\n"
        let doc3 = "let alphaValue = 1\nlet beta = alph\nfunc gamma() {}\n"

        let r1 = (doc1 as NSString).range(of: "al", options: .backwards)
        let r2 = (doc2 as NSString).range(of: "alp", options: .backwards)
        let r3 = (doc3 as NSString).range(of: "alph", options: .backwards)

        let k1 = LocalCompletionProvider.identifierCacheKey(for: doc1, language: .swift, excludingRange: r1)
        let k2 = LocalCompletionProvider.identifierCacheKey(for: doc2, language: .swift, excludingRange: r2)
        let k3 = LocalCompletionProvider.identifierCacheKey(for: doc3, language: .swift, excludingRange: r3)
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k2, k3)
    }

    @MainActor
    func testViewportHighlightCacheSkipsAlreadyHighlightedRegion() async throws {
        let covered = IndexSet(integersIn: 0..<500)
        XCTAssertNil(HighPerformanceEditorContainerView.uncoveredBoundingRange(in: NSRange(location: 50, length: 200), covered: covered))
        XCTAssertEqual(
            HighPerformanceEditorContainerView.uncoveredBoundingRange(in: NSRange(location: 400, length: 200), covered: covered),
            NSRange(location: 500, length: 100)
        )

        let dir = try makeTempDir("m2-t24-hl-cache")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("Cache.swift")
        try "func hello() -> Int {\n    return 42\n}\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let ws = WorkspaceState(initialURL: dir, userDefaults: makeIsolatedDefaults(), restoreLastProjectIfNil: false)
        ws.openFile(url: fileURL)
        let tab = try XCTUnwrap(ws.openTabs.first)

        let container = HighPerformanceEditorContainerView(workspace: ws, pane: .primary)
        container.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        container.syncWithTab(tab)
        try await Task.sleep(nanoseconds: 80_000_000)

        let countAfterFirstHighlight = container.viewportHighlightApplyCount
        XCTAssertGreaterThanOrEqual(countAfterFirstHighlight, 1)

        // Triggering viewport highlight again over the exact same range must be a zero-write no-op
        container.scheduleViewportHighlight(debounceMs: 0)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(container.viewportHighlightApplyCount, countAfterFirstHighlight)
    }
}
