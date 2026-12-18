import Combine
import XCTest
@testable import SwiftFlash

final class MarkdownPreviewTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suiteNames: [String] = []

    override func tearDown() {
        for suite in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suiteNames.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    @MainActor
    private func makeIsolatedWorkspace() throws -> (WorkspaceState, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflash-md-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let suite = "dev.swiftflash.tests.md.\(UUID().uuidString)"
        suiteNames.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (WorkspaceState(initialURL: dir, userDefaults: defaults, restoreLastProjectIfNil: false), dir)
    }

    func testParsesCoreBlocksAndSkipsHTMLWrappers() {
        let source = """
        <div align="center">

        # Title #

        <!-- multi-line
        comment -->

        </div>

        Subtitle
        --------

        First line
        second line

        ---

        ![Logo](assets/logo.png "App Logo")
        """
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 5)

        guard case .heading(_, 1, "Title") = doc.blocks[0] else {
            return XCTFail("Expected H1 heading, got \(doc.blocks[0])")
        }
        guard case .heading(_, 2, "Subtitle") = doc.blocks[1] else {
            return XCTFail("Expected H2 setext heading, got \(doc.blocks[1])")
        }
        guard case .paragraph(_, "First line second line") = doc.blocks[2] else {
            return XCTFail("Expected joined paragraph, got \(doc.blocks[2])")
        }
        guard case .thematicBreak = doc.blocks[3] else {
            return XCTFail("Expected thematic break, got \(doc.blocks[3])")
        }
        guard case .images(_, let items) = doc.blocks[4], items.count == 1 else {
            return XCTFail("Expected single image block, got \(doc.blocks[4])")
        }
        XCTAssertEqual(items[0].alt, "Logo")
        XCTAssertEqual(items[0].source, "assets/logo.png")
    }

    func testParsesBalancedParenBadgeURLsLinkedBadgesHTMLImgAndInlineSegments() {
        let source = """
        ![platform](https://img.shields.io/badge/platform-macOS%2014%2B%20(Apple%20Silicon)-blue)
        [![CI](https://img.shields.io/badge/ci-pass-green)](https://github.com/example/repo) ![MIT](https://img.shields.io/badge/license-MIT-green)
        <img src="assets/shot.png" alt="Shot" width="240" />
        """
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 3)

        guard case .images(_, let badge) = doc.blocks[0], badge.count == 1 else {
            return XCTFail("Expected balanced-paren badge image, got \(doc.blocks[0])")
        }
        XCTAssertEqual(badge[0].source, "https://img.shields.io/badge/platform-macOS%2014%2B%20(Apple%20Silicon)-blue")

        guard case .images(_, let row) = doc.blocks[1], row.count == 2 else {
            return XCTFail("Expected row of 2 images, got \(doc.blocks[1])")
        }
        XCTAssertEqual(row[0].alt, "CI")
        XCTAssertEqual(row[0].linkURL, "https://github.com/example/repo")
        XCTAssertEqual(row[1].alt, "MIT")

        guard case .images(_, let htmlImg) = doc.blocks[2], htmlImg.count == 1 else {
            return XCTFail("Expected HTML img block, got \(doc.blocks[2])")
        }
        XCTAssertEqual(htmlImg[0].source, "assets/shot.png")
        XCTAssertEqual(htmlImg[0].alt, "Shot")
        XCTAssertEqual(htmlImg[0].requestedWidth, 240)

        let segments = MarkdownDocument.extractInlineSegments("Before ![icon](assets/a.png) after")
        XCTAssertEqual(segments.count, 3)
        guard case .text("Before ") = segments[0],
              case .image(let inlineItem) = segments[1],
              case .text(" after") = segments[2] else {
            return XCTFail("Unexpected inline segments: \(segments)")
        }
        XCTAssertEqual(inlineItem.source, "assets/a.png")
    }

    func testFencedCodeBlocksPreserveCommentsAndHashtags() {
        let source = """
        ```swift
        // comment
        # not a heading
        <div>raw</div>
        ```

        ~~~py
        print("unclosed")
        """
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 2)

        guard case .codeBlock(_, let lang1, let code1) = doc.blocks[0] else {
            return XCTFail("Expected swift code block")
        }
        XCTAssertEqual(lang1, "swift")
        XCTAssertEqual(MarkdownDocument.codeLanguage(for: lang1), .swift)
        XCTAssertEqual(code1, "// comment\n# not a heading\n<div>raw</div>")

        guard case .codeBlock(_, let lang2, let code2) = doc.blocks[1] else {
            return XCTFail("Expected python code block")
        }
        XCTAssertEqual(lang2, "py")
        XCTAssertEqual(MarkdownDocument.codeLanguage(for: lang2), .python)
        XCTAssertEqual(code2, "print(\"unclosed\")")
    }

    func testTablesHandleAlignmentsEscapedPipesAndPadding() {
        let source = """
        | Left | Center | Right |
        | :--- | :---: | ---: |
        | a \\| b | mid | 42 |
        | only one |
        """
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 1)

        guard case .table(_, let headers, let alignments, let rows) = doc.blocks[0] else {
            return XCTFail("Expected table block, got \(doc.blocks[0])")
        }
        XCTAssertEqual(headers, ["Left", "Center", "Right"])
        XCTAssertEqual(alignments, [.leading, .center, .trailing])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], ["a | b", "mid", "42"])
        XCTAssertEqual(rows[1], ["only one", "", ""])
    }

    func testListsTaskCheckboxesNestingAndThematicBreakClosure() {
        let source = """
        - [x] Done
          - Nested item
        - [ ] Pending

        - - -

        3. Third
        4. Fourth
        """
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 3)

        guard case .bulletList(_, let bulletItems) = doc.blocks[0] else {
            return XCTFail("Expected bullet list, got \(doc.blocks[0])")
        }
        XCTAssertEqual(bulletItems.count, 2)
        XCTAssertEqual(bulletItems[0].checked, true)
        XCTAssertEqual(bulletItems[0].text, "Done")
        XCTAssertEqual(bulletItems[0].children.count, 1)
        XCTAssertEqual(bulletItems[1].checked, false)
        XCTAssertEqual(bulletItems[1].text, "Pending")

        guard case .thematicBreak = doc.blocks[1] else {
            return XCTFail("Expected thematic break after list, got \(doc.blocks[1])")
        }
        guard case .orderedList(_, 3, let orderedItems) = doc.blocks[2] else {
            return XCTFail("Expected ordered list starting at 3, got \(doc.blocks[2])")
        }
        XCTAssertEqual(orderedItems.map(\.text), ["Third", "Fourth"])
    }

    func testBlockquoteParsesNestedContentAndNormalizesCRLF() {
        let source = "> # Quote Title\r\n> Body text\r\n"
        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.blocks.count, 1)
        guard case .blockquote(_, let inner) = doc.blocks[0] else {
            return XCTFail("Expected blockquote")
        }
        XCTAssertEqual(inner.count, 2)
        guard case .heading(_, 1, "Quote Title") = inner[0],
              case .paragraph(_, "Body text") = inner[1] else {
            return XCTFail("Unexpected nested blockquote blocks: \(inner)")
        }
    }

    @MainActor
    func testIndependentPreviewTabSurvivesClosingSourceAndResumesLiveSync() throws {
        let (workspace, dir) = try makeIsolatedWorkspace()
        let mdURL = dir.appendingPathComponent("README.md")
        let swiftURL = dir.appendingPathComponent("main.swift")
        try "# Hello".write(to: mdURL, atomically: true, encoding: .utf8)
        try "print(1)".write(to: swiftURL, atomically: true, encoding: .utf8)
        workspace.unsavedChangesPromptHandler = { _, _ in .dontSave }

        var emittedIDs: [UUID] = []
        let cancellable = workspace.markdownContentDidChange.sink { emittedIDs.append($0) }
        defer { cancellable.cancel() }

        // Non-markdown files do not open a preview tab.
        workspace.openFile(url: swiftURL)
        workspace.toggleMarkdownPreview()
        XCTAssertEqual(workspace.openTabs.count, 1)

        workspace.openFile(url: mdURL)
        guard let mdTabID = workspace.focusedTabID else {
            return XCTFail("Expected opened markdown tab")
        }
        workspace.closeTab(id: workspace.openTabs.first(where: { $0.url == swiftURL })!.id)

        // While preview is closed, typing must not emit preview updates.
        workspace.updateTabContent(tabID: mdTabID, newContent: "# Hello 1", sourcePane: .primary)
        XCTAssertTrue(emittedIDs.isEmpty)

        // Open independent preview tab side by side.
        workspace.toggleMarkdownPreview()
        XCTAssertTrue(workspace.isSplitEditorActive)
        XCTAssertEqual(workspace.openTabs.count, 2)
        guard let previewID = workspace.secondaryTabID,
              let previewTab = workspace.openTabs.first(where: { $0.id == previewID }) else {
            return XCTFail("Expected secondary preview tab")
        }
        XCTAssertTrue(previewTab.isMarkdownPreview)
        XCTAssertEqual(workspace.markdownPreviewSourceURL(for: previewID)?.standardized.path, mdURL.standardized.path)

        // Live edits emit updates only for the preview tab ID.
        workspace.updateTabContent(tabID: mdTabID, newContent: "# Hello 2", sourcePane: .primary)
        XCTAssertEqual(emittedIDs, [previewID])
        XCTAssertEqual(previewTab.content, "# Hello 2")

        // Closing the original source tab must NOT close the preview tab.
        workspace.closeTab(id: mdTabID)
        XCTAssertEqual(workspace.openTabs.map(\.id), [previewID])
        XCTAssertEqual(workspace.activeTabID, previewID)
        XCTAssertFalse(workspace.isSplitEditorActive)
        XCTAssertEqual(workspace.markdownPreviewSourceURL(for: previewID)?.standardized.path, mdURL.standardized.path)
        XCTAssertTrue(workspace.canOpenMarkdownSource(forPreviewTabID: previewID))

        // Reopening source beside preview resumes live syncing via sourceKey.
        workspace.openMarkdownSourceBeside(previewTabID: previewID)
        XCTAssertTrue(workspace.isSplitEditorActive)
        XCTAssertEqual(workspace.openTabs.count, 2)
        guard let reopenedID = workspace.activeTabID else {
            return XCTFail("Expected reopened source tab")
        }
        workspace.updateTabContent(tabID: reopenedID, newContent: "# Hello 3", sourcePane: .primary)
        XCTAssertEqual(emittedIDs, [previewID, previewID])
        XCTAssertEqual(previewTab.content, "# Hello 3")

        // Closing the preview tab leaves source tab intact and cleans metadata.
        workspace.closeTab(id: previewID)
        XCTAssertEqual(workspace.openTabs.map(\.id), [reopenedID])
        XCTAssertNil(workspace.markdownPreviewSources[previewID])
        XCTAssertFalse(workspace.isSplitEditorActive)
    }
}
