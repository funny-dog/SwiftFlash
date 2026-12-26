import Foundation
import XCTest
@testable import SwiftFlash

final class Batch4LSPMultiWindowTests: XCTestCase {

    // MARK: - Offline Mock LSP Server Harness

    private struct LoggedLSPEvent: Decodable {
        let pid: Int
        let rootUri: String?
        let method: String
        let uri: String?
        let version: Int?
        let text: String?
        let changes: [LoggedContentChange]?
    }

    private struct LoggedContentChange: Decodable {
        let text: String
        let hasRange: Bool
    }

    private struct MockLSPEnvironment {
        let baseDir: URL
        let scriptURL: URL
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

        func events(forRoot root: URL, method: String? = nil) -> [LoggedLSPEvent] {
            let expectedRootURI = LSPTextUtilities.uriString(for: root)
            return readEvents().filter { ev in
                ev.rootUri == expectedRootURI && (method == nil || ev.method == method)
            }
        }

        @MainActor
        func waitForEvents(
            timeout: TimeInterval = 2.0,
            predicate: ([LoggedLSPEvent]) -> Bool
        ) async -> [LoggedLSPEvent] {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let current = readEvents()
                if predicate(current) {
                    return current
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            return readEvents()
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: baseDir)
        }
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func setupMockLSP() throws -> MockLSPEnvironment {
        let baseDir = try makeTempDir(prefix: "sf-b4-mocklsp")
        let scriptURL = baseDir.appendingPathComponent("mock_multiwin_lsp.py")
        let logURL = baseDir.appendingPathComponent("events.jsonl")
        let languagesJSONURL = baseDir.appendingPathComponent("languages.json")
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let langID = "mockb4\(suffix)"
        let serverID = "custom-\(langID)"
        let ext = "mb4\(suffix)"

        let script = """
        import json, os, sys

        log_path = sys.argv[1]
        pid = os.getpid()
        root_uri = None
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

        def send_msg(obj):
            body = json.dumps(obj).encode("utf-8")
            sys.stdout.buffer.write(f"Content-Length: {len(body)}\\r\\n\\r\\n".encode("ascii") + body)
            sys.stdout.buffer.flush()

        while True:
            msg = read_msg()
            if msg is None:
                break
            mid = msg.get("id")
            method = msg.get("method")
            params = msg.get("params") or {}

            if method == "initialize":
                root_uri = params.get("rootUri")
                append_event({"pid": pid, "rootUri": root_uri, "method": method})
                send_msg({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "capabilities": {
                            "textDocumentSync": 2,
                            "hoverProvider": True,
                            "definitionProvider": True
                        }
                    }
                })
            elif method == "textDocument/didOpen":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                ver = td.get("version")
                text = td.get("text")
                docs[uri] = (ver, text)
                append_event({
                    "pid": pid,
                    "rootUri": root_uri,
                    "method": method,
                    "uri": uri,
                    "version": ver,
                    "text": text
                })
            elif method == "textDocument/didChange":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                ver = td.get("version")
                raw_changes = params.get("contentChanges") or []
                logged_changes = [
                    {"text": c.get("text", ""), "hasRange": ("range" in c and c["range"] is not None)}
                    for c in raw_changes
                ]
                last_text = docs.get(uri, (0, ""))[1]
                for c in raw_changes:
                    if "range" not in c or c["range"] is None:
                        last_text = c.get("text", "")
                docs[uri] = (ver, last_text)
                append_event({
                    "pid": pid,
                    "rootUri": root_uri,
                    "method": method,
                    "uri": uri,
                    "version": ver,
                    "text": last_text,
                    "changes": logged_changes
                })
            elif method == "textDocument/didSave":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                text = params.get("text")
                append_event({
                    "pid": pid,
                    "rootUri": root_uri,
                    "method": method,
                    "uri": uri,
                    "text": text
                })
            elif method == "textDocument/didClose":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                docs.pop(uri, None)
                append_event({
                    "pid": pid,
                    "rootUri": root_uri,
                    "method": method,
                    "uri": uri
                })
            elif method == "textDocument/hover":
                td = params.get("textDocument") or {}
                uri = td.get("uri")
                ver, text = docs.get(uri, (-1, "<missing>"))
                append_event({
                    "pid": pid,
                    "rootUri": root_uri,
                    "method": method,
                    "uri": uri,
                    "version": ver,
                    "text": text
                })
                send_msg({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "contents": {"kind": "plaintext", "value": f"v{ver}:{text}"}
                    }
                })
            elif method == "shutdown":
                send_msg({"jsonrpc": "2.0", "id": mid, "result": None})
            elif method == "exit":
                break
            elif mid is not None:
                send_msg({"jsonrpc": "2.0", "id": mid, "result": None})
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let langsJSON: [String: Any] = [
            "languages": [[
                "id": langID,
                "name": "MockB4",
                "extensions": [ext],
                "lsp": [
                    "id": serverID,
                    "displayName": "MockB4 LSP",
                    "command": "/usr/bin/python3",
                    "args": [scriptURL.path, logURL.path]
                ]
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: langsJSON, options: [.prettyPrinted])
        try data.write(to: languagesJSONURL)

        LSPManager.shared.shutdownAll()
        XCTAssertTrue(CustomLanguageRegistry.shared.reload(from: languagesJSONURL))

        return MockLSPEnvironment(
            baseDir: baseDir,
            scriptURL: scriptURL,
            logURL: logURL,
            languagesJSONURL: languagesJSONURL,
            serverID: serverID,
            fileExtension: ext
        )
    }

    @MainActor
    private func teardownMockLSP(_ env: MockLSPEnvironment) {
        LSPManager.shared.shutdownAll()
        CustomLanguageRegistry.shared.resetToEmpty()
        env.cleanup()
    }

    @MainActor
    private func withProductionWorkspace<T>(
        root: URL,
        body: (WorkspaceState) async throws -> T
    ) async throws -> T {
        let std = UserDefaults.standard
        let recentKey = "swiftflash.recentProjects"
        let sessionsKey = "swiftflash.persistedProjectSessions.v1"
        let savedRecent = std.object(forKey: recentKey)
        let savedSessions = std.object(forKey: sessionsKey)

        let ws = WorkspaceState(initialURL: root, userDefaults: std, restoreLastProjectIfNil: false)
        ws.fileHistory = nil
        defer {
            ws.recovery.finish()
            ws.teardownResources()
            if let savedRecent { std.set(savedRecent, forKey: recentKey) } else { std.removeObject(forKey: recentKey) }
            if let savedSessions { std.set(savedSessions, forKey: sessionsKey) } else { std.removeObject(forKey: sessionsKey) }
        }
        return try await body(ws)
    }

    // MARK: - Scenario 1 & 2: Two workspace roots opening same file + interleaved debounced edits

    @MainActor
    func testTwoWorkspaceRootsInterleavedDebouncedEditsDoNotCrossContaminateSessions() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let rootA = try makeTempDir(prefix: "sf-b4-rootA")
        let rootB = try makeTempDir(prefix: "sf-b4-rootB")
        let sharedDir = try makeTempDir(prefix: "sf-b4-shared")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: sharedDir)
        }

        let sharedFile = sharedDir.appendingPathComponent("Shared.\(env.fileExtension)")
        try "initial\n".write(to: sharedFile, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let ownerA = UUID()
        let ownerB = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "initA",
            workspaceRoot: rootA,
            ownerID: ownerA
        )
        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "initB",
            workspaceRoot: rootB,
            ownerID: ownerB
        )

        // Interleaved edits within the 120ms debounce window
        manager.recordOwnerBufferContent(url: sharedFile, ownerID: ownerA, content: "editA")
        manager.notifyDocumentChanged(url: sharedFile, language: .plainText, content: "editA", workspaceRoot: rootA)
        try await Task.sleep(nanoseconds: 20_000_000)
        manager.recordOwnerBufferContent(url: sharedFile, ownerID: ownerB, content: "editB")
        manager.notifyDocumentChanged(url: sharedFile, language: .plainText, content: "editB", workspaceRoot: rootB)

        // Wait for both debounced didChange notifications to reach their respective servers
        _ = await env.waitForEvents(timeout: 2.0) { _ in
            !env.events(forRoot: rootA, method: "textDocument/didChange").isEmpty
                && !env.events(forRoot: rootB, method: "textDocument/didChange").isEmpty
        }

        let changesA = env.events(forRoot: rootA, method: "textDocument/didChange")
        let changesB = env.events(forRoot: rootB, method: "textDocument/didChange")

        XCTAssertEqual(changesA.count, 1, "Root A should receive one didChange")
        XCTAssertEqual(changesB.count, 1, "Root B should receive one didChange")
        XCTAssertEqual(changesA.last?.text, "editA", "Root A debounced didChange must send editA, not Root B's editB")
        XCTAssertEqual(changesA.last?.version, 2)
        XCTAssertEqual(changesB.last?.text, "editB", "Root B debounced didChange must send editB")
        XCTAssertEqual(changesB.last?.version, 2)

        // Hover on Root A with Root A's content must reflect editA (not editB)
        let hoverA = await manager.requestHover(
            url: sharedFile,
            language: .plainText,
            content: "editA",
            line: 0,
            character: 0,
            workspaceRoot: rootA
        )
        XCTAssertEqual(hoverA?.contents, "v2:editA")

        let hoverB = await manager.requestHover(
            url: sharedFile,
            language: .plainText,
            content: "editB",
            line: 0,
            character: 0,
            workspaceRoot: rootB
        )
        XCTAssertEqual(hoverB?.contents, "v2:editB")
    }

    // MARK: - Scenario 3A: Closing last editing owner in same workspace recovers surviving owner's content

    @MainActor
    func testClosingLastEditingOwnerInSameRootRecoversSurvivingOwnerContent() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let root = try makeTempDir(prefix: "sf-b4-same-root")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Doc.\(env.fileExtension)")
        try "base_content".write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let owner1 = UUID()
        let owner2 = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: fileURL,
            language: .plainText,
            content: "base_content",
            workspaceRoot: root,
            ownerID: owner1
        )
        await manager.ensureSessionAndOpenDocument(
            url: fileURL,
            language: .plainText,
            content: "base_content",
            workspaceRoot: root,
            ownerID: owner2
        )

        // Owner 2 edits the file and lets didChange flush to LSP
        manager.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: "owner2_unsaved_edit")
        manager.notifyDocumentChanged(url: fileURL, language: .plainText, content: "owner2_unsaved_edit", workspaceRoot: root)

        _ = await env.waitForEvents(timeout: 2.0) { _ in
            env.events(forRoot: root, method: "textDocument/didChange").last?.text == "owner2_unsaved_edit"
        }
        XCTAssertEqual(env.events(forRoot: root, method: "textDocument/didChange").last?.text, "owner2_unsaved_edit")

        // Owner 2 closes WITHOUT saving while Owner 1 still holds "base_content"
        manager.notifyDocumentClosed(url: fileURL, language: .plainText, workspaceRoot: root, ownerID: owner2)

        XCTAssertEqual(manager.openDocumentReferenceCount(for: fileURL), 1)
        XCTAssertEqual(env.events(forRoot: root, method: "textDocument/didClose").count, 0, "Session must stay open for surviving owner1")

        // Wait for recovery didChange restoring owner1's content
        _ = await env.waitForEvents(timeout: 1.0) { _ in
            env.events(forRoot: root, method: "textDocument/didChange").last?.text == "base_content"
        }

        let changes = env.events(forRoot: root, method: "textDocument/didChange")
        XCTAssertEqual(changes.last?.text, "base_content", "Closing last editing owner must resync surviving owner's content to LSP")
        XCTAssertEqual(changes.last?.version, 3)
        XCTAssertEqual(manager.latestCachedContent(for: fileURL), "base_content")
    }

    @MainActor
    func testClosingEditingOwnerBeforeDebounceDoesNotFlushClosedOwnersEdit() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let root = try makeTempDir(prefix: "sf-b4-debounce-close")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Doc.\(env.fileExtension)")
        try "base_content".write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let owner1 = UUID()
        let owner2 = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: fileURL,
            language: .plainText,
            content: "base_content",
            workspaceRoot: root,
            ownerID: owner1
        )
        await manager.ensureSessionAndOpenDocument(
            url: fileURL,
            language: .plainText,
            content: "base_content",
            workspaceRoot: root,
            ownerID: owner2
        )

        // Owner 2 edits, then closes IMMEDIATELY before the 120ms debounce fires
        manager.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: "owner2_cancelled_edit")
        manager.notifyDocumentChanged(url: fileURL, language: .plainText, content: "owner2_cancelled_edit", workspaceRoot: root)
        manager.notifyDocumentClosed(url: fileURL, language: .plainText, workspaceRoot: root, ownerID: owner2)

        // Wait past the 120ms debounce window
        try await Task.sleep(nanoseconds: 250_000_000)

        let changes = env.events(forRoot: root, method: "textDocument/didChange")
        XCTAssertFalse(
            changes.contains { $0.text == "owner2_cancelled_edit" },
            "Closed owner's pending debounced edit must not overwrite surviving owner on LSP server"
        )
        XCTAssertEqual(manager.latestCachedContent(for: fileURL), "base_content")
    }

    // MARK: - Scenario 3B: Closing owner in one workspace root sends didClose to that root only

    @MainActor
    func testClosingOwnerInOneWorkspaceRootClosesThatRootSessionWithoutAffectingOtherRoot() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let rootA = try makeTempDir(prefix: "sf-b4-closeA")
        let rootB = try makeTempDir(prefix: "sf-b4-closeB")
        let sharedDir = try makeTempDir(prefix: "sf-b4-close-shared")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: sharedDir)
        }

        let sharedFile = sharedDir.appendingPathComponent("Shared.\(env.fileExtension)")
        try "init".write(to: sharedFile, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let ownerA = UUID()
        let ownerB = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "contentA",
            workspaceRoot: rootA,
            ownerID: ownerA
        )
        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "contentB",
            workspaceRoot: rootB,
            ownerID: ownerB
        )

        // Root B edits, then closes its only owner
        manager.recordOwnerBufferContent(url: sharedFile, ownerID: ownerB, content: "contentB_edited")
        manager.notifyDocumentChanged(url: sharedFile, language: .plainText, content: "contentB_edited", workspaceRoot: rootB)
        manager.notifyDocumentClosed(url: sharedFile, language: .plainText, workspaceRoot: rootB, ownerID: ownerB)

        _ = await env.waitForEvents(timeout: 1.5) { _ in
            !env.events(forRoot: rootB, method: "textDocument/didClose").isEmpty
        }

        XCTAssertEqual(env.events(forRoot: rootB, method: "textDocument/didClose").count, 1, "Root B session must receive didClose when its last owner closes")
        XCTAssertEqual(env.events(forRoot: rootA, method: "textDocument/didClose").count, 0, "Root A session must remain open")
        XCTAssertEqual(manager.openDocumentReferenceCount(for: sharedFile), 1)
        XCTAssertNil(manager.currentDocumentVersion(url: sharedFile, language: .plainText, workspaceRoot: rootB))
        XCTAssertEqual(manager.currentDocumentVersion(url: sharedFile, language: .plainText, workspaceRoot: rootA), 1)
        XCTAssertEqual(manager.latestCachedContent(for: sharedFile), "contentA")
    }

    // MARK: - Scenario 4: Restarting LSP server with multiple workspace roots open on same file

    @MainActor
    func testRestartServerRestoresOpenDocumentPerWorkspaceRootWithOwnContent() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let rootA = try makeTempDir(prefix: "sf-b4-restartA")
        let rootB = try makeTempDir(prefix: "sf-b4-restartB")
        let sharedDir = try makeTempDir(prefix: "sf-b4-restart-shared")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: sharedDir)
        }

        let sharedFile = sharedDir.appendingPathComponent("Shared.\(env.fileExtension)")
        try "init".write(to: sharedFile, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let ownerA = UUID()
        let ownerB = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "rootA_v1",
            workspaceRoot: rootA,
            ownerID: ownerA
        )
        await manager.ensureSessionAndOpenDocument(
            url: sharedFile,
            language: .plainText,
            content: "rootB_v1",
            workspaceRoot: rootB,
            ownerID: ownerB
        )

        manager.recordOwnerBufferContent(url: sharedFile, ownerID: ownerA, content: "rootA_v2")
        manager.notifyDocumentChanged(url: sharedFile, language: .plainText, content: "rootA_v2", workspaceRoot: rootA)
        manager.recordOwnerBufferContent(url: sharedFile, ownerID: ownerB, content: "rootB_v2")
        manager.notifyDocumentChanged(url: sharedFile, language: .plainText, content: "rootB_v2", workspaceRoot: rootB)

        _ = await env.waitForEvents(timeout: 2.0) { _ in
            env.events(forRoot: rootA, method: "textDocument/didChange").count >= 1
                && env.events(forRoot: rootB, method: "textDocument/didChange").count >= 1
        }

        let initialPIDA = try XCTUnwrap(env.events(forRoot: rootA, method: "initialize").last?.pid)
        let initialPIDB = try XCTUnwrap(env.events(forRoot: rootB, method: "initialize").last?.pid)

        // Restart Root A's LSP server: must restore sharedFile with rootA_v2 (NOT skipped because Root B opened second, and NOT rootB_v2!)
        await manager.restartServer(id: env.serverID, workspaceRoot: rootA)
        _ = await env.waitForEvents(timeout: 2.0) { _ in
            env.events(forRoot: rootA, method: "textDocument/didOpen").contains { $0.pid != initialPIDA }
        }
        let reopenedA = env.events(forRoot: rootA, method: "textDocument/didOpen").filter { $0.pid != initialPIDA }
        XCTAssertEqual(reopenedA.count, 1, "Restarted Root A server must restore sharedFile")
        XCTAssertEqual(reopenedA.last?.text, "rootA_v2", "Restarted Root A server must restore Root A's own content")
        XCTAssertEqual(reopenedA.last?.version, 1)

        // Restart Root B's LSP server: must restore sharedFile with rootB_v2
        await manager.restartServer(id: env.serverID, workspaceRoot: rootB)
        _ = await env.waitForEvents(timeout: 2.0) { _ in
            env.events(forRoot: rootB, method: "textDocument/didOpen").contains { $0.pid != initialPIDB }
        }
        let reopenedB = env.events(forRoot: rootB, method: "textDocument/didOpen").filter { $0.pid != initialPIDB }
        XCTAssertEqual(reopenedB.count, 1, "Restarted Root B server must restore sharedFile")
        XCTAssertEqual(reopenedB.last?.text, "rootB_v2", "Restarted Root B server must restore Root B's own content")
        XCTAssertEqual(reopenedB.last?.version, 1)
    }

    // MARK: - Scenario 5A: Batch replace keeps owner buffer content & divergence checks in sync

    @MainActor
    func testBatchReplaceKeepsOwnerBufferContentAndDivergenceCheckInSync() async throws {
        let root = try makeTempDir(prefix: "sf-b4-replace")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("ReplaceTarget.swift")
        let initialText = "let oldValue = 1\n"
        try initialText.write(to: fileURL, atomically: true, encoding: .utf8)

        LSPManager.shared.shutdownAll()
        defer { LSPManager.shared.shutdownAll() }

        try await withProductionWorkspace(root: root) { ws in
            ws.openFile(url: fileURL)
            let tab1 = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.standardized == fileURL.standardized }))
            let owner2 = UUID()

            // Both Window 1 (tab1) and Window 2 (owner2) start with identical buffer content
            LSPManager.shared.retainOpenDocument(url: fileURL, ownerID: tab1.id)
            LSPManager.shared.retainOpenDocument(url: fileURL, ownerID: owner2)
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: tab1.id, content: initialText)
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: initialText)
            XCTAssertFalse(LSPManager.shared.hasDivergingBuffers(for: fileURL))

            // 1. Clean open tab batch replace
            let cleanMatch = SearchMatch(
                url: fileURL,
                relativePath: "ReplaceTarget.swift",
                lineNumber: 1,
                column: 5,
                linePreview: "let oldValue = 1",
                matchCount: 1,
                previewMatchRange: NSRange(location: 4, length: 8)
            )
            let cleanPlanOpt = await ws.buildReplacePreviewPlan(
                from: [cleanMatch],
                query: "oldValue",
                replacement: "newValue",
                preview: false,
                requireExactSearchQueryMatch: false
            )
            let cleanPlan = try XCTUnwrap(cleanPlanOpt)
            let cleanReport = await ws.executeReplacePlan(cleanPlan)
            XCTAssertEqual(cleanReport.filesModified, 1)

            // Right after replace: tab1 has "newValue", owner2 still has "oldValue" -> MUST report diverging!
            XCTAssertTrue(
                LSPManager.shared.hasDivergingBuffers(for: fileURL),
                "After clean batch replace in Window 1 while Window 2 still holds old text, buffers must report diverging"
            )

            // Once Window 2 reloads the new text, buffers are identical -> MUST NOT report diverging!
            let updatedText = "let newValue = 1\n"
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: updatedText)
            XCTAssertFalse(
                LSPManager.shared.hasDivergingBuffers(for: fileURL),
                "Once Window 2 reloads replaced text, hasDivergingBuffers must be false (not stuck on Window 1's pre-replace text)"
            )

            // 2. Dirty non-focused open tab batch replace
            let otherFile = root.appendingPathComponent("Other.swift")
            try "let other = 0\n".write(to: otherFile, atomically: true, encoding: .utf8)
            ws.openFile(url: otherFile) // focuses Other.swift so tab1 is non-focused
            ws.updateTabContent(tabID: tab1.id, newContent: "let newValue = 2\n", sourcePane: .primary)
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: "let newValue = 2\n")
            XCTAssertFalse(LSPManager.shared.hasDivergingBuffers(for: fileURL))

            let dirtyMatch = SearchMatch(
                url: fileURL,
                relativePath: "ReplaceTarget.swift",
                lineNumber: 1,
                column: 5,
                linePreview: "let newValue = 2",
                matchCount: 1,
                previewMatchRange: NSRange(location: 4, length: 8)
            )
            let dirtyPlanOpt = await ws.buildReplacePreviewPlan(
                from: [dirtyMatch],
                query: "newValue",
                replacement: "finalValue",
                preview: false,
                requireExactSearchQueryMatch: false
            )
            let dirtyPlan = try XCTUnwrap(dirtyPlanOpt)
            let dirtyReport = await ws.executeReplacePlan(dirtyPlan)
            XCTAssertEqual(dirtyReport.filesModified, 1)

            XCTAssertTrue(
                LSPManager.shared.hasDivergingBuffers(for: fileURL),
                "After dirty non-focused batch replace in Window 1 while Window 2 still holds previous text, buffers must report diverging"
            )
        }
    }

    // MARK: - Scenario 5B: External disk reload keeps owner buffer content & pre-refactor divergence check in sync

    @MainActor
    func testExternalDiskReloadKeepsOwnerBufferContentAndDivergenceCheckInSync() async throws {
        let root = try makeTempDir(prefix: "sf-b4-reload")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("ReloadTarget.swift")
        try "let v = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        LSPManager.shared.shutdownAll()
        defer { LSPManager.shared.shutdownAll() }

        try await withProductionWorkspace(root: root) { ws1 in
            ws1.openFile(url: fileURL)
            let tab1 = try XCTUnwrap(ws1.openTabs.first(where: { $0.url?.standardized == fileURL.standardized }))
            let owner2 = UUID()

            LSPManager.shared.retainOpenDocument(url: fileURL, ownerID: tab1.id)
            LSPManager.shared.retainOpenDocument(url: fileURL, ownerID: owner2)
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: tab1.id, content: "let v = 1\n")
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: "let v = 1\n")

            // Window 1 makes a dirty local edit -> buffers diverge
            ws1.updateTabContent(tabID: tab1.id, newContent: "let v = 999\n", sourcePane: .primary)
            XCTAssertTrue(LSPManager.shared.hasDivergingBuffers(for: fileURL))

            // External disk write occurs; Window 2 reloads clean text from disk
            try "let v = 2\n".write(to: fileURL, atomically: true, encoding: .utf8)
            LSPManager.shared.recordOwnerBufferContent(url: fileURL, ownerID: owner2, content: "let v = 2\n")
            ws1.recheckOpenTabsDiskState(onlyPaths: [fileURL.standardized.path])
            XCTAssertTrue(ws1.openTabs[0].hasExternalConflict)

            // User clicks "Reload from Disk" in Window 1 -> both windows now have "let v = 2\n"
            ws1.reloadConflictedTab(id: tab1.id)
            XCTAssertEqual(ws1.openTabs[0].content, "let v = 2\n")

            XCTAssertFalse(
                LSPManager.shared.hasDivergingBuffers(for: fileURL),
                "After reloadConflictedTab aligns Window 1 with Window 2, hasDivergingBuffers must be false"
            )

            // Pre-refactor preflight must succeed (not fail with .divergingBuffers)
            let edit = LSPWorkspaceEdit(changesByURI: [
                fileURL.absoluteString: [
                    LSPTextEdit(
                        range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 5)),
                        newText: "x"
                    )
                ]
            ])
            switch ws1.preflightWorkspaceEdit(edit, title: "Rename v -> x") {
            case .success(let plan):
                XCTAssertEqual(plan.totalFileCount, 1)
            case .failure(let err):
                XCTFail("Preflight should succeed after reloadConflictedTab resolves divergence, got: \(err)")
            }
        }
    }

    // MARK: - Preservation Check: Single-window incremental sync remains intact

    @MainActor
    func testSingleWindowIncrementalSyncRemainsIntact() async throws {
        let env = try setupMockLSP()
        defer { teardownMockLSP(env) }

        let root = try makeTempDir(prefix: "sf-b4-inc")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Single.\(env.fileExtension)")
        try "let a = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = LSPManager.shared
        let owner = UUID()

        await manager.ensureSessionAndOpenDocument(
            url: fileURL,
            language: .plainText,
            content: "let a = 1\n",
            workspaceRoot: root,
            ownerID: owner
        )

        let inc = LSPContentChangeEvent(
            range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 5)),
            text: "b"
        )
        manager.recordOwnerBufferContent(url: fileURL, ownerID: owner, content: "let b = 1\n")
        manager.notifyDocumentChanged(
            url: fileURL,
            language: .plainText,
            content: "let b = 1\n",
            workspaceRoot: root,
            incrementalChange: inc
        )

        _ = await env.waitForEvents(timeout: 2.0) { _ in
            !env.events(forRoot: root, method: "textDocument/didChange").isEmpty
        }

        let changes = env.events(forRoot: root, method: "textDocument/didChange")
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].version, 2)
        XCTAssertEqual(changes[0].changes?.count, 1)
        XCTAssertEqual(changes[0].changes?[0].hasRange, true)
        XCTAssertEqual(changes[0].changes?[0].text, "b")
    }
}
