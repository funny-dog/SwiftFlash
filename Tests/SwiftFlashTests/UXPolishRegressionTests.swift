import Foundation
import XCTest
@testable import SwiftFlash

final class UXPolishRegressionTests: XCTestCase {
    func testEditingPreferencesDecodesLegacyJSONWithoutNewFields() throws {
        let legacyJSON = #"{"wrap":true,"followFile":false,"width":2}"#
        let decoded = try JSONDecoder().decode(EditingPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.wrap)
        XCTAssertFalse(decoded.followFile)
        XCTAssertEqual(decoded.width, 2)
        XCTAssertTrue(decoded.markdownPreviewSyncScroll)
    }

    @MainActor
    func testFocusedFileURLFallsBackToMarkdownPreviewSourceAndRevealStandardizesPaths() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SwiftFlashUX-\(UUID().uuidString)")
        let docs = root.appendingPathComponent("docs")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let readme = root.appendingPathComponent("README.md")
        let arch = docs.appendingPathComponent("ARCHITECTURE.md")
        try "# README\n".write(to: readme, atomically: true, encoding: .utf8)
        try "# ARCH\n".write(to: arch, atomically: true, encoding: .utf8)

        let defaults = UserDefaults(suiteName: "SwiftFlashUXTests-\(UUID().uuidString)")!
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults, restoreLastProjectIfNil: false)

        ws.openFile(url: readme, recordHistory: false)
        let sourceTab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "README.md" }))
        let previewID = try XCTUnwrap(ws.openMarkdownPreview(for: sourceTab, fullOnly: true))
        XCTAssertEqual(ws.focusedTabID, previewID)
        XCTAssertNil(ws.focusedTab?.url)
        XCTAssertEqual(ws.focusedFileURL?.standardized.path, readme.standardized.path)

        // Reveal nested file with non-standardized relative segment.
        let unnormalized = docs.appendingPathComponent("..").appendingPathComponent("docs").appendingPathComponent("ARCHITECTURE.md")
        ws.revealFile(unnormalized, explicit: false)
        XCTAssertEqual(
            ws.explorerSelection.map { $0.resolvingSymlinksInPath().standardized.path },
            [arch.resolvingSymlinksInPath().standardized.path]
        )

        // Outside workspace with explicit=false should not alter statusMessage.
        ws.statusMessage = "clean"
        ws.revealFile(URL(fileURLWithPath: "/tmp/non-workspace-file.txt"), explicit: false)
        XCTAssertEqual(ws.statusMessage, "clean")

        // Split secondaryOpenFilePath tracks the unfocused pane.
        ws.openMarkdownSourceBeside(previewTabID: previewID)
        ws.focusPane(.primary)
        XCTAssertEqual(ws.focusedFileURL?.standardized.path, readme.standardized.path)
        XCTAssertEqual(ws.secondaryOpenFilePath, readme.standardized.path)
    }

    func testHorizontalScrollPolicyPreservesLineStartWhenPossible() {
        // Match fits in initial viewport -> keep x = 0 so column 0 is never clipped.
        XCTAssertEqual(
            EditorHorizontalScrollPolicy.targetOriginX(
                matchMinX: 120,
                matchMaxX: 200,
                visibleWidth: 320,
                currentOriginX: 80
            ),
            0
        )

        // Match sits past initial right edge -> scroll minimally right with left context.
        let scrolledX = EditorHorizontalScrollPolicy.targetOriginX(
            matchMinX: 460,
            matchMaxX: 520,
            visibleWidth: 320,
            currentOriginX: 0,
            leftContextPadding: 36,
            rightPadding: 24
        )
        XCTAssertEqual(scrolledX, 224)

        // Already visible in current horizontal viewport -> stay put.
        XCTAssertEqual(
            EditorHorizontalScrollPolicy.targetOriginX(
                matchMinX: 420,
                matchMaxX: 470,
                visibleWidth: 320,
                currentOriginX: 300
            ),
            300
        )

        // Match wider than viewport -> align near matchMinX minus leftContextPadding.
        XCTAssertEqual(
            EditorHorizontalScrollPolicy.targetOriginX(
                matchMinX: 500,
                matchMaxX: 1100,
                visibleWidth: 320,
                currentOriginX: 0,
                leftContextPadding: 36,
                rightPadding: 24
            ),
            464
        )
    }

    func testSearchMatchPreviewFormatterCropsLongLeadingText() {
        let line = String(repeating: "a", count: 50) + "TARGET_TOKEN" + " trailing"
        let originalRange = (line as NSString).range(of: "TARGET_TOKEN")
        let cropped = SearchMatchPreviewFormatter.croppedPreview(line: line, matchRange: originalRange)
        XCTAssertTrue(cropped.text.hasPrefix("…"))
        let shiftedRange = cropped.matchRange!
        XCTAssertEqual((cropped.text as NSString).substring(with: shiftedRange), "TARGET_TOKEN")

        let shortLine = "short TARGET_TOKEN"
        let shortRange = (shortLine as NSString).range(of: "TARGET_TOKEN")
        let untouched = SearchMatchPreviewFormatter.croppedPreview(line: shortLine, matchRange: shortRange)
        XCTAssertEqual(untouched.text, shortLine)
        XCTAssertEqual(untouched.matchRange, shortRange)
    }

    @MainActor
    func testCloseSplitPaneIndependentlyClosesPrimaryOrSecondary() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SwiftFlashSplitClose-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let readme = root.appendingPathComponent("README.md")
        try "# README\n".write(to: readme, atomically: true, encoding: .utf8)

        let defaults = UserDefaults(suiteName: "SwiftFlashSplitClose-\(UUID().uuidString)")!
        let ws = WorkspaceState(initialURL: root, userDefaults: defaults, restoreLastProjectIfNil: false)

        ws.openFile(url: readme, recordHistory: false)
        let sourceTab = try XCTUnwrap(ws.openTabs.first(where: { $0.url?.lastPathComponent == "README.md" }))
        let previewID = try XCTUnwrap(ws.openMarkdownPreview(for: sourceTab, fullOnly: false))
        XCTAssertTrue(ws.isSplitEditorActive)
        XCTAssertEqual(ws.activeTabID, sourceTab.id)
        XCTAssertEqual(ws.secondaryTabID, previewID)

        // Closing the left (primary) source pane keeps the right preview as the main view.
        ws.closeSplitPane(.primary)
        XCTAssertFalse(ws.isSplitEditorActive)
        XCTAssertEqual(ws.activeTabID, previewID)
        XCTAssertNil(ws.secondaryTabID)

        // Re-open split beside preview, then closing the right (secondary) pane keeps the left source.
        ws.openMarkdownSourceBeside(previewTabID: previewID)
        XCTAssertTrue(ws.isSplitEditorActive)
        XCTAssertEqual(ws.activeTabID, sourceTab.id)
        XCTAssertEqual(ws.secondaryTabID, previewID)

        ws.closeSplitPane(.secondary)
        XCTAssertFalse(ws.isSplitEditorActive)
        XCTAssertEqual(ws.activeTabID, sourceTab.id)
        XCTAssertNil(ws.secondaryTabID)
    }
}
