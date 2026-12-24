import XCTest
@testable import SwiftFlash

@MainActor
final class ExplorerInlineEditTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var workspace: WorkspaceState!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashInlineEdit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.inlineedit.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        workspace = WorkspaceState(initialURL: tempDir, userDefaults: defaults, restoreLastProjectIfNil: false)
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testInlineNewFileNestedPathCreatesOpensAndSelects() {
        workspace.beginInlineNewFile(inside: tempDir)
        XCTAssertNotNil(workspace.explorerInlineEdit)

        workspace.updateExplorerInlineDraft("Sub/Nested.swift")
        let finished = workspace.commitExplorerInlineEdit(cancelOnError: false)
        XCTAssertTrue(finished)
        XCTAssertNil(workspace.explorerInlineEdit)

        let expectedURL = tempDir.appendingPathComponent("Sub/Nested.swift").standardized
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedURL.path))
        XCTAssertEqual(workspace.focusedFileURL?.standardized.path, expectedURL.path)
        XCTAssertEqual(workspace.explorerSelection, [expectedURL])
    }

    func testInlineNewFileConflictWithDirectoryShowsInlineErrorOrCancelsOnBlur() {
        let dirURL = tempDir.appendingPathComponent("ExistingDir", isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        workspace.reloadWorkspace(refreshGit: false)

        workspace.beginInlineNewFile(inside: tempDir)
        workspace.updateExplorerInlineDraft("ExistingDir")
        let keepOpen = workspace.commitExplorerInlineEdit(cancelOnError: false)
        XCTAssertFalse(keepOpen)
        XCTAssertNotNil(workspace.explorerInlineEdit?.errorMessage)

        workspace.updateExplorerInlineDraft("ExistingDir")
        XCTAssertNil(workspace.explorerInlineEdit?.errorMessage)

        let cancelResult = workspace.commitExplorerInlineEdit(cancelOnError: true)
        XCTAssertTrue(cancelResult)
        XCTAssertNil(workspace.explorerInlineEdit)
    }

    func testInlineNewFolderAndDuplicateConflict() {
        workspace.beginInlineNewFolder(inside: tempDir)
        workspace.updateExplorerInlineDraft("Components/Buttons")
        XCTAssertTrue(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNil(workspace.explorerInlineEdit)

        let folderURL = tempDir.appendingPathComponent("Components/Buttons").standardized
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertEqual(Set(workspace.explorerSelection.map(\.path)), [folderURL.path])

        workspace.beginInlineNewFolder(inside: tempDir)
        workspace.updateExplorerInlineDraft("Components")
        XCTAssertFalse(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNotNil(workspace.explorerInlineEdit?.errorMessage)
    }

    func testInlineRenameFileUpdatesOpenTabAndRejectsInvalidNames() throws {
        let originalURL = tempDir.appendingPathComponent("Alpha.swift").standardized
        try "let a = 1".write(to: originalURL, atomically: true, encoding: .utf8)
        workspace.reloadWorkspace(refreshGit: false)
        workspace.openFile(url: originalURL)

        workspace.beginInlineRename(at: originalURL, isDirectory: false)
        XCTAssertEqual(workspace.explorerInlineEdit?.draftName, "Alpha.swift")

        workspace.updateExplorerInlineDraft("bad/name.swift")
        XCTAssertFalse(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNotNil(workspace.explorerInlineEdit?.errorMessage)

        workspace.updateExplorerInlineDraft("..")
        XCTAssertFalse(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNotNil(workspace.explorerInlineEdit?.errorMessage)

        workspace.updateExplorerInlineDraft("Beta.swift")
        XCTAssertTrue(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNil(workspace.explorerInlineEdit)

        let renamedURL = tempDir.appendingPathComponent("Beta.swift").standardized
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedURL.path))
        XCTAssertEqual(workspace.focusedFileURL?.standardized.path, renamedURL.path)
        XCTAssertEqual(workspace.explorerSelection, [renamedURL])
    }

    func testInlineRenameFolderAndCaseOnlyRename() throws {
        let fileURL = tempDir.appendingPathComponent("foo.swift").standardized
        try "let x = 1".write(to: fileURL, atomically: true, encoding: .utf8)
        let dirURL = tempDir.appendingPathComponent("OldFolder", isDirectory: true).standardized
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        workspace.reloadWorkspace(refreshGit: false)

        workspace.beginInlineRename(at: fileURL, isDirectory: false)
        workspace.updateExplorerInlineDraft("Foo.swift")
        XCTAssertTrue(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertNil(workspace.explorerInlineEdit)

        workspace.beginInlineRename(at: dirURL, isDirectory: true)
        workspace.updateExplorerInlineDraft("NewFolder")
        XCTAssertTrue(workspace.commitExplorerInlineEdit(cancelOnError: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("NewFolder").path))
    }

    func testExpandDirectoryAndCancelAndSwitchProjectClearsInlineEdit() throws {
        let nestedDir = tempDir.appendingPathComponent("A/B/C", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)

        let itemA = try XCTUnwrap(workspace.rootItems.first(where: { $0.name == "A" }))
        XCTAssertFalse(itemA.isExpanded)

        workspace.beginInlineNewFile(inside: nestedDir)
        XCTAssertTrue(itemA.isExpanded)
        let itemB = try XCTUnwrap(itemA.children?.first(where: { $0.name == "B" }))
        XCTAssertTrue(itemB.isExpanded)
        let itemC = try XCTUnwrap(itemB.children?.first(where: { $0.name == "C" }))
        XCTAssertTrue(itemC.isExpanded)
        XCTAssertNotNil(workspace.explorerInlineEdit)

        workspace.cancelExplorerInlineEdit()
        XCTAssertNil(workspace.explorerInlineEdit)

        workspace.beginInlineNewFolder(inside: tempDir)
        XCTAssertNotNil(workspace.explorerInlineEdit)
        let otherDir = tempDir.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        workspace.switchProject(to: otherDir)
        XCTAssertNil(workspace.explorerInlineEdit)
    }

    func testTrashFilesWithoutConfirmationAndUndoRestoresFile() throws {
        let fileURL = tempDir.appendingPathComponent("TrashMe.swift").standardized
        try "let t = 42".write(to: fileURL, atomically: true, encoding: .utf8)
        workspace.reloadWorkspace(refreshGit: false)
        workspace.openFile(url: fileURL)

        workspace.trashFiles([fileURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(workspace.focusedFileURL)
        let notice = try XCTUnwrap(workspace.explorerTrashUndoNotice)
        XCTAssertEqual(notice.summaryName, "TrashMe.swift")
        XCTAssertEqual(notice.items.count, 1)

        XCTAssertTrue(workspace.undoLastTrash())
        XCTAssertNil(workspace.explorerTrashUndoNotice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "let t = 42")
        XCTAssertEqual(Set(workspace.explorerSelection.map(\.path)), [fileURL.path])
    }

    func testPermanentDeleteInlineConfirmationFlowAndSwitchProjectCleanup() throws {
        let fileURL = tempDir.appendingPathComponent("DeleteMe.swift").standardized
        try "let d = 1".write(to: fileURL, atomically: true, encoding: .utf8)
        workspace.reloadWorkspace(refreshGit: false)

        workspace.beginInlineRename(at: fileURL, isDirectory: false)
        XCTAssertNotNil(workspace.explorerInlineEdit)

        workspace.requestPermanentDelete([fileURL], anchor: fileURL)
        XCTAssertNil(workspace.explorerInlineEdit)
        XCTAssertNotNil(workspace.explorerPendingPermanentDelete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        workspace.cancelPendingPermanentDelete()
        XCTAssertNil(workspace.explorerPendingPermanentDelete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        workspace.requestPermanentDelete([fileURL], anchor: fileURL)
        XCTAssertTrue(workspace.confirmPendingPermanentDelete())
        XCTAssertNil(workspace.explorerPendingPermanentDelete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let otherFile = tempDir.appendingPathComponent("KeepMe.swift").standardized
        try "let k = 2".write(to: otherFile, atomically: true, encoding: .utf8)
        workspace.reloadWorkspace(refreshGit: false)
        workspace.requestPermanentDelete([otherFile], anchor: otherFile)
        workspace.trashFiles([otherFile])
        XCTAssertNil(workspace.explorerPendingPermanentDelete)
        XCTAssertNotNil(workspace.explorerTrashUndoNotice)

        let otherDir = tempDir.appendingPathComponent("OtherProj", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        workspace.switchProject(to: otherDir)
        XCTAssertNil(workspace.explorerPendingPermanentDelete)
        XCTAssertNil(workspace.explorerTrashUndoNotice)
    }
}
