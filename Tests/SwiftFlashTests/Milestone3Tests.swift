import Foundation
import XCTest
@testable import SwiftFlash

final class Milestone3Tests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.swiftflash.test.m3.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    // MARK: - Task 3.1: SwiftPM & Single-File Swift Script Workflow

    func testSourceKitLSPInitializeParamsEnablesBackgroundIndexing() throws {
        let dir = try makeTempDir("m3-t31-init")
        defer { try? FileManager.default.removeItem(at: dir) }

        let skParams = LSPServerConnection.buildInitializeParams(serverID: "sourcekit-lsp", workspaceRoot: dir)
        let initOpts = try XCTUnwrap(skParams["initializationOptions"] as? [String: Any])
        XCTAssertEqual(initOpts["backgroundIndexing"] as? Bool, true)
        XCTAssertEqual(initOpts["backgroundPreparationMode"] as? String, "build")

        let pyParams = LSPServerConnection.buildInitializeParams(serverID: "pyright", workspaceRoot: dir)
        XCTAssertNil(pyParams["initializationOptions"])
    }

    func testSwiftPMDumpPackageTargetParsingAndTaskGeneration() throws {
        let json = """
        {
          "name": "DemoPkg",
          "targets": [
            {"name": "DemoCLI", "type": "executable"},
            {"name": "DemoCore", "type": "regular"},
            {"name": "DemoCoreTests", "type": "test"}
          ]
        }
        """
        let targets = ProjectTaskDetector.parseSwiftPMDumpPackageJSON(Data(json.utf8))
        XCTAssertEqual(targets, [
            SwiftPMTargetInfo(name: "DemoCLI", type: "executable"),
            SwiftPMTargetInfo(name: "DemoCoreTests", type: "test")
        ])

        let tasks = ProjectTaskDetector.tasks(fromSwiftPMTargets: targets)
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(tasks[0].command, "swift run DemoCLI")
        XCTAssertEqual(tasks[0].kind, .run)
        XCTAssertEqual(tasks[1].command, "swift test --filter DemoCoreTests")
        XCTAssertEqual(tasks[1].kind, .test)
    }

    func testSwiftTestDetectionFindsXCTestAndSwiftTestingFunctions() {
        let source = """
        import XCTest
        import Testing

        final class AuthTests: XCTestCase {
            func helper() {}

            func testLoginSuccess() {
                XCTAssertTrue(true)
            }
        }

        struct MathSuite {
            @Test("adds numbers")
            func additionWorks() {
                #expect(1 + 1 == 2)
            }
        }
        """
        let tests = ProjectTaskDetector.detectSwiftTests(in: source)
        XCTAssertEqual(tests.count, 2)
        XCTAssertEqual(tests[0].suiteName, "AuthTests")
        XCTAssertEqual(tests[0].testName, "testLoginSuccess")
        XCTAssertEqual(tests[0].lineIndex, 6)
        XCTAssertEqual(tests[0].filterExpression, "AuthTests/testLoginSuccess")

        XCTAssertEqual(tests[1].suiteName, "MathSuite")
        XCTAssertEqual(tests[1].testName, "additionWorks")
        XCTAssertEqual(tests[1].lineIndex, 13)
        XCTAssertEqual(tests[1].filterExpression, "MathSuite/additionWorks")
    }

    func testSwiftShebangScriptDetectionAndTaskCreation() throws {
        let dir = try makeTempDir("m3-t31-shebang")
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("deploy-tool")
        let body = "#!/usr/bin/env swift\nimport Foundation\nprint(\"hello\")\n"
        try body.write(to: scriptURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(CodeLanguage.detect(from: scriptURL, content: body), .swift)
        XCTAssertTrue(ProjectTaskDetector.fileHasSwiftShebang(scriptURL))

        let tasks = ProjectTaskDetector.detectTasks(in: dir, activeFileURL: scriptURL)
        XCTAssertTrue(tasks.contains(where: { $0.id == "file-swift-shebang" && $0.command.hasPrefix("swift ") }))
    }
}
