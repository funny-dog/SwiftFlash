import Foundation
import XCTest
@testable import SwiftFlash

final class CLILaunchSupportTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDownWithError() throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashCLITest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testParseWaitStdinAndPathLineColumn() throws {
        let dir = try makeTempDir()
        let file = dir.appendingPathComponent("Sample.swift")
        try "line1\nline2\n".write(to: file, atomically: true, encoding: .utf8)

        let opts = CLILaunchSupport.parse(["--wait", "-", "\(file.path):42:7"])
        XCTAssertTrue(opts.waitForClose)
        XCTAssertTrue(opts.readStdin)
        XCTAssertEqual(opts.urls.count, 1)

        let parsed = WorkspaceState.parseExternalURL(opts.urls[0])
        XCTAssertEqual(parsed?.url.standardized.path, file.standardized.path)
        XCTAssertEqual(parsed?.line, 42)
        XCTAssertEqual(parsed?.column, 7)
    }

    func testParseShortWaitAndWaitFileFlags() {
        let opts = CLILaunchSupport.parse(["-w", "--wait-file=/tmp/sf-test-wait", "--stdin-file=/tmp/sf-test-in"])
        XCTAssertTrue(opts.waitForClose)
        XCTAssertEqual(opts.waitFilePath, "/tmp/sf-test-wait")
        XCTAssertTrue(opts.readStdin)
        XCTAssertEqual(opts.stdinFilePath, "/tmp/sf-test-in")
    }

    func testWrapperScriptSyntaxAndShellQuoting() throws {
        let dir = try makeTempDir()
        let script = CLILaunchSupport.wrapperScript(
            appBundlePath: "/tmp/$(id)/`uname`/SwiftFlash.app",
            commandName: "swiftflash"
        )
        XCTAssertTrue(script.contains("DEFAULT_APP_BUNDLE='/tmp/$(id)/`uname`/SwiftFlash.app'"))
        XCTAssertTrue(script.contains("--wait-file="))
        XCTAssertTrue(script.contains("--stdin-file="))

        let scriptURL = dir.appendingPathComponent("swiftflash")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let check = ProcessRunner.run(executablePath: "/bin/bash", arguments: ["-n", scriptURL.path], timeoutSeconds: 5)
        XCTAssertEqual(check.exitCode, 0, "Wrapper script failed bash -n: \(check.stderr)")
    }

    @MainActor
    func testCLIWaitTrackerSignalsSentinelOnTabClose() throws {
        let dir = try makeTempDir()
        let sentinel = dir.appendingPathComponent("wait.done").path
        let tabID = UUID()

        CLIWaitTracker.shared.register(waitFilePath: sentinel, for: tabID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel))

        CLIWaitTracker.shared.handleTabClosed(id: tabID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel))
    }
}
