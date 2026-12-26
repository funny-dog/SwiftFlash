import AppKit
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import SwiftFlash

final class Batch5LSPPluginOptTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "dev.swiftflash.tests.b5.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeZipArchive(of directory: URL, to destinationZip: URL) throws {
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--keepParent", directory.path, destinationZip.path],
            timeoutSeconds: 30
        )
        XCTAssertEqual(res.exitCode, 0, "Failed to create zip archive: \(res.stderr)")
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 1. LSP Request Preamble Dedup (Offline Mock LSP)

    private struct LoggedLSPEvent: Decodable {
        let method: String
        let uri: String?
        let version: Int?
        let text: String?
    }

    private struct MockLSPEnv {
        let baseDir: URL
        let logURL: URL
        let languagesJSONURL: URL
        let serverID: String
        let fileExtension: String

        func readEvents() -> [LoggedLSPEvent] {
            guard let data = try? Data(contentsOf: logURL),
                  let raw = String(data: data, encoding: .utf8) else {
                return []
            }
            let decoder = JSONDecoder()
            return raw.split(separator: "\n").compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(LoggedLSPEvent.self, from: lineData)
            }
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: baseDir)
        }
    }

    @MainActor
    private func setupMockLSP(
        renamePrepareProvider: Bool,
        renameProvider: Bool = true,
        declarationProvider: Bool = false,
        rangeFormattingProvider: Bool = false,
        documentHighlightProvider: Bool = true
    ) async throws -> MockLSPEnv {
        let baseDir = try makeTempDir(prefix: "sf-b5-mocklsp")
        let scriptURL = baseDir.appendingPathComponent("mock_b5_lsp.py")
        let logURL = baseDir.appendingPathComponent("events.jsonl")
        let languagesJSONURL = baseDir.appendingPathComponent("languages.json")
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let langID = "mockb5\(suffix)"
        let serverID = "custom-\(langID)"
        let ext = "mb5\(suffix)"

        let renameCap = renameProvider
            ? (renamePrepareProvider ? "{\"prepareProvider\": True}" : "True")
            : "False"
        let declCap = declarationProvider ? "True" : "False"
        let rangeFmtCap = rangeFormattingProvider ? "True" : "False"
        let highlightCap = documentHighlightProvider ? "True" : "False"

        let script = """
        import json, os, sys

        log_path = sys.argv[1]
        docs = {}

        def append_event(ev):
            line = (json.dumps(ev) + "\\n").encode("utf-8")
            fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)

        def read_msg():
            headers = {}
            while True:
                line = sys.stdin.buffer.readline()
                if not line:
                    return None
                if line in (b"\\r\\n", b"\\n"):
                    break
                k, v = line.decode("utf-8", "replace").split(":", 1)
                headers[k.strip().lower()] = v.strip()
            n = int(headers.get("content-length", "0"))
            if n <= 0:
                return None
            return json.loads(sys.stdin.buffer.read(n).decode("utf-8"))

        def write_msg(obj):
            body = json.dumps(obj).encode("utf-8")
            sys.stdout.buffer.write(f"Content-Length: {len(body)}\\r\\n\\r\\n".encode("ascii") + body)
            sys.stdout.buffer.flush()

        while True:
            msg = read_msg()
            if msg is None:
                break
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}

            if method == "initialize":
                append_event({"method": "initialize"})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "capabilities": {
                            "textDocumentSync": 1,
                            "hoverProvider": True,
                            "completionProvider": {"triggerCharacters": ["."]},
                            "definitionProvider": True,
                            "declarationProvider": \(declCap),
                            "referencesProvider": True,
                            "documentSymbolProvider": True,
                            "documentHighlightProvider": \(highlightCap),
                            "documentFormattingProvider": True,
                            "documentRangeFormattingProvider": \(rangeFmtCap),
                            "signatureHelpProvider": {"triggerCharacters": ["("]},
                            "renameProvider": \(renameCap)
                        }
                    }
                })
            elif method == "textDocument/didOpen":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                docs[uri] = td.get("text", "")
                append_event({"method": method, "uri": uri, "version": td.get("version"), "text": td.get("text")})
            elif method == "textDocument/didChange":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                changes = params.get("contentChanges") or []
                text = changes[-1].get("text", "") if changes else ""
                docs[uri] = text
                append_event({"method": method, "uri": uri, "version": td.get("version"), "text": text})
            elif method == "textDocument/hover":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"contents": {"kind": "plaintext", "value": "buf:" + docs.get(uri, "")}}
                })
            elif method == "textDocument/completion":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                items = [{"label": "alpha", "kind": 6}] if "nonempty" in docs.get(uri, "") else []
                write_msg({"jsonrpc": "2.0", "id": req_id, "result": {"isIncomplete": False, "items": items}})
            elif method == "textDocument/definition":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": [{"uri": uri, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 4}}}]
                })
            elif method == "textDocument/documentHighlight":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "kind": 1}]
                })
            elif method == "textDocument/signatureHelp":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"signatures": [{"label": "fn(x: Int)"}], "activeSignature": 0, "activeParameter": 0}
                })
            elif method == "textDocument/prepareRename":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "placeholder": "foo"}
                })
            elif method == "textDocument/rename":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                new_name = params.get("newName", "bar")
                append_event({"method": method, "uri": uri})
                write_msg({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"changes": {uri: [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "newText": new_name}]}}
                })
            elif method == "shutdown":
                write_msg({"jsonrpc": "2.0", "id": req_id, "result": None})
            elif method == "exit":
                break
            elif req_id is not None:
                write_msg({"jsonrpc": "2.0", "id": req_id, "result": None})
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let langsJSON: [String: Any] = [
            "languages": [[
                "id": langID,
                "name": "MockB5",
                "extensions": [ext],
                "lsp": [
                    "id": serverID,
                    "displayName": "MockB5 LSP",
                    "command": "/usr/bin/python3",
                    "args": [scriptURL.path, logURL.path]
                ]
            ]]
        ]
        let langsData = try JSONSerialization.data(withJSONObject: langsJSON, options: [.prettyPrinted])
        try langsData.write(to: languagesJSONURL)
        LSPManager.shared.shutdownAll()
        XCTAssertTrue(CustomLanguageRegistry.shared.reload(from: languagesJSONURL))
        await LSPManager.shared.refreshStatusesAsync()

        return MockLSPEnv(
            baseDir: baseDir,
            logURL: logURL,
            languagesJSONURL: languagesJSONURL,
            serverID: serverID,
            fileExtension: ext
        )
    }

    @MainActor
    func testLSPRequestPreamblePreservesCapabilitiesVersionsAndSessionBoundaries() async throws {
        let env = try await setupMockLSP(
            renamePrepareProvider: false,
            renameProvider: true,
            declarationProvider: false,
            rangeFormattingProvider: false,
            documentHighlightProvider: true
        )
        let manager = LSPManager.shared
        let workspaceRoot = try makeTempDir(prefix: "sf-b5-ws")
        let fileURL = workspaceRoot.appendingPathComponent("sample.\(env.fileExtension)")
        try "let nonempty = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        defer {
            manager.shutdownWorkspaceSessions(for: workspaceRoot)
            CustomLanguageRegistry.shared.resetToEmpty()
            env.cleanup()
            try? FileManager.default.removeItem(at: workspaceRoot)
        }

        // 1. Active-session-only requests MUST NOT auto-start a server when idle.
        let idleHighlights = await manager.requestDocumentHighlights(
            url: fileURL,
            language: .plainText,
            content: "let nonempty = 1\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertTrue(idleHighlights.isEmpty)
        let idleSig = await manager.requestSignatureHelp(
            url: fileURL,
            language: .plainText,
            content: "let nonempty = 1\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertNil(idleSig)
        XCTAssertFalse(manager.hasActiveServer(id: env.serverID, workspaceRoot: workspaceRoot))
        XCTAssertTrue(env.readEvents().isEmpty, "Active-session-only requests must not launch server")

        // 2. Auto-start navigation for unsupported capability (declarationProvider = false)
        // returns .failure(.unsupported) with session metadata and does NOT prematurely open document.
        let unsupportedDecl = await manager.requestNavigation(
            kind: .declaration,
            url: fileURL,
            language: .plainText,
            content: "let nonempty = 1\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertNotNil(unsupportedDecl)
        XCTAssertEqual(unsupportedDecl?.workspaceRoot, workspaceRoot)
        if case .failure(.unsupported) = unsupportedDecl?.outcome {
            // expected
        } else {
            XCTFail("Expected .failure(.unsupported), got \(String(describing: unsupportedDecl?.outcome))")
        }
        XCTAssertNil(unsupportedDecl?.documentVersion, "Unsupported capability must return before flushing didOpen")
        XCTAssertFalse(env.readEvents().contains { $0.method == "textDocument/didOpen" })

        // 3. Supported navigation (definitionProvider = true) flushes didOpen and reports version 1.
        let defResult = await manager.requestNavigation(
            kind: .definition,
            url: fileURL,
            language: .plainText,
            content: "let nonempty = 1\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(defResult?.documentVersion, 1)
        if case .success(let locs) = defResult?.outcome {
            XCTAssertEqual(locs.count, 1)
        } else {
            XCTFail("Expected definition success, got \(String(describing: defResult?.outcome))")
        }

        // 4. Completion list returns .success when non-empty and .empty when empty, with incrementing version.
        let compNonEmpty = await manager.requestCompletionList(
            url: fileURL,
            language: .plainText,
            content: "let nonempty = 1\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(compNonEmpty?.documentVersion, 1)
        if case .success(let list) = compNonEmpty?.outcome {
            XCTAssertEqual(list.items.map(\.label), ["alpha"])
        } else {
            XCTFail("Expected completion success")
        }

        let compEmpty = await manager.requestCompletionList(
            url: fileURL,
            language: .plainText,
            content: "let blank = 2\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(compEmpty?.documentVersion, 2)
        if case .empty = compEmpty?.outcome {
            // expected
        } else {
            XCTFail("Expected .empty completion outcome, got \(String(describing: compEmpty?.outcome))")
        }

        // 5. Outcome requests preserve distinct capability & prepareRename semantics:
        //    - documentRangeFormattingProvider == false -> .failure(.unsupported)
        //    - renameProvider == true && renamePrepareProvider == false -> .empty (NOT .unsupported)
        let rangeFmt = await manager.requestRangeFormattingOutcome(
            url: fileURL,
            language: .plainText,
            content: "let blank = 2\n",
            range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 3)),
            workspaceRoot: workspaceRoot
        )
        if case .failure(.unsupported) = rangeFmt {
            // expected
        } else {
            XCTFail("Expected unsupported range formatting, got \(rangeFmt)")
        }

        let prepOutcome = await manager.requestPrepareRenameOutcome(
            url: fileURL,
            language: .plainText,
            content: "let blank = 2\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        if case .empty = prepOutcome {
            // expected when renameProvider == true and renamePrepareProvider == false
        } else {
            XCTFail("Expected .empty when prepareProvider is false, got \(prepOutcome)")
        }

        let renameOutcome = await manager.requestRenameOutcome(
            url: fileURL,
            language: .plainText,
            content: "let blank = 2\n",
            line: 0,
            character: 4,
            newName: "renamed",
            workspaceRoot: workspaceRoot
        )
        if case .success(let edit) = renameOutcome {
            XCTAssertFalse(edit.isEmpty)
        } else {
            XCTFail("Expected rename success, got \(renameOutcome)")
        }

        // 6. Simple auto-start request (hover) syncs latest content before querying.
        let hover = await manager.requestHover(
            url: fileURL,
            language: .plainText,
            content: "let synced = 99\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(hover?.contents, "buf:let synced = 99")

        // 7. Once session is initialized, active-session-only requests succeed.
        let activeHighlights = await manager.requestDocumentHighlights(
            url: fileURL,
            language: .plainText,
            content: "let synced = 99\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(activeHighlights.count, 1)

        let activeSig = await manager.requestSignatureHelp(
            url: fileURL,
            language: .plainText,
            content: "let synced = 99\n",
            line: 0,
            character: 4,
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(activeSig?.signatures.first?.label, "fn(x: Int)")
    }

    @MainActor
    func testLSPRuntimeStateHandlesDisabledAndNotInstalledCleanly() throws {
        let manager = LSPManager.shared
        let ws = try makeTempDir(prefix: "sf-b5-state")
        let fakeID = "nonexistent-lsp-\(UUID().uuidString)"
        defer {
            manager.setServerEnabled(id: fakeID, enabled: true, workspaceRoot: ws)
            try? FileManager.default.removeItem(at: ws)
        }

        XCTAssertEqual(manager.runtimeState(forServerID: fakeID, workspaceRoot: ws), .notInstalled)
        manager.setServerEnabled(id: fakeID, enabled: false, workspaceRoot: ws)
        XCTAssertEqual(manager.runtimeState(forServerID: fakeID, workspaceRoot: ws), .disabled)
        manager.setServerEnabled(id: fakeID, enabled: true, workspaceRoot: ws)
        XCTAssertEqual(manager.runtimeState(forServerID: fakeID, workspaceRoot: ws), .notInstalled)
    }

    // MARK: - 2. Modal Keyboard Monitor & Header Task Menu Dedup

    @MainActor
    func testModalListKeyboardMonitorActionAndWindowBoundaries() {
        // Key actions match CommandPaletteModalView & SymbolOutlineModalView semantics
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 53, selectedIndex: 2, itemCount: 5), .dismiss)
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 125, selectedIndex: 0, itemCount: 3), .moveSelection(1))
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 125, selectedIndex: 2, itemCount: 3), .moveSelection(2))
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 126, selectedIndex: 2, itemCount: 3), .moveSelection(1))
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 126, selectedIndex: 0, itemCount: 3), .moveSelection(0))
        // Empty list still consumes Up/Down without moving selection out of bounds
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 125, selectedIndex: 0, itemCount: 0), .consumeNoOp)
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 126, selectedIndex: 0, itemCount: 0), .consumeNoOp)
        // Other keys pass through
        XCTAssertEqual(ModalListKeyboardMonitor.action(forKeyCode: 36, selectedIndex: 0, itemCount: 3), .passThrough)

        // Independent window event boundaries and IME composition protection
        let winA = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let winB = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertTrue(
            ModalListKeyboardMonitor.shouldHandleKeyEvent(
                eventWindow: winA,
                hostWindow: winA,
                isHostKeyWindow: true,
                hasActiveMarkedText: false
            )
        )
        XCTAssertFalse(
            ModalListKeyboardMonitor.shouldHandleKeyEvent(
                eventWindow: winB,
                hostWindow: winA,
                isHostKeyWindow: true,
                hasActiveMarkedText: false
            ),
            "Events from another window must not be hijacked"
        )
        XCTAssertFalse(
            ModalListKeyboardMonitor.shouldHandleKeyEvent(
                eventWindow: winA,
                hostWindow: winA,
                isHostKeyWindow: false,
                hasActiveMarkedText: false
            ),
            "Non-key host window must ignore key events"
        )
        XCTAssertFalse(
            ModalListKeyboardMonitor.shouldHandleKeyEvent(
                eventWindow: winA,
                hostWindow: winA,
                isHostKeyWindow: true,
                hasActiveMarkedText: true
            ),
            "Active IME marked text must not be intercepted"
        )
        XCTAssertFalse(
            ModalListKeyboardMonitor.shouldHandleKeyEvent(
                eventWindow: winA,
                hostWindow: nil,
                isHostKeyWindow: true,
                hasActiveMarkedText: false
            )
        )
    }

    @MainActor
    func testHeaderTaskMenuPartitionPreservesSwiftPMTargetsAndGeneralTasksOrder() {
        let tasks: [ProjectTask] = [
            ProjectTask(id: "npm-dev", name: "dev", command: "npm run dev", kind: .run, sourceLabel: "package.json"),
            ProjectTask(id: "spm-exec-App", name: "App", command: "swift run App", kind: .run, sourceLabel: "SwiftPM"),
            ProjectTask(id: "custom-lint", name: "lint", command: "swiftlint", kind: .custom, sourceLabel: "tasks.json"),
            ProjectTask(id: "spm-test-AppTests", name: "AppTests", command: "swift test --filter AppTests", kind: .test, sourceLabel: "SwiftPM"),
            ProjectTask(id: "spm-build", name: "Build", command: "swift build", kind: .build, sourceLabel: "SwiftPM")
        ]

        let partitioned = HeaderTaskMenuPartition.partition(tasks)
        XCTAssertEqual(partitioned.targetTasks.map(\.id), ["spm-exec-App", "spm-test-AppTests"])
        XCTAssertEqual(partitioned.generalTasks.map(\.id), ["npm-dev", "custom-lint", "spm-build"])

        // Verify shared SwiftUI menu content constructs cleanly with callback
        var ranTaskIDs: [String] = []
        let menuView = HeaderTaskMenuContent(
            detectedTasks: tasks,
            selectedTaskID: "spm-exec-App",
            onRunTask: { ranTaskIDs.append($0.id) }
        )
        XCTAssertEqual(menuView.selectedTaskID, "spm-exec-App")
        menuView.onRunTask(tasks[1])
        XCTAssertEqual(ranTaskIDs, ["spm-exec-App"])
    }

    // MARK: - 3. Plugin Install Dedup (Offline Archive, Rollback, Error Recording & Theme Strategy)

    @MainActor
    func testPluginInstallSharedFinalizationAndErrorRecordingBoundaries() async throws {
        let root = try makeTempDir(prefix: "sf-b5-plugins")
        let work = try makeTempDir(prefix: "sf-b5-pkg")
        let (defaults, suite) = makeIsolatedDefaults()
        let prevLang = LocalizationManager.shared.selectedLanguagePluginID
        let prevThemePluginID = ThemeManager.shared.activeThemePluginID
        let prevThemeID = ThemeManager.shared.currentThemeID
        defer {
            LocalizationManager.shared.selectLanguagePlugin(id: prevLang)
            if let prevThemePluginID {
                ThemeManager.shared.selectPluginTheme(pluginID: prevThemePluginID)
            } else {
                ThemeManager.shared.selectBuiltInTheme(prevThemeID)
            }
            defaults.removePersistentDomain(forName: suite)
            CustomLanguageRegistry.shared.resetToEmpty()
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: work)
        }

        let manager = PluginManager(pluginsDirectory: root, userDefaults: defaults)

        // Build a valid v1 theme plugin archive
        let themeID = "com.test.b5.theme"
        let pkgV1 = work.appendingPathComponent(themeID, isDirectory: true)
        try FileManager.default.createDirectory(at: pkgV1, withIntermediateDirectories: true)
        let manifestV1 = """
        {"schemaVersion":1,"id":"\(themeID)","name":"B5 Theme","version":"1.0.0","type":"theme","contributes":{"theme":{"displayName":"B5 Theme","themeFile":"theme.json","isDark":true}}}
        """
        let themeJSON = """
        {"name":"B5 Theme","isDark":true,"colors":{"background":"#1e1e1e","sidebarBackground":"#252526","tabBarBackground":"#2d2d2d","statusBarBackground":"#007acc","border":"#3c3c3c","primaryText":"#d4d4d4","secondaryText":"#9d9d9d","mutedText":"#6e6e6e","selectionBackground":"#264f78","cursor":"#aeafad","keyword":"#569cd6","string":"#ce9178","comment":"#6a9955","number":"#b5cea8","typeName":"#4ec9b0","function":"#dcdcaa","attribute":"#9cdcfe"}}
        """
        try manifestV1.write(to: pkgV1.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try themeJSON.write(to: pkgV1.appendingPathComponent("theme.json"), atomically: true, encoding: .utf8)
        let zipV1 = work.appendingPathComponent("theme-v1.zip")
        try makeZipArchive(of: pkgV1, to: zipV1)
        let zipV1Data = try Data(contentsOf: zipV1)
        let zipV1SHA = sha256Hex(zipV1Data)

        // 1. Local install with wrong checksum sets pluginErrors[id] but leaves registryError untouched.
        let badSHA = manager.installPluginArchiveData(zipV1Data, expectedID: themeID, expectedSHA256: "0000")
        if case .failure(.checksumMismatch) = badSHA {
            // expected
        } else {
            XCTFail("Expected checksumMismatch, got \(badSHA)")
        }
        XCTAssertNotNil(manager.pluginErrors[themeID])
        XCTAssertNil(manager.registryError, "Local archive install must not overwrite registryError")

        // 2. Local install with matching checksum succeeds, clears pluginErrors[id],
        //    and does NOT auto-select the theme (preserves local vs remote theme strategy).
        let okV1 = manager.installPluginArchiveData(zipV1Data, expectedID: themeID, expectedSHA256: zipV1SHA)
        XCTAssertEqual(try okV1.get().version, "1.0.0")
        XCTAssertNil(manager.pluginErrors[themeID])
        XCTAssertEqual(manager.installedPlugin(id: themeID)?.manifest.version, "1.0.0")
        XCTAssertEqual(ThemeManager.shared.activeThemePluginID, prevThemePluginID)

        // 3. Corrupt upgrade preserves v1.0.0 and records error in pluginErrors[id].
        let corruptUpgrade = manager.installPluginArchiveData(Data("corrupt".utf8), expectedID: themeID)
        if case .failure = corruptUpgrade {
            // expected
        } else {
            XCTFail("Corrupt upgrade must fail")
        }
        XCTAssertEqual(manager.installedPlugin(id: themeID)?.manifest.version, "1.0.0")
        XCTAssertNotNil(manager.pluginErrors[themeID])
        XCTAssertNil(manager.registryError)

        // 4. Shared post-install finalizer re-enables a disabled language pack and clears prior error.
        let langID = "com.test.b5.lang"
        let langPkg = work.appendingPathComponent(langID, isDirectory: true)
        try FileManager.default.createDirectory(at: langPkg, withIntermediateDirectories: true)
        let langManifest = """
        {"schemaVersion":1,"id":"\(langID)","name":"B5 Lang","version":"1.0.0","type":"language","contributes":{"localization":{"languageCode":"zh-CN","nativeName":"B5 中文","stringsFile":"strings.json"}}}
        """
        try langManifest.write(to: langPkg.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: langPkg.appendingPathComponent("strings.json"), atomically: true, encoding: .utf8)
        let langZip = work.appendingPathComponent("lang-v1.zip")
        try makeZipArchive(of: langPkg, to: langZip)
        let langZipData = try Data(contentsOf: langZip)

        let langInstall1 = manager.installPluginArchiveData(langZipData, expectedID: langID, activateIfLanguage: true)
        XCTAssertEqual(try langInstall1.get().id, langID)
        XCTAssertEqual(LocalizationManager.shared.selectedLanguagePluginID, langID)
        manager.setPluginEnabled(id: langID, enabled: false)
        XCTAssertFalse(manager.isPluginEnabled(id: langID))
        let langInstall2 = manager.installPluginArchiveData(langZipData, expectedID: langID, activateIfLanguage: true)
        XCTAssertEqual(try langInstall2.get().id, langID)
        XCTAssertTrue(manager.isPluginEnabled(id: langID))
        XCTAssertEqual(LocalizationManager.shared.selectedLanguagePluginID, langID)

        // 5. Remote install validation differences preserved (offline — rejected before any network call):
        //    a) Invalid plugin ID sets registryError ONLY (not pluginErrors[id]).
        let invalidIDEntry = RemotePluginEntry(
            id: "../escape",
            name: "Bad",
            englishName: nil,
            description: nil,
            version: "1.0.0",
            author: nil,
            type: .syntax,
            languageCode: nil,
            nativeName: nil,
            minAppVersion: nil,
            archiveURL: "https://example.invalid/bad.zip",
            manifestURL: nil,
            sha256: zipV1SHA
        )
        let invalidIDOK = await manager.installPlugin(invalidIDEntry)
        XCTAssertFalse(invalidIDOK)
        XCTAssertNotNil(manager.registryError)
        XCTAssertNil(manager.pluginErrors["../escape"])

        //    b) Missing SHA-256 on remote entry fails with missingChecksum and sets BOTH registryError & pluginErrors[id].
        let missingSHAEntry = RemotePluginEntry(
            id: "com.test.b5.remote",
            name: "Remote",
            englishName: nil,
            description: nil,
            version: "1.0.0",
            author: nil,
            type: .syntax,
            languageCode: nil,
            nativeName: nil,
            minAppVersion: nil,
            archiveURL: "https://example.invalid/remote.zip",
            manifestURL: nil,
            sha256: "   "
        )
        let missingSHAOK = await manager.installPlugin(missingSHAEntry)
        XCTAssertFalse(missingSHAOK)
        XCTAssertTrue(manager.registryError?.contains("SHA-256") == true)
        XCTAssertEqual(manager.pluginErrors["com.test.b5.remote"], manager.registryError)

        //    c) Non-HTTPS URL on remote entry fails before network I/O and sets BOTH registryError & pluginErrors[id].
        let httpEntry = RemotePluginEntry(
            id: "com.test.b5.http",
            name: "HTTP",
            englishName: nil,
            description: nil,
            version: "1.0.0",
            author: nil,
            type: .syntax,
            languageCode: nil,
            nativeName: nil,
            minAppVersion: nil,
            archiveURL: "http://example.invalid/plugin.zip",
            manifestURL: nil,
            sha256: zipV1SHA
        )
        let httpOK = await manager.installPlugin(httpEntry)
        XCTAssertFalse(httpOK)
        XCTAssertTrue(manager.registryError?.contains("Invalid URL") == true)
        XCTAssertEqual(manager.pluginErrors["com.test.b5.http"], manager.registryError)
    }
}
