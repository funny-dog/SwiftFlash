import Foundation
import XCTest
@testable import SwiftFlash

final class Track1BLSPRegressionTests: XCTestCase {

    // MARK: - V-P1-10: Snippet Placeholder Sanitization & textEdit.range Extraction

    func testSanitizeSnippetPlaceholdersStripsBracedAndBarePlaceholders() {
        XCTAssertEqual(
            LSPPayloadParser.sanitizeSnippetPlaceholders("func foo(${1:arg}: Int)${0}"),
            "func foo(arg: Int)"
        )
        XCTAssertEqual(
            LSPPayloadParser.sanitizeSnippetPlaceholders("print(${1})${2} $0"),
            "print() "
        )
        XCTAssertEqual(
            LSPPayloadParser.sanitizeSnippetPlaceholders("let mode = ${1|fast,slow|}${0}"),
            "let mode = fast"
        )
    }

    func testParseCompletionItemsExtractsTextEditRange() {
        let payload: [String: Any] = [
            "items": [
                [
                    "label": "@MainActor",
                    "kind": 14,
                    "textEdit": [
                        "range": [
                            "start": ["line": 3, "character": 0],
                            "end": ["line": 3, "character": 5]
                        ],
                        "newText": "@MainActor${0}"
                    ]
                ],
                [
                    "label": "dispatch",
                    "kind": 3,
                    "textEdit": [
                        "replace": [
                            "start": ["line": 4, "character": 2],
                            "end": ["line": 4, "character": 6]
                        ],
                        "newText": "dispatch(${1:work})${0}"
                    ]
                ]
            ]
        ]

        let items = LSPPayloadParser.parseCompletionItems(from: payload)
        XCTAssertEqual(items.count, 2)

        XCTAssertEqual(items[0].insertText, "@MainActor")
        XCTAssertEqual(
            items[0].textEditRange,
            LSPRange(
                start: LSPPosition(line: 3, character: 0),
                end: LSPPosition(line: 3, character: 5)
            )
        )

        XCTAssertEqual(items[1].insertText, "dispatch(work)")
        XCTAssertEqual(
            items[1].textEditRange,
            LSPRange(
                start: LSPPosition(line: 4, character: 2),
                end: LSPPosition(line: 4, character: 6)
            )
        )
    }

    // MARK: - X-03 & V-P1-13: Multi-Window Document Reference Counting & Workspace Session Cleanup

    @MainActor
    func testMultiWindowDocumentReferenceCountingKeepsBufferUntilLastOwnerCloses() async {
        let manager = LSPManager.shared
        manager.shutdownAll()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-lsp-ref-\(UUID().uuidString)", isDirectory: true)
        let fileURL = root.appendingPathComponent("Shared.swift")
        let window1TabID = UUID()
        let window2TabID = UUID()

        // Same tab calling retain multiple times stays idempotent (count == 1)
        manager.retainOpenDocument(url: fileURL, ownerID: window1TabID)
        manager.retainOpenDocument(url: fileURL, ownerID: window1TabID)
        XCTAssertEqual(manager.openDocumentReferenceCount(for: fileURL), 1)

        // Second window opens the same file -> count == 2
        manager.retainOpenDocument(url: fileURL, ownerID: window2TabID)
        XCTAssertEqual(manager.openDocumentReferenceCount(for: fileURL), 2)

        // Cache latest buffer content
        manager.notifyDocumentChanged(url: fileURL, language: .swift, content: "let x = 42", workspaceRoot: root)
        XCTAssertEqual(manager.latestCachedContent(for: fileURL), "let x = 42")

        // Window 1 closes the tab -> count drops to 1, cached buffer must remain intact for Window 2
        manager.notifyDocumentClosed(url: fileURL, language: .swift, workspaceRoot: root, ownerID: window1TabID)
        XCTAssertEqual(manager.openDocumentReferenceCount(for: fileURL), 1)
        XCTAssertEqual(manager.latestCachedContent(for: fileURL), "let x = 42")

        // Window 2 closes the tab -> count reaches 0, cached buffer is released
        manager.notifyDocumentClosed(url: fileURL, language: .swift, workspaceRoot: root, ownerID: window2TabID)
        XCTAssertEqual(manager.openDocumentReferenceCount(for: fileURL), 0)
        XCTAssertNil(manager.latestCachedContent(for: fileURL))
    }

    @MainActor
    func testWorkspaceOwnerUnregistrationCleansUpCachedBuffers() {
        let manager = LSPManager.shared
        manager.shutdownAll()

        let rootA = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-lsp-rootA-\(UUID().uuidString)", isDirectory: true)
        let rootB = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-lsp-rootB-\(UUID().uuidString)", isDirectory: true)
        let fileA = rootA.appendingPathComponent("A.swift")
        let fileB = rootB.appendingPathComponent("B.swift")
        let win1 = UUID()
        let win2 = UUID()

        manager.registerWorkspaceOwner(rootA, ownerID: win1)
        manager.registerWorkspaceOwner(rootA, ownerID: win2)
        manager.notifyDocumentChanged(url: fileA, language: .swift, content: "a", workspaceRoot: rootA)
        manager.notifyDocumentChanged(url: fileB, language: .swift, content: "b", workspaceRoot: rootB)

        // Closing one of two windows on rootA keeps rootA intact
        manager.unregisterWorkspaceOwner(rootA, ownerID: win1)
        XCTAssertEqual(manager.latestCachedContent(for: fileA), "a")

        // Closing the last window on rootA shuts down rootA and evicts unreferenced rootA caches without touching rootB
        manager.unregisterWorkspaceOwner(rootA, ownerID: win2)
        XCTAssertNil(manager.latestCachedContent(for: fileA))
        XCTAssertEqual(manager.latestCachedContent(for: fileB), "b")
        XCTAssertFalse(manager.hasActiveServer(id: "sourcekit-lsp", workspaceRoot: rootA))

        manager.shutdownAll()
    }

    // MARK: - V-P0-06: Decoupled Write Queue & Request Cancellation Without Deadlock

    func testLSPConnectionCancelsInFlightRequestWithoutDeadlock() async throws {
        // Use `/bin/sleep 10` as a silent process that never answers requests
        let root = FileManager.default.temporaryDirectory
        let conn = try LSPServerConnection(
            serverID: "test-silent",
            executablePath: "/bin/sleep",
            arguments: ["10"],
            workspaceRoot: root
        )
        defer { conn.shutdownNow() }

        let task = Task {
            try await conn.hover(url: root.appendingPathComponent("Test.swift"), line: 0, character: 0)
        }

        // Give the request a moment to register, then cancel it
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()

        let start = Date()
        do {
            _ = try await task.value
            XCTFail("Expected hover request to be cancelled")
        } catch is CancellationError {
            // Expected fast cancellation
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        } catch {
            // Acceptable if process closed concurrently
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        }
    }
}
