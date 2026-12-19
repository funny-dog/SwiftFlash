import XCTest
@testable import SwiftFlash

@MainActor
final class Phase3TaskRunnerTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashPhase3Task-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.phase3task.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testCustomTasksJSONParsingVariablesAndInvalidEntries() throws {
        let json = """
        {
          "version": 1,
          "tasks": [
            {
              "label": "Run Script",
              "type": "process",
              "command": "/bin/echo",
              "args": ["${workspaceFolder}", "${fileBasename}"],
              "cwd": "${fileDirname}",
              "env": { "API_TOKEN": "topsecret", "MODE": "dev" },
              "group": "run"
            },
            {
              "label": "Broken Type",
              "type": "eval",
              "command": "echo nope"
            },
            {
              "label": "Shell Task",
              "type": "shell",
              "command": "echo ok",
              "group": "custom"
            }
          ]
        }
        """
        let activeFile = tempDir.appendingPathComponent("sub/hello.swift")
        let res = CustomTaskLoader.parseCustomTasksJSON(
            Data(json.utf8),
            workspaceRoot: tempDir,
            activeFileURL: activeFile
        )
        XCTAssertEqual(res.tasks.count, 2)
        XCTAssertEqual(res.errors.count, 1) // invalid type reported without dropping valid tasks

        let t0 = res.tasks[0]
        XCTAssertFalse(t0.usesShell)
        XCTAssertEqual(t0.kind, .run)
        XCTAssertEqual(t0.arguments, [tempDir.standardized.path, "hello.swift"])
        XCTAssertEqual(t0.cwd?.path, activeFile.deletingLastPathComponent().standardized.path)

        let redacted = CustomTaskLoader.redactedEnvDisplay(t0.env)
        XCTAssertEqual(redacted["API_TOKEN"], "••••••")
        XCTAssertEqual(redacted["MODE"], "dev")

        XCTAssertTrue(res.tasks[1].usesShell)
        XCTAssertEqual(res.tasks[1].kind, .custom)
    }

    func testUntrustedCustomTaskTrustStore() {
        let task = ProjectTask(
            id: "c1",
            name: "Danger",
            command: "echo hi",
            kind: .custom,
            sourceLabel: ".swiftflash/tasks.json",
            executable: "/bin/echo",
            arguments: ["hi"],
            usesShell: false,
            isCustom: true
        )
        XCTAssertFalse(ProjectTaskTrustStore.isTrusted(task: task, in: tempDir, userDefaults: defaults))
        ProjectTaskTrustStore.markTrusted(task: task, in: tempDir, userDefaults: defaults)
        XCTAssertTrue(ProjectTaskTrustStore.isTrusted(task: task, in: tempDir, userDefaults: defaults))

        // Modified command changes fingerprint -> untrusted again!
        var modified = task
        modified.arguments = ["other"]
        XCTAssertFalse(ProjectTaskTrustStore.isTrusted(task: modified, in: tempDir, userDefaults: defaults))
    }

    func testOutputLocationParserSupportsSpacesAndCJKAndMultipleLanguages() throws {
        let spaced = tempDir.appendingPathComponent("我的 目录/app test.swift")
        try FileManager.default.createDirectory(at: spaced.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "print(1)\n".data(using: .utf8)!.write(to: spaced)

        let swiftLoc = OutputLocationParser.parseLocation(
            from: "\(spaced.path):12:4: error: something failed",
            workspaceRoot: tempDir
        )
        XCTAssertEqual(swiftLoc?.url.standardized.path, spaced.standardized.path)
        XCTAssertEqual(swiftLoc?.line, 12)
        XCTAssertEqual(swiftLoc?.column, 4)

        let pyLoc = OutputLocationParser.parseLocation(
            from: "  File \"\(spaced.path)\", line 7, in <module>",
            workspaceRoot: tempDir
        )
        XCTAssertEqual(pyLoc?.url.standardized.path, spaced.standardized.path)
        XCTAssertEqual(pyLoc?.line, 7)

        let rustLoc = OutputLocationParser.parseLocation(
            from: " --> 我的 目录/app test.swift:3:9",
            workspaceRoot: tempDir
        )
        XCTAssertEqual(rustLoc?.line, 3)
        XCTAssertEqual(rustLoc?.column, 9)

        let tsLoc = OutputLocationParser.parseLocation(
            from: "我的 目录/app test.swift(5,2): error TS1234",
            workspaceRoot: tempDir
        )
        XCTAssertEqual(tsLoc?.line, 5)
        XCTAssertEqual(tsLoc?.column, 2)

        let ansiClean = TaskOutputTextSanitizer.stripANSI("\u{1B}[31merror:\u{1B}[0m boom")
        XCTAssertEqual(ansiClean, "error: boom")
        XCTAssertEqual(TaskOutputTextSanitizer.classifySeverity(text: ansiClean, isStderr: false), .error)
        XCTAssertEqual(TaskOutputTextSanitizer.classifySeverity(text: "warning: unused", isStderr: false), .warning)
    }

    func testTaskExecutionOutputIsolationAndCancellation() async throws {
        let runner = TaskRunnerState()
        let slowTask = ProjectTask(
            id: "slow",
            name: "Slow",
            command: "sleep 10",
            kind: .custom,
            sourceLabel: "test",
            executable: "/bin/sleep",
            arguments: ["10"],
            usesShell: false
        )
        runner.run(task: slowTask, in: tempDir)
        XCTAssertTrue(runner.isRunning)
        runner.stop()
        XCTAssertFalse(runner.isRunning)

        let fastTask = ProjectTask(
            id: "fast",
            name: "Fast",
            command: "echo done",
            kind: .run,
            sourceLabel: "test",
            executable: "/bin/echo",
            arguments: ["done"],
            usesShell: false
        )
        runner.run(task: fastTask, in: tempDir)
        let exp = expectation(description: "fast task exits")
        Task { @MainActor in
            for _ in 0..<40 {
                if !runner.isRunning && runner.lastExitCode == 0 {
                    exp.fulfill()
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        await fulfillment(of: [exp], timeout: 3.0)
        XCTAssertTrue(runner.outputLines.contains { $0.text == "done" })
    }
}
