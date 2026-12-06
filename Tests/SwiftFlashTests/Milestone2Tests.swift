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
}
