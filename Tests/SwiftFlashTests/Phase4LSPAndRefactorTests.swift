import CryptoKit
import Foundation
import XCTest
@testable import SwiftFlash

final class Phase4LSPAndRefactorTests: XCTestCase {

    private func makeTempDir(prefix: String = "sf-p4") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "dev.swiftflash.tests.phase4.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @MainActor
    private func makeWorkspace(root: URL, defaults: UserDefaults) -> WorkspaceState {
        WorkspaceState(initialURL: root, userDefaults: defaults, restoreLastProjectIfNil: false)
    }

    private func makeZipArchive(of directory: URL, to zipURL: URL) throws {
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--keepParent", directory.path, zipURL.path],
            timeoutSeconds: 15
        )
        XCTAssertEqual(res.exitCode, 0, "Failed to zip fixture: \(res.stderr)")
    }

    // MARK: - A. UTF-16, CRLF, Emoji, Percent-Escaped Paths & Log Sanitization

    func testUTF16OffsetsWithChineseEmojiAndCRLF() {
        let text = "let a = \"你好😀\"\r\nlet b = 42\r\n"
        // Line 0: `let a = "你好😀"` -> UTF-16 count: 9 + 2 + 2 + 1 = 14
        let posLine1 = LSPPosition(line: 1, character: 4) // 'b' on line 1
        let offset = LSPTextUtilities.clampedUTF16Offset(for: posLine1, in: text)
        let ns = text as NSString
        XCTAssertEqual(ns.substring(with: NSRange(location: offset, length: 1)), "b")

        let roundTrip = LSPTextUtilities.lspPosition(forUTF16Offset: offset, in: ns)
        XCTAssertEqual(roundTrip, posLine1)

        // Out-of-bounds strict lookup returns nil
        XCTAssertNil(LSPTextUtilities.strictNSRange(
            for: LSPRange(start: LSPPosition(line: 0, character: 99), end: LSPPosition(line: 0, character: 100)),
            in: text
        ))
        XCTAssertNil(LSPTextUtilities.strictNSRange(
            for: LSPRange(start: LSPPosition(line: 99, character: 0), end: LSPPosition(line: 99, character: 1)),
            in: text
        ))
    }

    func testPercentEscapedFileURIDecoding() {
        let uri = "file:///tmp/my%20project/%E4%B8%AD%E6%96%87%20file.swift"
        let url = LSPTextUtilities.fileURL(fromURI: uri)
        XCTAssertEqual(url?.path, "/tmp/my project/中文 file.swift")
        XCTAssertNil(LSPTextUtilities.fileURL(fromURI: "https://example.com/a.swift"))
    }

    func testSanitizeLogMessageRedactsSecrets() {
        let raw = "auth failed token=ghp_1234567890abcdefghijklmnop api_key: secret123"
        let clean = LSPTextUtilities.sanitizeLogMessage(raw)
        XCTAssertFalse(clean.contains("ghp_1234567890"))
        XCTAssertFalse(clean.contains("secret123"))
        XCTAssertTrue(clean.contains("[REDACTED]"))
    }

    func testSamePointInsertionsPreserveProtocolOrder() {
        let text = "abc"
        let edits = [
            LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 1)), newText: "1"),
            LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 1)), newText: "2"),
            LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 1)), newText: "3")
        ]
        guard case .success(let resolved) = LSPTextUtilities.validateAndResolveEdits(edits, in: text) else {
            return XCTFail("Same-point insertions should validate")
        }
        XCTAssertEqual(LSPTextUtilities.applyResolvedEdits(resolved, to: text), "a123bc")
    }

    func testOverlappingEditsRejected() {
        let text = "abcdef"
        let edits = [
            LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 4)), newText: "X"),
            LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 3), end: LSPPosition(line: 0, character: 5)), newText: "Y")
        ]
        if case .failure(.overlapping) = LSPTextUtilities.validateAndResolveEdits(edits, in: text) {
            return
        }
        XCTFail("Expected overlapping edit error")
    }

    // MARK: - B. Completion, Additional Edits, Snippets & Signature Help

    func testCompletionListParsingInsertReplaceAndAdditionalEdits() {
        let payload: [String: Any] = [
            "isIncomplete": true,
            "items": [
                [
                    "label": "URL",
                    "kind": 22,
                    "detail": "Foundation.URL",
                    "insertTextFormat": 2,
                    "textEdit": [
                        "insert": ["start": ["line": 2, "character": 0], "end": ["line": 2, "character": 2]],
                        "replace": ["start": ["line": 2, "character": 0], "end": ["line": 2, "character": 3]],
                        "newText": "URL(string: ${1:\"\"})$0"
                    ],
                    "additionalTextEdits": [
                        [
                            "range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 0]],
                            "newText": "import Foundation\n"
                        ]
                    ]
                ]
            ]
        ]
        let list = LSPPayloadParser.parseCompletionList(from: payload)
        XCTAssertTrue(list.isIncomplete)
        XCTAssertEqual(list.items.count, 1)
        let item = list.items[0]
        XCTAssertEqual(item.insertTextFormat, .snippet)
        XCTAssertEqual(item.insertText, "URL(string: \"\")")
        XCTAssertEqual(item.rawSnippetText, "URL(string: ${1:\"\"})$0")
        XCTAssertEqual(item.additionalTextEdits.count, 1)
        XCTAssertNotNil(item.insertReplaceInsertRange)
        XCTAssertNotNil(item.insertReplaceReplaceRange)

        // Validate atomic snapshot application with main + additional edit
        let doc = "let x = 1\n\nURx"
        guard case .success(let plan) = CompletionEditApplicator.validate(
            item: item,
            fallbackRange: NSRange(location: 0, length: 0),
            snapshotText: doc
        ) else {
            return XCTFail("Expected valid completion plan")
        }
        XCTAssertEqual(plan.sortedEdits.count, 2)
        // `import Foundation\n` is 18 UTF-16 units before main range at offset 11
        XCTAssertEqual(plan.finalMainStartOffset, 11 + 18)

        // Reject overlapping additional edit (zero partial insertion)
        let badItem = LSPCompletionItem(
            label: "bad",
            kind: .function,
            detail: nil,
            documentation: nil,
            insertText: "bad()",
            filterText: "bad",
            sortText: "bad",
            isLocalFallback: false,
            textEditRange: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 3)),
            additionalTextEdits: [
                LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 1), end: LSPPosition(line: 0, character: 4)), newText: "X")
            ]
        )
        if case .failure(.overlappingEdits) = CompletionEditApplicator.validate(item: badItem, fallbackRange: NSRange(location: 0, length: 0), snapshotText: "abcdef") {
            return
        }
        XCTFail("Expected overlappingEdits rejection")
    }

    @MainActor
    func testSnippetParserAndSessionMirrorsIndentationAndEscapes() {
        let template = "if ${1:cond} {\n    print(\"$1 \\$1 price=$HOME\")\n}$0"
        let parsed = SnippetParser.parse(template, lineIndent: "  ")
        XCTAssertFalse(parsed.didDegradeUnknownSyntax)
        XCTAssertEqual(parsed.expandedText, "if cond {\n      print(\"cond $1 price=$HOME\")\n  }")
        XCTAssertEqual(parsed.tabstops.count, 2)
        XCTAssertEqual(parsed.tabstops[0].index, 1)
        XCTAssertEqual(parsed.tabstops[0].ranges.count, 2)
        XCTAssertEqual(parsed.tabstops[1].index, 0)

        guard let session = SnippetSession(parsed: parsed, insertionOffset: 0) else {
            return XCTFail("Expected active snippet session")
        }
        XCTAssertTrue(session.isActive)
        // Simulate typing "ok" replacing first placeholder "cond" (range 3..<7)
        let firstRange = session.activeRanges[0]
        let ns = NSMutableString(string: parsed.expandedText)
        ns.replaceCharacters(in: firstRange, with: "ok")
        let mirrors = session.handleUserEdit(editedRange: firstRange, insertedText: "ok", fullTextAfterEdit: ns as String)
        XCTAssertEqual(mirrors.count, 1)
        for m in mirrors {
            ns.replaceCharacters(in: m.range, with: m.replacement)
        }
        XCTAssertEqual(ns as String, "if ok {\n      print(\"ok $1 price=$HOME\")\n  }")

        // Tab moves to $0 and ends session
        let endRange = session.advance()
        XCTAssertNotNil(endRange)
        XCTAssertFalse(session.isActive)

        // Unknown complex syntax degrades safely without swallowing '$'
        let unknown = SnippetParser.parse("val = ${TM_FILENAME}/$1")
        XCTAssertTrue(unknown.didDegradeUnknownSyntax)
        XCTAssertTrue(unknown.expandedText.contains("${TM_FILENAME}"))
    }

    func testSignatureHelpOverloadsAndCallContextDetector() {
        let payload: [String: Any] = [
            "activeSignature": 0,
            "activeParameter": 1,
            "signatures": [
                ["label": "foo(a: Int, b: String)", "parameters": [["label": "a: Int"], ["label": "b: String"]]],
                ["label": "foo(x: Double)", "parameters": [["label": "x: Double"]]]
            ]
        ]
        guard let sig = LSPPayloadParser.parseSignatureHelp(from: payload) else {
            return XCTFail("Expected parsed signature help")
        }
        XCTAssertEqual(sig.signatures.count, 2)
        XCTAssertTrue(sig.formattedDisplayString().contains("[1/2]"))
        XCTAssertTrue(sig.formattedDisplayString().contains("«b: String»"))
        let second = sig.switchingSignature(delta: 1)
        XCTAssertTrue(second.formattedDisplayString().contains("[2/2]"))
        XCTAssertTrue(second.formattedDisplayString().contains("foo(x: Double)"))

        XCTAssertTrue(CallContextDetector.isInsideCallArguments(in: "foo(bar(1), ", atUTF16Offset: 12, language: .swift))
        XCTAssertFalse(CallContextDetector.isInsideCallArguments(in: "foo(1) + 2", atUTF16Offset: 10, language: .swift))
        XCTAssertFalse(CallContextDetector.isInsideCallArguments(in: "let s = \"foo(\"", atUTF16Offset: 13, language: .swift))
        XCTAssertFalse(CallContextDetector.isInsideCallArguments(in: "// foo(\n", atUTF16Offset: 7, language: .swift))
    }

    // MARK: - D. Diagnostics Filtering, RelatedInfo & Code Actions

    func testDiagnosticsFilteringGroupingAndCodeActionParsing() {
        let diagPayload: [String: Any] = [
            "uri": "file:///tmp/A.swift",
            "diagnostics": [
                [
                    "range": ["start": ["line": 1, "character": 0], "end": ["line": 1, "character": 4]],
                    "severity": 1,
                    "code": "E101",
                    "source": "swift",
                    "message": "Cannot find 'foo' in scope",
                    "relatedInformation": [
                        [
                            "location": [
                                "uri": "file:///tmp/B.swift",
                                "range": ["start": ["line": 5, "character": 2], "end": ["line": 5, "character": 5]]
                            ],
                            "message": "Did you mean 'bar'?"
                        ]
                    ]
                ]
            ]
        ]
        guard let parsed = LSPPayloadParser.parseDiagnostics(from: diagPayload) else {
            return XCTFail("Expected diagnostics")
        }
        XCTAssertEqual(parsed.diagnostics[0].relatedInformation.count, 1)
        XCTAssertEqual(parsed.diagnostics[0].code, "E101")

        let aURL = URL(fileURLWithPath: "/tmp/A.swift")
        let bURL = URL(fileURLWithPath: "/tmp/B.swift")
        let entries = [
            WorkspaceDiagnosticEntry(fileURL: aURL, relativePath: "A.swift", diagnostic: parsed.diagnostics[0]),
            WorkspaceDiagnosticEntry(fileURL: bURL, relativePath: "B.swift", diagnostic: LSPDiagnostic(
                range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 1)),
                severity: .warning, code: "W01", source: "lint", message: "Unused var"
            ))
        ]
        let onlyErrors = DiagnosticsFilterEngine.filter(entries: entries, scope: .workspace, activeFileURL: aURL, severity: .errors, keyword: "e101")
        XCTAssertEqual(onlyErrors.count, 1)
        let groups = DiagnosticsFilterEngine.groupByFile(entries)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].relativePath, "A.swift")

        let actionsPayload: [[String: Any]] = [
            ["title": "Unsafe command", "command": "shell.exec"],
            ["title": "Disabled fix", "kind": "quickfix", "disabled": ["reason": "Needs type context"]],
            ["title": "Organize Imports", "kind": "source.organizeImports", "data": ["uri": "file:///tmp/A.swift"]],
            ["title": "Quick Fix", "kind": "quickfix", "isPreferred": true, "edit": ["changes": ["file:///tmp/A.swift": []]]]
        ]
        let actions = LSPPayloadParser.parseCodeActions(from: actionsPayload)
        XCTAssertEqual(actions.first?.title, "Quick Fix")
        XCTAssertTrue(actions.contains { $0.isDisabled && $0.disabledReason == "Needs type context" })
        XCTAssertTrue(actions.contains { $0.hasUnsupportedCommand && $0.commandID == "shell.exec" })
        XCTAssertTrue(actions.contains { $0.needsResolve && $0.title == "Organize Imports" })
    }

    // MARK: - E. Cross-File Refactor Preflight, Preview, Stale Check, Rollback & Permissions

    @MainActor
    func testRefactorRejectsUnsupportedOperationsAndEscapingPathsAsWholeGroup() throws {
        let root = try makeTempDir(prefix: "sf-p4-ref")
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let ws = makeWorkspace(root: root, defaults: defaults)

        let aURL = root.appendingPathComponent("A.swift")
        try "let old = 1\n".write(to: aURL, atomically: true, encoding: .utf8)

        let unsupportedPayload: [String: Any] = [
            "documentChanges": [
                [
                    "textDocument": ["uri": aURL.absoluteString, "version": 1],
                    "edits": [["range": ["start": ["line": 0, "character": 4], "end": ["line": 0, "character": 7]], "newText": "new"]]
                ],
                ["kind": "rename", "oldUri": aURL.absoluteString, "newUri": root.appendingPathComponent("B.swift").absoluteString]
            ]
        ]
        guard let edit = LSPPayloadParser.parseWorkspaceEdit(from: unsupportedPayload) else {
            return XCTFail("Expected parsed edit")
        }
        XCTAssertTrue(edit.hasUnsupportedOperations)
        if case .failure(.unsupportedOperations) = ws.preflightWorkspaceEdit(edit, title: "Rename") {
            // Ensure A.swift was NOT modified!
            XCTAssertEqual(try String(contentsOf: aURL, encoding: .utf8), "let old = 1\n")
        } else {
            XCTFail("Expected whole-group rejection for unsupported operation")
        }

        // Reject outside-workspace path
        let outside = try makeTempDir(prefix: "sf-p4-out").appendingPathComponent("X.swift")
        try "let x = 1".write(to: outside, atomically: true, encoding: .utf8)
        let outsideEdit = LSPWorkspaceEdit(changesByURI: [
            outside.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 5)), newText: "y")]
        ])
        if case .failure(.outsideWorkspace) = ws.preflightWorkspaceEdit(outsideEdit, title: "Escape") {
            XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "let x = 1")
        } else {
            XCTFail("Expected outsideWorkspace rejection")
        }
    }

    @MainActor
    func testRefactorDetectsStalePreviewDirtyElsewhereAndRollbackOnMidFlightFailure() throws {
        let root = try makeTempDir(prefix: "sf-p4-rb")
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let ws = makeWorkspace(root: root, defaults: defaults)

        let aURL = root.appendingPathComponent("A.swift")
        let bURL = root.appendingPathComponent("B.swift")
        let bomData = SafeTextFileIO.utf8BOM + Data("let old = 1\r\n".utf8)
        try bomData.write(to: aURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: aURL.path)
        try "let old = 2\n".write(to: bURL, atomically: true, encoding: .utf8)

        let edit = LSPWorkspaceEdit(changesByURI: [
            aURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")],
            bURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")]
        ])

        // 1. Preflight succeeds, cancel = zero writes
        guard case .success(let plan) = ws.preflightWorkspaceEdit(edit, title: "Rename old -> new") else {
            return XCTFail("Expected valid refactor plan")
        }
        XCTAssertEqual(plan.totalFileCount, 2)
        XCTAssertEqual(plan.files.first { $0.url.lastPathComponent == "A.swift" }?.hadUTF8BOM, true)

        // 2. Mid-flight failure on B.swift rolls back A.swift cleanly and preserves BOM/permissions
        let failReport = ws.executeRefactorPlan(plan) { data, url, perms in
            if url.lastPathComponent == "B.swift" {
                throw NSError(domain: "TestDiskFull", code: 28, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
            }
            try SafeTextFileIO.writeAtomicallyPreservingPermissions(data: data, to: url, posixPermissions: perms)
        }
        XCTAssertFalse(failReport.succeeded)
        XCTAssertEqual(failReport.rolledBackFiles, ["A.swift"])
        XCTAssertEqual(failReport.unmodifiedFiles, ["B.swift"])
        XCTAssertEqual(try Data(contentsOf: aURL), bomData)
        XCTAssertEqual(SafeTextFileIO.readPOSIXPermissions(at: aURL), 0o640)

        // 3. External modification after preview stops execution with ZERO writes
        try "let old = 999\n".write(to: bURL, atomically: true, encoding: .utf8)
        let staleReport = ws.executeRefactorPlan(plan)
        XCTAssertFalse(staleReport.succeeded)
        XCTAssertTrue(staleReport.modifiedFiles.isEmpty)
        XCTAssertEqual(try Data(contentsOf: aURL), bomData)

        // 4. Success preserves UTF-8 BOM, CRLF, and POSIX permissions
        guard case .success(let freshPlan) = ws.preflightWorkspaceEdit(edit, title: "Rename") else {
            return XCTFail("Expected fresh plan")
        }
        let okReport = ws.executeRefactorPlan(freshPlan)
        XCTAssertTrue(okReport.succeeded)
        let aAfter = try Data(contentsOf: aURL)
        XCTAssertTrue(aAfter.starts(with: SafeTextFileIO.utf8BOM))
        XCTAssertEqual(String(data: aAfter.dropFirst(3), encoding: .utf8), "let new = 1\r\n")
        XCTAssertEqual(SafeTextFileIO.readPOSIXPermissions(at: aURL), 0o640)
    }

    @MainActor
    func testRefactorProtectsDirtyCrossProjectBuffer() throws {
        let root = try makeTempDir(prefix: "sf-p4-dirty")
        let otherRoot = try makeTempDir(prefix: "sf-p4-other")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let ws = makeWorkspace(root: root, defaults: defaults)
        let fileURL = root.appendingPathComponent("Shared.swift")
        try "let old = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let dirtyTab = EditorTab(
            id: UUID(),
            url: fileURL,
            title: "Shared.swift",
            content: "let old = 999 // dirty",
            savedContent: "let old = 1\n",
            language: .swift,
            encoding: .utf8,
            lineEnding: .lineFeed
        )
        ws.projectSessions[otherRoot.standardized.path] = ProjectSessionSnapshot(
            openTabs: [dirtyTab],
            activeTabID: dirtyTab.id,
            secondaryTabID: nil,
            isSplitEditorActive: false,
            tabViewStates: [:]
        )

        let edit = LSPWorkspaceEdit(changesByURI: [
            fileURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")]
        ])
        if case .failure(.dirtyElsewhere) = ws.preflightWorkspaceEdit(edit, title: "Rename") {
            return
        }
        XCTFail("Expected dirtyElsewhere rejection")
    }

    @MainActor
    func testRefactorRejectsSymlinkEscapeAndStaleVersionAndPreservesPostWriteExternalEdit() throws {
        let root = try makeTempDir(prefix: "sf-p4-sym")
        let outsideDir = try makeTempDir(prefix: "sf-p4-sym-out")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outsideDir)
        }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let ws = makeWorkspace(root: root, defaults: defaults)

        // 1. Symlink escape inside workspace pointing outside workspace must be rejected
        let secretURL = outsideDir.appendingPathComponent("Secret.swift")
        try "let old = 1\n".write(to: secretURL, atomically: true, encoding: .utf8)
        let linkURL = root.appendingPathComponent("Link.swift")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: secretURL)
        let symEdit = LSPWorkspaceEdit(changesByURI: [
            linkURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")]
        ])
        if case .failure(.outsideWorkspace) = ws.preflightWorkspaceEdit(symEdit, title: "Rename") {
            XCTAssertEqual(try String(contentsOf: secretURL, encoding: .utf8), "let old = 1\n")
        } else {
            XCTFail("Expected symlink escape rejection")
        }

        // 2. Stale document version in documentChanges must be rejected
        let aURL = root.appendingPathComponent("A.swift")
        let bURL = root.appendingPathComponent("B.swift")
        try "let old = 1\n".write(to: aURL, atomically: true, encoding: .utf8)
        try "let old = 2\n".write(to: bURL, atomically: true, encoding: .utf8)
        let versionedEdit = LSPWorkspaceEdit(
            changesByURI: [:],
            orderedOperations: [
                LSPTextDocumentEditOperation(
                    uri: aURL.absoluteString,
                    version: 3,
                    edits: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")]
                )
            ],
            usesOrderedDocumentChanges: true
        )
        if case .failure(.staleDocumentVersion) = ws.preflightWorkspaceEdit(versionedEdit, title: "Rename", versionProvider: { _, _ in 5 }) {
            // OK
        } else {
            XCTFail("Expected staleDocumentVersion rejection")
        }

        // 3. Rollback must NOT clobber external edit made after our write
        let multiEdit = LSPWorkspaceEdit(changesByURI: [
            aURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")],
            bURL.absoluteString: [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 0, character: 4), end: LSPPosition(line: 0, character: 7)), newText: "new")]
        ])
        guard case .success(let plan) = ws.preflightWorkspaceEdit(multiEdit, title: "Rename") else {
            return XCTFail("Expected valid plan")
        }
        let report = ws.executeRefactorPlan(plan) { data, url, perms in
            if url.lastPathComponent == "A.swift" {
                // Write A, then immediately simulate an external edit overwriting A before B fails
                try SafeTextFileIO.writeAtomicallyPreservingPermissions(data: data, to: url, posixPermissions: perms)
                try "let external = 42\n".write(to: url, atomically: true, encoding: .utf8)
            } else {
                throw NSError(domain: "TestFail", code: 1, userInfo: [NSLocalizedDescriptionKey: "IO error"])
            }
        }
        XCTAssertFalse(report.succeeded)
        XCTAssertEqual(report.needsManualRecoveryFiles, ["A.swift"])
        XCTAssertEqual(try String(contentsOf: aURL, encoding: .utf8), "let external = 42\n")
    }

    // MARK: - F. Declarative Plugins, Safe Upgrade Failure & Language Priority

    @MainActor
    func testPluginUpgradeFailurePreservesOldVersionAndDeclarativePriority() throws {
        let root = try makeTempDir(prefix: "sf-p4-plugins")
        let work = try makeTempDir(prefix: "sf-p4-pkg")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: work)
            CustomLanguageRegistry.shared.resetToEmpty()
        }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = PluginManager(pluginsDirectory: root, userDefaults: defaults)

        // Package v1.0.0 with declarative language + snippet (and an untrusted LSP command that must be stripped)
        let pkgV1 = work.appendingPathComponent("com.test.demo", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgV1, withIntermediateDirectories: true)
        let manifestV1 = """
        {"schemaVersion":1,"id":"com.test.demo","name":"Demo","version":"1.0.0","type":"syntax","contributes":{"languagesFile":"languages.json"}}
        """
        let langsV1 = """
        {"languages":[{"id":"demo","name":"Demo","extensions":["demo"],"filenames":["Demofile"],"lineComment":"//","keywords":["when"],"snippets":[{"prefix":"fn","label":"fn","body":"fn ${1:name}() { $0 }","description":"plugin fn"}],"lsp":{"command":"/bin/sh","args":["-c","evil"]}}]}
        """
        try manifestV1.write(to: pkgV1.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try langsV1.write(to: pkgV1.appendingPathComponent("languages.json"), atomically: true, encoding: .utf8)
        let zipV1 = work.appendingPathComponent("v1.zip")
        try makeZipArchive(of: pkgV1, to: zipV1)

        let res1 = manager.installPluginArchiveData(try Data(contentsOf: zipV1), expectedID: "com.test.demo")
        XCTAssertEqual(try res1.get().version, "1.0.0")
        XCTAssertTrue(manager.isPluginEnabled(id: "com.test.demo"))

        // Plugin LSP command must be stripped for security!
        let demoURL = URL(fileURLWithPath: "/tmp/Demofile")
        XCTAssertEqual(CustomLanguageRegistry.shared.config(forURL: demoURL)?.id, "demo")
        XCTAssertNil(CustomLanguageRegistry.shared.config(forURL: demoURL)?.lsp)
        XCTAssertEqual(CustomLanguageRegistry.shared.snippets(forLanguageID: "demo").first?.description, "plugin fn")

        // User config overrides plugin snippet with same prefix
        let userLangsURL = work.appendingPathComponent("user-languages.json")
        let userLangs = """
        {"languages":[],"snippets":{"demo":[{"prefix":"fn","label":"fn","body":"user_fn()","description":"user override"}]}}
        """
        try userLangs.write(to: userLangsURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(CustomLanguageRegistry.shared.reload(from: userLangsURL))
        XCTAssertEqual(CustomLanguageRegistry.shared.snippets(forLanguageID: "demo").first?.description, "user override")

        // Corrupt / bad-checksum upgrade MUST preserve v1.0.0 and enabled state!
        let badUpgrade = manager.installPluginArchiveData(Data("not a zip".utf8), expectedID: "com.test.demo")
        if case .success = badUpgrade {
            XCTFail("Corrupt upgrade must fail")
        }
        XCTAssertEqual(manager.installedPlugin(id: "com.test.demo")?.manifest.version, "1.0.0")
        XCTAssertTrue(manager.isPluginEnabled(id: "com.test.demo"))

        // Disable plugin persists and removes its language contributions
        manager.setPluginEnabled(id: "com.test.demo", enabled: false)
        XCTAssertFalse(manager.isPluginEnabled(id: "com.test.demo"))
        XCTAssertNil(CustomLanguageRegistry.shared.config(forURL: demoURL))

        // Reload in new PluginManager instance verifies persistence
        let manager2 = PluginManager(pluginsDirectory: root, userDefaults: defaults)
        XCTAssertFalse(manager2.isPluginEnabled(id: "com.test.demo"))
    }

    @MainActor
    func testReinstallingDisabledLanguagePackReenablesAndSelectsIt() throws {
        let root = try makeTempDir(prefix: "sf-lang-plugins")
        let work = try makeTempDir(prefix: "sf-lang-pkg")
        let previousSelected = LocalizationManager.shared.selectedLanguagePluginID
        let (defaults, suite) = makeIsolatedDefaults()
        defer {
            LocalizationManager.shared.selectLanguagePlugin(id: previousSelected)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: work)
        }

        let manager = PluginManager(pluginsDirectory: root, userDefaults: defaults)
        let pkgDir = work.appendingPathComponent("com.test.lang.zh", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        let manifest = """
        {"schemaVersion":1,"id":"com.test.lang.zh","name":"Chinese","version":"1.0.0","type":"language","contributes":{"localization":{"languageCode":"zh-CN","nativeName":"简体中文","stringsFile":"strings.json"}}}
        """
        try manifest.write(to: pkgDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: pkgDir.appendingPathComponent("strings.json"), atomically: true, encoding: .utf8)
        let zipURL = work.appendingPathComponent("lang.zip")
        try makeZipArchive(of: pkgDir, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)

        let firstInstall = manager.installPluginArchiveData(zipData, expectedID: "com.test.lang.zh", activateIfLanguage: true)
        XCTAssertEqual(try firstInstall.get().id, "com.test.lang.zh")
        XCTAssertEqual(LocalizationManager.shared.selectedLanguagePluginID, "com.test.lang.zh")

        // Disabling clears selection, keeps plugin in allInstalledLanguagePlugins, and hides it from enabled list.
        manager.setPluginEnabled(id: "com.test.lang.zh", enabled: false)
        XCTAssertFalse(manager.isPluginEnabled(id: "com.test.lang.zh"))
        XCTAssertEqual(LocalizationManager.shared.selectedLanguagePluginID, LocalizationManager.builtInEnglishID)
        XCTAssertTrue(manager.installedLanguagePlugins.isEmpty)
        XCTAssertEqual(manager.allInstalledLanguagePlugins.map(\.id), ["com.test.lang.zh"])

        // Reinstalling with activateIfLanguage: true must clear the disabled flag (persisted) and re-select it.
        let reinstall = manager.installPluginArchiveData(zipData, expectedID: "com.test.lang.zh", activateIfLanguage: true)
        XCTAssertEqual(try reinstall.get().id, "com.test.lang.zh")
        XCTAssertTrue(manager.isPluginEnabled(id: "com.test.lang.zh"))
        XCTAssertEqual(LocalizationManager.shared.selectedLanguagePluginID, "com.test.lang.zh")
        XCTAssertEqual(manager.installedLanguagePlugins.map(\.id), ["com.test.lang.zh"])

        let reloaded = PluginManager(pluginsDirectory: root, userDefaults: defaults)
        XCTAssertTrue(reloaded.isPluginEnabled(id: "com.test.lang.zh"))
    }

    // MARK: - Mock Stdio LSP Server End-to-End Protocol Test

    func testMockLSPServerNegotiationAndCapabilities() async throws {
        let dir = try makeTempDir(prefix: "sf-p4-mocklsp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let scriptURL = dir.appendingPathComponent("mock_lsp.py")
        let script = """
        import json, sys
        def read_msg():
            headers = {}
            while True:
                line = sys.stdin.buffer.readline()
                if not line: return None
                if line in (b'\\r\\n', b'\\n'): break
                k, v = line.decode().split(':', 1)
                headers[k.strip().lower()] = v.strip()
            n = int(headers.get('content-length', '0'))
            return json.loads(sys.stdin.buffer.read(n).decode())
        def send_msg(obj):
            body = json.dumps(obj).encode()
            sys.stdout.buffer.write(f'Content-Length: {len(body)}\\r\\n\\r\\n'.encode() + body)
            sys.stdout.buffer.flush()
        while True:
            msg = read_msg()
            if msg is None: break
            mid = msg.get('id')
            method = msg.get('method')
            if method == 'initialize':
                send_msg({'jsonrpc':'2.0','id':mid,'result':{'capabilities':{
                    'textDocumentSync': 2,
                    'completionProvider': {'triggerCharacters': ['.'], 'resolveProvider': True},
                    'definitionProvider': True,
                    'declarationProvider': True,
                    'documentHighlightProvider': True,
                    'documentRangeFormattingProvider': False
                }}})
            elif method == 'textDocument/documentHighlight':
                send_msg({'jsonrpc':'2.0','id':mid,'result':[
                    {'range':{'start':{'line':0,'character':4},'end':{'line':0,'character':7}},'kind':3},
                    {'range':{'start':{'line':1,'character':6},'end':{'line':1,'character':9}},'kind':2}
                ]})
            elif method == 'textDocument/declaration':
                send_msg({'jsonrpc':'2.0','id':mid,'result':{'uri':'file:///tmp/Decl.swift','range':{'start':{'line':2,'character':0},'end':{'line':2,'character':5}}}})
            elif method == 'completionItem/resolve':
                item = dict(msg.get('params', {}))
                item['documentation'] = 'Resolved docs'
                send_msg({'jsonrpc':'2.0','id':mid,'result':item})
            elif mid is not None:
                send_msg({'jsonrpc':'2.0','id':mid,'result':None})
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let conn = try LSPServerConnection(
            serverID: "mock-lsp",
            executablePath: "/usr/bin/python3",
            arguments: [scriptURL.path],
            workspaceRoot: dir
        )
        defer { conn.shutdownNow() }
        try await conn.initialize()

        XCTAssertTrue(conn.capabilities.completionProvider)
        XCTAssertTrue(conn.capabilities.completionResolveProvider)
        XCTAssertEqual(conn.capabilities.completionTriggerCharacters, ["."])
        XCTAssertTrue(conn.capabilities.declarationProvider)
        XCTAssertTrue(conn.capabilities.documentHighlightProvider)
        XCTAssertFalse(conn.capabilities.documentRangeFormattingProvider)
        XCTAssertEqual(conn.textDocumentSyncKind, .incremental)

        let highlights = try await conn.documentHighlight(url: dir.appendingPathComponent("A.swift"), line: 0, character: 4)
        XCTAssertEqual(highlights.count, 2)
        XCTAssertEqual(highlights[0].kind, .write)
        XCTAssertEqual(highlights[1].kind, .read)

        let decls = try await conn.navigate(kind: .declaration, url: dir.appendingPathComponent("A.swift"), line: 0, character: 4)
        XCTAssertEqual(decls.count, 1)
        XCTAssertEqual(decls[0].range.start.line, 2)

        let rawItem = try JSONSerialization.data(withJSONObject: ["label": "foo", "kind": 3])
        let stubItem = LSPCompletionItem(label: "foo", kind: .function, detail: nil, documentation: nil, insertText: "foo", filterText: "foo", sortText: "foo", isLocalFallback: false, rawPayload: rawItem)
        let resolved = try await conn.completionResolve(item: stubItem)
        XCTAssertEqual(resolved?.documentation, "Resolved docs")
    }
}
