import XCTest
@testable import SwiftFlash

@MainActor
final class Phase5IntegrationTests: XCTestCase {
    private func workspace() throws -> WorkspaceState {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "dev.swiftflash.tests." + UUID().uuidString
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return WorkspaceState(initialURL: root, userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                              restoreLastProjectIfNil: false)
    }

    func testUndoAndModeExitPublishCorrectState() throws {
        let ws = try workspace()
        defer { ws.teardownResources() }
        ws.createNewUntitledFile()
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.updateTabContent(tabID: id, newContent: String(repeating: "a", count: DocumentPolicy.byteLimit + 1), sourcePane: .primary)
        XCTAssertTrue(try XCTUnwrap(ws.focusedTab).isLargeFileMode)
        ws.updateTabContent(tabID: id, newContent: "", sourcePane: .primary)
        let tab = try XCTUnwrap(ws.focusedTab)
        XCTAssertFalse(tab.isLargeFileMode)
        XCTAssertFalse(tab.isDirty)
        XCTAssertEqual(tab.contentVersion, 2)
    }

    func testSameSizeSameTimestampExternalChangeBlocksAutosave() async throws {
        let ws = try workspace()
        defer { ws.teardownResources() }
        let url = ws.rootURL.appendingPathComponent("large.txt")
        let bytes = Data(repeating: 65, count: 1_048_577)
        try bytes.write(to: url)
        ws.openFile(url: url)
        await ws.openTasks[url.standardized]?.value
        let tab = try XCTUnwrap(ws.focusedTab)
        let date = try XCTUnwrap(tab.savedDiskSnapshot?.modificationDate)
        ws.updateTabContent(tabID: tab.id, newContent: "mine", sourcePane: .primary)
        let external = Data(repeating: 66, count: bytes.count)
        try external.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        XCTAssertFalse(ws.autoSaveTabIfNeeded(id: tab.id))
        XCTAssertEqual(try Data(contentsOf: url), external)
        XCTAssertEqual(ws.focusedTab?.content, "mine")
        XCTAssertTrue(try XCTUnwrap(ws.focusedTab).isDirty)
    }

    func testFailedSaveAsAndEncodingKeepBufferAndOriginal() throws {
        let ws = try workspace()
        defer { ws.teardownResources() }
        let url = ws.rootURL.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: url)
        ws.openFile(url: url)
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.updateTabContent(tabID: id, newContent: "你好🌏", sourcePane: .primary)
        XCTAssertFalse(ws.saveTabWithEncoding(.isoLatin1, for: id))
        XCTAssertFalse(ws.saveAs(id: id, to: ws.rootURL.appendingPathComponent("absent/new.txt")))
        XCTAssertEqual(ws.focusedTab?.encoding, .utf8)
        XCTAssertEqual(ws.focusedTab?.url, url)
        XCTAssertEqual(ws.focusedTab?.content, "你好🌏")
        XCTAssertTrue(try XCTUnwrap(ws.focusedTab).isDirty)
        XCTAssertEqual(try Data(contentsOf: url), Data("original".utf8))
    }

    func testDiscardedPreviewAndOldRootCannotWrite() async throws {
        let ws = try workspace()
        defer { ws.teardownResources() }
        let url = ws.rootURL.appendingPathComponent("sample.txt")
        try Data("foo".utf8).write(to: url)
        ws.openFile(url: url)
        let id = try XCTUnwrap(ws.focusedTabID)
        ws.updateTabContent(tabID: id, newContent: "foo unsaved", sourcePane: .primary)
        let matches = [SearchMatch(url: url, relativePath: "sample.txt", lineNumber: 1, linePreview: "foo")]
        let planResult = await ws.buildReplacePreviewPlan(from: matches, query: "foo", replacement: "bar")
        let plan = try XCTUnwrap(planResult)
        ws.unsavedChangesPromptHandler = { _, _ in .dontSave }
        XCTAssertEqual(ws.closeTab(id: id), .closed)
        let discarded = await ws.executeReplacePlan(plan)
        XCTAssertEqual(discarded.filesSkipped, 1)
        let diskPlanResult = await ws.buildReplacePreviewPlan(from: matches, query: "foo", replacement: "bar")
        let diskPlan = try XCTUnwrap(diskPlanResult)
        let next = ws.rootURL.appendingPathComponent("next", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        ws.switchProject(to: next)
        let switched = await ws.executeReplacePlan(diskPlan)
        XCTAssertTrue(switched.wasCancelled)
        XCTAssertEqual(try Data(contentsOf: url), Data("foo".utf8))
    }

    func testTaskTrustDependsOnEnvironmentAndDirectory() throws {
        let ws = try workspace()
        defer { ws.teardownResources() }
        var task = ProjectTask(id: "test", name: "test", command: "echo ok", kind: .run,
                               sourceLabel: "test", env: ["MODE": "a"], isCustom: true)
        let original = ProjectTaskTrustStore.commandFingerprint(for: task)
        task.env["MODE"] = "b"
        XCTAssertNotEqual(ProjectTaskTrustStore.commandFingerprint(for: task), original)
        task.env["MODE"] = "a"
        task.cwd = ws.rootURL
        XCTAssertNotEqual(ProjectTaskTrustStore.commandFingerprint(for: task), original)
        ws.taskRunner.lastRunTask = task
        ws.taskRunner.resetProject()
        XCTAssertNil(ws.taskRunner.lastRunTask)
    }
}
