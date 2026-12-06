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
}
