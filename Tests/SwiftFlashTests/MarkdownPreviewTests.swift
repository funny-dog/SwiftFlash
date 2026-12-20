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

    func testInlineCodeSkipsImageParsingAndSafetyGuards() throws {
        // Inline code spans must not be parsed as image loads.
        let codeSegments = MarkdownDocument.extractInlineSegments("Use `![alt](https://example.com/a.png)` syntax")
        XCTAssertEqual(codeSegments.count, 1)
        if case .text(let value) = codeSegments[0] {
            XCTAssertTrue(value.contains("![alt](https://example.com/a.png)"))
        } else {
            XCTFail("Expected text segment")
        }

        // Quoted '>' inside <img> attributes should not truncate the tag.
        let imgSegments = MarkdownDocument.extractInlineSegments(#"<img alt="a > b" src="pic.png" width="200">"#)
        XCTAssertEqual(imgSegments.count, 1)
        if case .image(let item) = imgSegments[0] {
            XCTAssertEqual(item.source, "pic.png")
            XCTAssertEqual(item.alt, "a > b")
            XCTAssertEqual(item.requestedWidth, 200)
        } else {
            XCTFail("Expected image segment")
        }

        // Remote image URL policy rejects plaintext HTTP and private/loopback/metadata hosts.
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "http://example.com/a.png"))))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://127.0.0.1/a.png"))))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://169.254.169.254/latest/meta-data"))))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://10.0.0.5/a.png"))))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://192.168.1.1/a.png"))))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://[::1]/a.png"))))
        XCTAssertTrue(MarkdownPreviewSafety.isAllowedRemoteImageURL(try XCTUnwrap(URL(string: "https://raw.githubusercontent.com/a.png"))))

        // Content-Type rejects SVG/PDF.
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedImageContentType("image/svg+xml"))
        XCTAssertFalse(MarkdownPreviewSafety.isAllowedImageContentType("application/pdf"))
        XCTAssertTrue(MarkdownPreviewSafety.isAllowedImageContentType("image/png; charset=utf-8"))

        // Local file resolution rejects escaping relative paths and escaping symlinks.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("md-root-\(UUID().uuidString)", isDirectory: true)
        let outside = fm.temporaryDirectory.appendingPathComponent("md-outside-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: outside)
        }
        let secretFile = outside.appendingPathComponent("secret.png")
        try Data([0x01]).write(to: secretFile)
        let insideFile = root.appendingPathComponent("ok.png")
        try Data([0x02]).write(to: insideFile)
        let escapeLink = root.appendingPathComponent("link.png")
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: secretFile)

        XCTAssertNil(MarkdownPreviewSafety.resolvedLocalFileURL(source: "../\(outside.lastPathComponent)/secret.png", baseDirectory: root, allowedRoot: root))
        XCTAssertNil(MarkdownPreviewSafety.resolvedLocalFileURL(source: "link.png", baseDirectory: root, allowedRoot: root))
        XCTAssertNotNil(MarkdownPreviewSafety.resolvedLocalFileURL(source: "ok.png", baseDirectory: root, allowedRoot: root))
    }

    func testMermaidLanguageDetectionAndBundledScript() throws {
        XCTAssertTrue(MarkdownDocument.isMermaidLanguage("mermaid"))
        XCTAssertTrue(MarkdownDocument.isMermaidLanguage("  MERMAID  "))
        XCTAssertTrue(MarkdownDocument.isMermaidLanguage("mermaid,theme=dark"))
        XCTAssertTrue(MarkdownDocument.isMermaidLanguage("mmd"))
        XCTAssertFalse(MarkdownDocument.isMermaidLanguage("swift"))
        XCTAssertFalse(MarkdownDocument.isMermaidLanguage(""))
        XCTAssertFalse(MarkdownDocument.isMermaidLanguage(nil))

        let scriptURL = try XCTUnwrap(MarkdownMermaidRenderer.bundledMermaidScriptURL())
        let size = try XCTUnwrap(scriptURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(size, 500_000, "Bundled mermaid.min.js should be non-trivial")
    }

    @MainActor
    func testMermaidRendererProducesDiagramImageAndReportsSyntaxErrors() async throws {
        let theme = MermaidRenderTheme(
            cacheKey: "unit-test-dark",
            isDark: true,
            backgroundHex: "#0F172A",
            primaryTextHex: "#E2E8F0",
            secondaryTextHex: "#94A3B8",
            nodeBackgroundHex: "#1E293B",
            borderHex: "#334155",
            accentHex: "#38BDF8",
            fontFamily: "-apple-system, 'PingFang SC', sans-serif"
        )

        let flowchart = """
        flowchart LR
            A["App 入口"] --> B["WorkspaceState"]
            B --> C["Editor"]
            B --> D["LSP"]
        """
        let result = await MarkdownMermaidRenderer.shared.render(code: flowchart, theme: theme)
        guard case .success(let image) = result else {
            return XCTFail("Expected Mermaid render success, got \(result)")
        }
        XCTAssertGreaterThan(image.size.width, 100)
        XCTAssertGreaterThan(image.size.height, 60)

        // Ensure snapshot contains non-uniform pixels (not a blank transparent/solid frame).
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            XCTAssertGreaterThan(png.count, 1000, "Rendered PNG should not be trivially empty")
        } else {
            XCTFail("Failed to encode rendered Mermaid image as PNG")
        }

        // Also render sequenceDiagram with CJK labels.
        let seq = """
        sequenceDiagram
            participant Ed as FlashTextView
            participant LSP as LSPManager
            Ed->>LSP: 增量变更 (didChange)
            LSP-->>Ed: 诊断回传 (diagnostics)
        """
        let seqResult = await MarkdownMermaidRenderer.shared.render(code: seq, theme: theme)
        guard case .success(let seqImage) = seqResult else {
            return XCTFail("Expected sequenceDiagram render success, got \(seqResult)")
        }
        XCTAssertGreaterThan(seqImage.size.width, 120)

        // Cached hit should be immediately available.
        XCTAssertNotNil(MarkdownMermaidRenderer.shared.cachedImage(code: flowchart, themeKey: theme.cacheKey))

        let invalid = "not_a_valid_diagram {{{{"
        let failureResult = await MarkdownMermaidRenderer.shared.render(code: invalid, theme: theme)
        if case .success = failureResult {
            XCTFail("Expected syntax error for invalid Mermaid diagram")
        }
    }

    func testParseRecordsAccurateSourceLineRanges() {
        let source = [
            "# Title",                 // 1
            "",                        // 2
            "First paragraph",         // 3
            "continued line.",         // 4
            "",                        // 5
            "```swift",                // 6
            "let a = 1",               // 7
            "let b = 2",               // 8
            "```",                     // 9
            "",                        // 10
            "> quoted text",           // 11
            "",                        // 12
            "- item one",              // 13
            "- item two",              // 14
            "",                        // 15
            "---",                     // 16
            "",                        // 17
            "| A | B |",               // 18
            "| - | - |",               // 19
            "| 1 | 2 |"                // 20
        ].joined(separator: "\n")

        let doc = MarkdownDocument.parse(source)
        XCTAssertEqual(doc.lineCount, 20)
        XCTAssertEqual(doc.blockSpans.count, doc.blocks.count)
        XCTAssertEqual(doc.blockSpans.count, 7)

        XCTAssertEqual(doc.blockSpans[0].startLine, 1)
        XCTAssertEqual(doc.blockSpans[0].endLine, 1)
        XCTAssertEqual(doc.blockSpans[1].startLine, 3)
        XCTAssertEqual(doc.blockSpans[1].endLine, 4)
        XCTAssertEqual(doc.blockSpans[2].startLine, 6)
        XCTAssertEqual(doc.blockSpans[2].endLine, 9)
        XCTAssertEqual(doc.blockSpans[3].startLine, 11)
        XCTAssertEqual(doc.blockSpans[3].endLine, 11)
        XCTAssertEqual(doc.blockSpans[4].startLine, 13)
        XCTAssertEqual(doc.blockSpans[4].endLine, 14)
        XCTAssertEqual(doc.blockSpans[5].startLine, 16)
        XCTAssertEqual(doc.blockSpans[5].endLine, 16)
        XCTAssertEqual(doc.blockSpans[6].startLine, 18)
        XCTAssertEqual(doc.blockSpans[6].endLine, 20)
    }

    func testMarkdownScrollMapperBidirectionalMapping() {
        var lines: [String] = []
        for idx in 1...10 {
            lines.append("## Section \(idx)")
            lines.append("")
            lines.append("Line A of section \(idx)")
            lines.append("Line B of section \(idx)")
            lines.append("Line C of section \(idx)")
            lines.append("")
        }
        let doc = MarkdownDocument.parse(lines.joined(separator: "\n"))
        XCTAssertEqual(doc.blockSpans.count, 20)

        let target47 = MarkdownScrollMapper.previewTarget(forSourceLine: 47, in: doc)
        XCTAssertNotNil(target47)
        if let target47 {
            let mappedBack = MarkdownScrollMapper.sourceLine(
                forBlockID: target47.blockID,
                fractionWithinBlock: target47.fractionWithinBlock,
                in: doc
            )
            XCTAssertTrue(abs(mappedBack - 47) <= 2, "Expected round-trip near line 47, got \(mappedBack)")
        }

        // Blank gap line between blocks snaps to next block start.
        let gapTarget = MarkdownScrollMapper.previewTarget(forSourceLine: 2, in: doc)
        XCTAssertEqual(gapTarget?.blockID, doc.blockSpans[1].blockID)
        XCTAssertEqual(gapTarget?.fractionWithinBlock, 0)

        // Clamping beyond bounds.
        let beforeStart = MarkdownScrollMapper.previewTarget(forSourceLine: -5, in: doc)
        XCTAssertEqual(beforeStart?.blockID, doc.blockSpans.first?.blockID)
        let afterEnd = MarkdownScrollMapper.previewTarget(forSourceLine: 999, in: doc)
        XCTAssertEqual(afterEnd?.blockID, doc.blockSpans.last?.blockID)
        XCTAssertEqual(afterEnd?.fractionWithinBlock, 1)

        // Empty doc safety.
        XCTAssertNil(MarkdownScrollMapper.previewTarget(forSourceLine: 10, in: .empty))
    }
}
