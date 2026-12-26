import XCTest
@testable import SwiftFlash

@MainActor
final class FileTagsTests: XCTestCase {
    private var rootA: URL!
    private var rootB: URL!
    private var storageDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashFileTags-\(UUID().uuidString)", isDirectory: true)
        rootA = base.appendingPathComponent("ProjectA", isDirectory: true)
        rootB = base.appendingPathComponent("ProjectB", isDirectory: true)
        storageDir = base.appendingPathComponent("AppSupportFileTags", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.filetags.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        let base = rootA.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: base)
    }

    private func writeFile(_ relPath: String, in root: URL, content: String = "// test\n") throws -> URL {
        let url = root.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.standardized
    }

    func testNormalizeRelativePathRejectsTraversalAndNormalizesSlashes() {
        XCTAssertEqual(ProjectFileTagsLoader.normalizeRelativePath("./Sources\\App/Main.swift/"), "Sources/App/Main.swift")
        XCTAssertEqual(ProjectFileTagsLoader.normalizeRelativePath("Sources//Models/./User.swift"), "Sources/Models/User.swift")
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath(""))
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath("   "))
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath("/abs/path.swift"))
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath("../escape.swift"))
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath("Sources/../escape.swift"))
        XCTAssertNil(ProjectFileTagsLoader.normalizeRelativePath("."))
    }

    func testPersistenceRecoveryAndProjectIsolation() throws {
        let fileA1 = try writeFile("Sources/App/Main.swift", in: rootA)
        let dirA = rootA.appendingPathComponent("Sources/Models", isDirectory: true).standardized
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        let fileB1 = try writeFile("Sources/Other.swift", in: rootB)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        ws.setFileTagLabels([.red: "精通", .yellow: "熟悉", .white: "了解"])
        ws.setFileTag(.red, for: [fileA1])
        ws.setFileTag(.yellow, for: [dirA])

        XCTAssertEqual(ws.fileTag(for: fileA1), .red)
        XCTAssertEqual(ws.fileTag(for: dirA), .yellow)
        XCTAssertEqual(ws.displayName(for: .red), "精通")
        XCTAssertEqual(ws.displayName(for: .yellow), "熟悉")
        XCTAssertEqual(ws.displayName(for: .white), "了解")

        // Tags MUST be stored in Application Support storage directory, NEVER inside the project repository.
        let legacyFile = ProjectFileTagsLoader.legacyFileURL(for: rootA)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile.path))
        let localFile = ProjectFileTagsLoader.fileURL(for: rootA, in: storageDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: localFile.path))
        let raw = try String(contentsOf: localFile, encoding: .utf8)
        XCTAssertTrue(raw.contains("Sources/App/Main.swift"))

        // Switching to ProjectB isolates tags and resets active filter.
        ws.setFileTagFilter(.color(.red))
        ws.switchProject(to: rootB)
        XCTAssertEqual(ws.fileTagFilter, .all)
        XCTAssertTrue(ws.fileTags.isEmpty)
        XCTAssertNil(ws.fileTag(for: fileB1))
        ws.setFileTag(.white, for: [fileB1])
        XCTAssertEqual(ws.fileTag(for: fileB1), .white)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ProjectFileTagsLoader.legacyFileURL(for: rootB).path))

        // Switching back restores ProjectA tags and custom labels.
        ws.switchProject(to: rootA)
        XCTAssertEqual(ws.fileTag(for: fileA1), .red)
        XCTAssertEqual(ws.fileTag(for: dirA), .yellow)
        XCTAssertEqual(ws.displayName(for: .red), "精通")

        // Restarting with a fresh WorkspaceState restores persisted tags from Application Support.
        let restarted = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        XCTAssertEqual(restarted.fileTag(for: fileA1), .red)
        XCTAssertEqual(restarted.fileTag(for: dirA), .yellow)
        XCTAssertEqual(restarted.displayName(for: .white), "了解")
    }

    func testBatchSetAndClearAndEmptyCleanup() throws {
        let f1 = try writeFile("A.swift", in: rootA)
        let f2 = try writeFile("B.swift", in: rootA)
        let f3 = try writeFile("C.swift", in: rootA)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        ws.setFileTag(.red, for: [f1, f2, f3])
        XCTAssertEqual(ws.fileTags.count(for: .red), 3)

        ws.setFileTag(.yellow, for: [f1, f2])
        XCTAssertEqual(ws.fileTag(for: f1), .yellow)
        XCTAssertEqual(ws.fileTag(for: f2), .yellow)
        XCTAssertEqual(ws.fileTag(for: f3), .red)

        ws.setFileTag(nil, for: [f1, f2, f3])
        XCTAssertTrue(ws.fileTags.isEmpty)
        let localFile = ProjectFileTagsLoader.fileURL(for: rootA, in: storageDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localFile.path))
    }

    func testRenameMoveAndDeleteSyncTagsSafely() throws {
        let oldDir = rootA.appendingPathComponent("Sources/Old", isDirectory: true).standardized
        let siblingDir = rootA.appendingPathComponent("Sources/OldExtra", isDirectory: true).standardized
        let nestedFile = try writeFile("Sources/Old/Sub/Item.swift", in: rootA)
        let siblingFile = try writeFile("Sources/OldExtra/Keep.swift", in: rootA)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        ws.reloadWorkspace(resetExpansion: true, refreshGit: false)
        ws.setFileTag(.red, for: [oldDir])
        ws.setFileTag(.yellow, for: [nestedFile])
        ws.setFileTag(.white, for: [siblingFile])

        // Inline rename file via commitExplorerInlineEdit.
        ws.beginInlineRename(at: nestedFile, isDirectory: false)
        ws.updateExplorerInlineDraft("RenamedItem.swift")
        XCTAssertTrue(ws.commitExplorerInlineEdit(cancelOnError: false))
        let renamedFile = rootA.appendingPathComponent("Sources/Old/Sub/RenamedItem.swift").standardized
        XCTAssertNil(ws.fileTag(for: nestedFile))
        XCTAssertEqual(ws.fileTag(for: renamedFile), .yellow)

        // Rename/move directory: remaps directory + children, does NOT touch OldExtra!
        let newDir = rootA.appendingPathComponent("Sources/New", isDirectory: true).standardized
        try FileManager.default.moveItem(at: oldDir, to: newDir)
        ws.updateOpenTabsForRenamedItem(from: oldDir, to: newDir, isDirectory: true)
        XCTAssertNil(ws.fileTag(for: oldDir))
        XCTAssertEqual(ws.fileTag(for: newDir), .red)
        let movedNested = rootA.appendingPathComponent("Sources/New/Sub/RenamedItem.swift").standardized
        XCTAssertNil(ws.fileTag(for: renamedFile))
        XCTAssertEqual(ws.fileTag(for: movedNested), .yellow)
        XCTAssertEqual(ws.fileTag(for: siblingFile), .white)
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingDir.path))

        // Delete directory recursively removes directory & child tags, preserves sibling.
        ws.closeOpenTabsForDeletedItem(at: newDir, isDirectory: true)
        XCTAssertNil(ws.fileTag(for: newDir))
        XCTAssertNil(ws.fileTag(for: movedNested))
        XCTAssertEqual(ws.fileTag(for: siblingFile), .white)
    }

    func testJSONImportFormatsAndMallForgeAliases() throws {
        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)

        // 1. Native format with custom labels.
        let nativeJSON = """
        {
          "version": 1,
          "labels": {
            "red": "精通",
            "yellow": "熟悉",
            "white": "了解"
          },
          "tags": {
            "Sources/Core/Engine.swift": "red",
            "./Sources/UI/Card.swift": "yellow",
            "../invalid.swift": "red"
          }
        }
        """
        let nativeRes = ws.importFileTags(from: Data(nativeJSON.utf8))
        XCTAssertEqual(nativeRes.tags.count, 2)
        XCTAssertEqual(nativeRes.skippedCount, 1)
        XCTAssertEqual(ws.displayName(for: .red), "精通")
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Core/Engine.swift"), .red)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/UI/Card.swift"), .yellow)

        // 2. Array-of-objects mastery table format (MallForge Tutorial style).
        let arrayJSON = """
        [
          { "path": "Sources/Order/OrderService.swift", "level": "精通" },
          { "file": "Sources/Cart/CartView.swift", "mastery": "熟悉" },
          { "relativePath": "Sources/Shared/Utils.swift", "color": "了解" },
          { "path": "Sources/UI/Card.swift", "tag": "none" },
          { "path": "Sources/Bad/Unknown.swift", "tag": "purple" }
        ]
        """
        let arrRes = ws.importFileTags(from: Data(arrayJSON.utf8))
        XCTAssertEqual(arrRes.tags.count, 3)
        XCTAssertEqual(arrRes.clearedPaths, ["Sources/UI/Card.swift"])
        XCTAssertEqual(arrRes.skippedCount, 1)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Order/OrderService.swift"), .red)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Cart/CartView.swift"), .yellow)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Shared/Utils.swift"), .white)
        XCTAssertNil(ws.fileTags.tag(forRelativePath: "Sources/UI/Card.swift"))

        // 3. Flat map format merging cleanly.
        let flatJSON = """
        {
          "Sources/Docs": "white",
          "Sources/Core/Router.swift": "熟悉"
        }
        """
        let flatRes = ws.importFileTags(from: Data(flatJSON.utf8))
        XCTAssertEqual(flatRes.tags.count, 2)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Docs"), .white)
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Core/Router.swift"), .yellow)

        // Verify persistence after reload.
        ws.reloadFileTags()
        XCTAssertEqual(ws.fileTags.tag(forRelativePath: "Sources/Order/OrderService.swift"), .red)
    }

    func testFilterVisiblePathsAndAutoExpandAncestors() throws {
        let deepRed = try writeFile("Sources/Feature/Sub/Target.swift", in: rootA)
        let otherWhite = try writeFile("Docs/Guide.md", in: rootA)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        ws.reloadWorkspace(resetExpansion: true, refreshGit: false)
        ws.setFileTag(.red, for: [deepRed])
        ws.setFileTag(.white, for: [otherWhite])

        let visibleRed = ws.fileTags.visiblePaths(matching: .red)
        XCTAssertEqual(visibleRed, Set([
            "Sources",
            "Sources/Feature",
            "Sources/Feature/Sub",
            "Sources/Feature/Sub/Target.swift"
        ]))

        ws.setFileTagFilter(.color(.red))
        XCTAssertEqual(ws.fileTagFilter, .color(.red))
        // Ancestor directories should be expanded automatically so nested tagged file is visible.
        let sourcesItem = ws.rootItems.first { $0.name == "Sources" }
        XCTAssertTrue(sourcesItem?.isExpanded == true)
        let featureItem = sourcesItem?.children?.first { $0.name == "Feature" }
        XCTAssertTrue(featureItem?.isExpanded == true)
        let subItem = featureItem?.children?.first { $0.name == "Sub" }
        XCTAssertTrue(subItem?.isExpanded == true)
    }

    func testFileTagLocalizationFormatSpecifiersMatch() {
        for (key, zhValue) in LocalizationManager.fallbackSimplifiedChineseStrings
        where key.hasPrefix("fileTag.") || key.hasPrefix("git.treeStatus.") {
            guard let enValue = LocalizationManager.defaultEnglishStrings[key] else {
                XCTFail("Missing English localization key for \(key)")
                continue
            }
            XCTAssertTrue(
                LocalizationManager.hasMatchingFormatSpecifiers(zhValue, reference: enValue),
                "Format specifier mismatch for \(key): en='\(enValue)' zh='\(zhValue)'"
            )
        }
    }

    private func makeGitChange(
        relPath: String,
        index: String,
        worktree: String,
        display: String,
        isUntracked: Bool = false,
        isConflicted: Bool = false
    ) -> GitChangedFileItem {
        GitChangedFileItem(
            id: relPath,
            url: rootA.appendingPathComponent(relPath).standardized,
            relativePath: relPath,
            fileName: (relPath as NSString).lastPathComponent,
            indexStatus: index,
            worktreeStatus: worktree,
            isStaged: !isUntracked && index != " " && index != "!",
            hasUnstagedChanges: isUntracked || (worktree != " " && worktree != "!"),
            isUntracked: isUntracked,
            displayStatus: display,
            isConflicted: isConflicted
        )
    }

    func testGitStatusResolutionAndThemeColors() {
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "a.swift", index: "A", worktree: " ", display: "A")), .added)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "u.swift", index: "?", worktree: "?", display: "?", isUntracked: true)), .untracked)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "m1.swift", index: " ", worktree: "M", display: "M")), .modified)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "m2.swift", index: "M", worktree: " ", display: "M")), .modified)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "m3.swift", index: "M", worktree: "M", display: "M")), .modified)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "am.swift", index: "A", worktree: "M", display: "M")), .modified)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "d1.swift", index: " ", worktree: "D", display: "D")), .deleted)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "d2.swift", index: "D", worktree: " ", display: "D")), .deleted)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "ad.swift", index: "A", worktree: "D", display: "D")), .deleted)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "c1.swift", index: "U", worktree: "U", display: "!", isConflicted: true)), .conflict)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "c2.swift", index: "A", worktree: "A", display: "!")), .conflict)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "c3.swift", index: "D", worktree: "D", display: "!")), .conflict)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "r1.swift", index: "R", worktree: " ", display: "R")), .renamed)
        XCTAssertEqual(FileTreeGitStatusKind.resolve(from: makeGitChange(relPath: "r2.swift", index: "R", worktree: "M", display: "M")), .renamed)

        // All four Git dot color buckets must remain distinct in both light and dark themes.
        for isDark in [false, true] {
            let green = FileTreeGitStatusKind.added.fillNSColor(isDark: isDark)
            let yellow = FileTreeGitStatusKind.modified.fillNSColor(isDark: isDark)
            let red = FileTreeGitStatusKind.deleted.fillNSColor(isDark: isDark)
            let blue = FileTreeGitStatusKind.renamed.fillNSColor(isDark: isDark)
            XCTAssertEqual(green, FileTreeGitStatusKind.untracked.fillNSColor(isDark: isDark))
            XCTAssertEqual(red, FileTreeGitStatusKind.conflict.fillNSColor(isDark: isDark))
            XCTAssertEqual(Set([green.hexString, yellow.hexString, red.hexString, blue.hexString]).count, 4)

            let tagRed = FileTagColor.red.textNSColor(isDark: isDark, isSelected: false).hexString
            let tagYellow = FileTagColor.yellow.textNSColor(isDark: isDark, isSelected: false).hexString
            let tagWhite = FileTagColor.white.textNSColor(isDark: isDark, isSelected: false).hexString
            XCTAssertEqual(Set([tagRed, tagYellow, tagWhite]).count, 3)
        }
    }

    func testLearningTagsAndGitStatusCoexistAcrossBranchSwitch() async throws {
        func runGit(_ args: [String], in dir: URL) -> Int32 {
            let res = GitService.runGit(args, in: dir, timeoutSeconds: 8)
            return res.exitCode
        }

        let cleanFile = try writeFile("Clean.swift", in: rootA, content: "let clean = 1\n")
        let trackedFile = try writeFile("Tracked.swift", in: rootA, content: "let v = 1\n")
        XCTAssertEqual(runGit(["init", "-b", "main"], in: rootA), 0)
        XCTAssertEqual(runGit(["config", "user.email", "test@example.com"], in: rootA), 0)
        XCTAssertEqual(runGit(["config", "user.name", "Test"], in: rootA), 0)
        XCTAssertEqual(runGit(["add", "Clean.swift", "Tracked.swift"], in: rootA), 0)
        XCTAssertEqual(runGit(["commit", "-m", "initial"], in: rootA), 0)

        // Create clean feature branch before modifying working tree.
        XCTAssertEqual(runGit(["branch", "feature-clean"], in: rootA), 0)

        // Modify Tracked.swift, stage Added.swift, leave Untracked.swift untracked.
        try "let v = 2\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        let addedFile = try writeFile("Added.swift", in: rootA, content: "let added = true\n")
        XCTAssertEqual(runGit(["add", "Added.swift"], in: rootA), 0)
        let untrackedFile = try writeFile("Untracked.swift", in: rootA, content: "let u = true\n")

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        let refreshed = expectation(description: "git refreshed")
        ws.refreshGitMetadata(includeDetails: true) {
            refreshed.fulfill()
        }
        await fulfillment(of: [refreshed], timeout: 5)

        // Set learning tags independently of Git status.
        ws.setFileTag(.red, for: [trackedFile, cleanFile])
        ws.setFileTag(.yellow, for: [addedFile])
        ws.setFileTag(.white, for: [untrackedFile])

        var statusMap = FileTreeGitStatusKind.buildStatusMap(from: ws.gitChanges)
        XCTAssertNil(statusMap[cleanFile.resolvingSymlinksInPath().standardized.path])
        XCTAssertEqual(statusMap[trackedFile.resolvingSymlinksInPath().standardized.path].flatMap(FileTreeGitStatusKind.resolve), .modified)
        XCTAssertEqual(statusMap[addedFile.resolvingSymlinksInPath().standardized.path].flatMap(FileTreeGitStatusKind.resolve), .added)
        XCTAssertEqual(statusMap[untrackedFile.resolvingSymlinksInPath().standardized.path].flatMap(FileTreeGitStatusKind.resolve), .untracked)

        // Clearing a learning tag does not affect Git status.
        ws.setFileTag(nil, for: [trackedFile])
        XCTAssertNil(ws.fileTag(for: trackedFile))
        statusMap = FileTreeGitStatusKind.buildStatusMap(from: ws.gitChanges)
        XCTAssertEqual(statusMap[trackedFile.resolvingSymlinksInPath().standardized.path].flatMap(FileTreeGitStatusKind.resolve), .modified)

        // Switching to a clean branch (after clearing dirty state) removes Git dots while keeping learning tags.
        XCTAssertEqual(runGit(["reset", "--hard", "HEAD"], in: rootA), 0)
        try? FileManager.default.removeItem(at: untrackedFile)
        XCTAssertEqual(runGit(["checkout", "feature-clean"], in: rootA), 0)
        let refreshedAfterSwitch = expectation(description: "git refreshed after branch switch")
        ws.refreshGitMetadata(includeDetails: true) {
            refreshedAfterSwitch.fulfill()
        }
        await fulfillment(of: [refreshedAfterSwitch], timeout: 5)

        statusMap = FileTreeGitStatusKind.buildStatusMap(from: ws.gitChanges)
        XCTAssertNil(statusMap[cleanFile.resolvingSymlinksInPath().standardized.path])
        XCTAssertNil(statusMap[trackedFile.resolvingSymlinksInPath().standardized.path])
        XCTAssertNil(statusMap[addedFile.resolvingSymlinksInPath().standardized.path])
        XCTAssertEqual(ws.fileTag(for: cleanFile), .red)
        XCTAssertEqual(ws.fileTag(for: addedFile), .yellow)

        // Switching project resets Git status cleanly without wiping ProjectA learning tags.
        ws.switchProject(to: rootB)
        XCTAssertTrue(ws.gitChanges.isEmpty)
        ws.switchProject(to: rootA)
        XCTAssertEqual(ws.fileTag(for: cleanFile), .red)
        XCTAssertEqual(ws.fileTag(for: addedFile), .yellow)
    }

    func testLegacyUntrackedFileTagsMigratesAndRemovesRepoFile() throws {
        func runGit(_ args: [String], in dir: URL) -> Int32 {
            GitService.runGit(args, in: dir, timeoutSeconds: 8).exitCode
        }
        let target = try writeFile("Sources/Main.swift", in: rootA)
        XCTAssertEqual(runGit(["init", "-b", "main"], in: rootA), 0)

        let legacyJSON = """
        {
          "version": 1,
          "labels": { "red": "精通", "yellow": "熟悉", "white": "了解" },
          "tags": { "Sources/Main.swift": "red" }
        }
        """
        let legacyURL = try writeFile(".swiftflash/file-tags.json", in: rootA, content: legacyJSON)
        let settingsURL = try writeFile(".swiftflash/settings.json", in: rootA, content: #"{"wordWrap":true}"#)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        XCTAssertEqual(ws.fileTag(for: target), .red)
        XCTAssertEqual(ws.displayName(for: .red), "精通")

        // New file exists in Application Support storage directory.
        let localURL = ProjectFileTagsLoader.fileURL(for: rootA, in: storageDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: localURL.path))
        // Untracked legacy file removed to prevent accidental Git commit; sibling settings.json preserved.
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))
    }

    func testLegacyTrackedFileTagsMigratesWithoutDeletingTrackedFile() throws {
        func runGit(_ args: [String], in dir: URL) -> Int32 {
            GitService.runGit(args, in: dir, timeoutSeconds: 8).exitCode
        }
        let target = try writeFile("Sources/Core.swift", in: rootA)
        let extra = try writeFile("Sources/Extra.swift", in: rootA)
        let legacyJSON = """
        {
          "version": 1,
          "labels": { "yellow": "熟悉" },
          "tags": { "Sources/Core.swift": "yellow" }
        }
        """
        let legacyURL = try writeFile(".swiftflash/file-tags.json", in: rootA, content: legacyJSON)

        XCTAssertEqual(runGit(["init", "-b", "main"], in: rootA), 0)
        XCTAssertEqual(runGit(["config", "user.email", "test@example.com"], in: rootA), 0)
        XCTAssertEqual(runGit(["config", "user.name", "Test"], in: rootA), 0)
        XCTAssertEqual(runGit(["add", "."], in: rootA), 0)
        XCTAssertEqual(runGit(["commit", "-m", "initial with tracked legacy tags"], in: rootA), 0)

        let ws = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        XCTAssertEqual(ws.fileTag(for: target), .yellow)
        XCTAssertEqual(ws.displayName(for: .yellow), "熟悉")
        // Tracked legacy file is NOT silently deleted from Git working tree.
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
        // Local edits write ONLY to Application Support and survive reload without being overwritten by legacy file.
        ws.setFileTag(.red, for: [extra])
        ws.setFileTag(nil, for: [target])
        let reloaded = WorkspaceState(initialURL: rootA, userDefaults: defaults, restoreLastProjectIfNil: false, fileTagsStorageDirectory: storageDir)
        XCTAssertNil(reloaded.fileTag(for: target))
        XCTAssertEqual(reloaded.fileTag(for: extra), .red)
    }
}

private extension NSColor {
    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return description }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
