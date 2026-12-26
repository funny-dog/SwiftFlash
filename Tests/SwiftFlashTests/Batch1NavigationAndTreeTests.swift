import AppKit
import SwiftUI
import XCTest
@testable import SwiftFlash

@MainActor
final class Batch1NavigationAndTreeTests: XCTestCase {
    private var tempDir: URL!
    private var storageDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var workspace: WorkspaceState!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashBatch1Nav-\(UUID().uuidString)", isDirectory: true)
        tempDir = base.appendingPathComponent("Workspace", isDirectory: true)
        storageDir = base.appendingPathComponent("TagsStore", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        suiteName = "dev.swiftflash.tests.batch1nav.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        workspace = WorkspaceState(
            initialURL: tempDir,
            userDefaults: defaults,
            restoreLastProjectIfNil: false,
            fileTagsStorageDirectory: storageDir
        )
    }

    override func tearDown() async throws {
        workspace.teardownResources()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir.deletingLastPathComponent())
    }

    @discardableResult
    private func writeFile(_ relPath: String, content: String = "// test\n") throws -> URL {
        let url = tempDir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.standardized
    }

    // MARK: - 1. Breadcrumbs

    func testBreadcrumbPathModelBuildsRealPathsAndExcludesVirtualTabs() throws {
        let deepFile = try writeFile("Packages/Core/Feature/Sub/Index.swift", content: "struct Index {}\n")
        workspace.reloadWorkspace(refreshGit: false)
        workspace.openFile(url: deepFile)

        let realTab = try XCTUnwrap(workspace.activeTab)
        let model = try XCTUnwrap(BreadcrumbPathModel.build(
            for: realTab,
            workspaceRoot: workspace.rootURL,
            hasWorkspaceOpen: workspace.hasWorkspaceOpen
        ))
        XCTAssertEqual(model.directories.map(\.name), ["Packages", "Core", "Feature", "Sub"])
        XCTAssertEqual(model.file.name, "Index.swift")
        XCTAssertEqual(
            model.directories.last?.currentChildCanonicalPath,
            deepFile.resolvingSymlinksInPath().standardized.path
        )

        // Virtual tabs without real file paths must return nil (no invalid breadcrumb controls).
        let virtualTab = EditorTab(
            id: UUID(),
            url: nil,
            virtualKey: "git-diff:Index.swift",
            title: "Diff — Index.swift",
            content: "@@ -1 +1 @@\n",
            savedContent: "",
            language: .diff
        )
        XCTAssertNil(BreadcrumbPathModel.build(
            for: virtualTab,
            workspaceRoot: workspace.rootURL,
            hasWorkspaceOpen: true
        ))

        // Untitled buffers without file URL also return nil for directory path model.
        workspace.createNewUntitledFile()
        let untitledTab = try XCTUnwrap(workspace.focusedTab)
        XCTAssertNil(BreadcrumbPathModel.build(
            for: untitledTab,
            workspaceRoot: workspace.rootURL,
            hasWorkspaceOpen: true
        ))
    }

    func testBreadcrumbDirectoryChildrenMarksCurrentPathAndSortsDirectoriesFirst() throws {
        let fileA = try writeFile("Modules/Alpha/Index.swift", content: "struct AlphaIndex {}\n")
        _ = try writeFile("Modules/Beta/Index.swift", content: "struct BetaIndex {}\n")
        _ = try writeFile("Modules/README.md", content: "# Modules\n")
        workspace.reloadWorkspace(refreshGit: false)

        let modulesDir = tempDir.appendingPathComponent("Modules", isDirectory: true).standardized
        let entries = workspace.breadcrumbChildren(of: modulesDir, activeFileURL: fileA)
        XCTAssertEqual(entries.map(\.name), ["Alpha", "Beta", "README.md"])
        XCTAssertEqual(entries.map(\.isDirectory), [true, true, false])
        XCTAssertEqual(entries.map(\.isCurrentPath), [true, false, false])

        let alphaDir = tempDir.appendingPathComponent("Modules/Alpha", isDirectory: true).standardized
        let alphaEntries = workspace.breadcrumbChildren(of: alphaDir, activeFileURL: fileA)
        XCTAssertEqual(alphaEntries.map(\.name), ["Index.swift"])
        XCTAssertEqual(alphaEntries.map(\.isCurrentPath), [true])
    }

    func testBreadcrumbNarrowLayoutPrioritizesFilenameAndNearestDirectory() throws {
        let deepFile = try writeFile("a/b/c/d/VeryImportantFile.swift", content: "let x = 1\n")
        let tab = EditorTab(
            id: UUID(),
            url: deepFile,
            title: deepFile.lastPathComponent,
            content: "let x = 1\n",
            savedContent: "let x = 1\n",
            language: .swift
        )
        let model = try XCTUnwrap(BreadcrumbPathModel.build(
            for: tab,
            workspaceRoot: workspace.rootURL,
            hasWorkspaceOpen: true
        ))

        let measure: (String) -> CGFloat = { CGFloat($0.count) * 7.0 }

        // Wide width fits everything without ellipsis.
        let wide = BreadcrumbLayoutCalculator.resolve(model: model, availableWidth: 600, measureText: measure)
        XCTAssertTrue(wide.collapsedDirectories.isEmpty)
        XCTAssertEqual(wide.visibleDirectories.map(\.name), ["a", "b", "c", "d"])
        XCTAssertEqual(wide.file.name, "VeryImportantFile.swift")

        // Narrow width keeps filename and nearest directory ("d"), collapsing earlier ancestors into ellipsis.
        let narrow = BreadcrumbLayoutCalculator.resolve(model: model, availableWidth: 165, measureText: measure)
        XCTAssertEqual(narrow.collapsedDirectories.map(\.name), ["a", "b", "c"])
        XCTAssertEqual(narrow.visibleDirectories.map(\.name), ["d"])
        XCTAssertEqual(narrow.file.name, "VeryImportantFile.swift")
    }

    func testSplitPaneBreadcrumbActionsTargetClickedPane() throws {
        let fileA = try writeFile("Left/Index.swift", content: "struct LeftType {\n    func leftWork() {}\n}\n")
        let fileB = try writeFile("Right/Index.swift", content: "struct RightType {\n    func rightWork() {}\n}\n")
        let fileC = try writeFile("Right/Sibling.swift", content: "struct SiblingType {}\n")
        workspace.reloadWorkspace(refreshGit: false)

        workspace.openFile(url: fileA)
        let tabA = try XCTUnwrap(workspace.activeTab)
        workspace.openFile(url: fileB)
        let tabB = try XCTUnwrap(workspace.activeTab)

        // Put fileA in primary, fileB in secondary; focus primary.
        workspace.selectTab(id: tabA.id, in: .primary)
        workspace.openInSecondaryPane(tabID: tabB.id)
        workspace.focusPane(.primary)
        XCTAssertEqual(workspace.focusedEditorPane, .primary)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["LeftType", "leftWork"])

        // Clicking filename in the unfocused secondary pane opens outline for secondary pane's file!
        workspace.openSymbolOutline(forPane: .secondary)
        XCTAssertEqual(workspace.focusedEditorPane, .secondary)
        XCTAssertEqual(workspace.activeOverlay, .symbolOutline)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["RightType", "rightWork"])

        // Opening a sibling from primary pane's breadcrumb must open in primary without disturbing secondary.
        workspace.openFile(url: fileC, targetPane: .primary)
        XCTAssertEqual(workspace.activeTab?.url?.standardized.path, fileC.path)
        XCTAssertEqual(workspace.secondaryTab?.url?.standardized.path, fileB.path)
    }

    // MARK: - 2. Sidebar Outline & Async Symbol Guard

    func testSidebarOutlineDefaultsCollapsedAndPersists() {
        XCTAssertFalse(workspace.isSidebarOutlineExpanded)
        workspace.isSidebarOutlineExpanded = true

        let reloaded = WorkspaceState(
            initialURL: tempDir,
            userDefaults: defaults,
            restoreLastProjectIfNil: false,
            fileTagsStorageDirectory: storageDir
        )
        defer { reloaded.teardownResources() }
        XCTAssertTrue(reloaded.isSidebarOutlineExpanded)
    }

    func testMarkdownOutlineExtractsHeadingsAndIgnoresFencedCodeComments() {
        let md = """
        # Title One
        Intro paragraph.
        ```bash
        # Not a heading inside backticks
        echo hi
        ```
        ## Section Two
        ~~~python
        ## Also not a heading
        ~~~
        ### Subsection Three
        """
        let symbols = SymbolOutlineService.extractLocalSymbols(from: md, language: .markdown)
        XCTAssertEqual(symbols.map(\.name), ["Title One", "Section Two", "Subsection Three"])
        XCTAssertEqual(symbols.map(\.depth), [0, 1, 2])
        XCTAssertEqual(symbols.map(\.detail), ["H1", "H2", "H3"])
    }

    func testStaleAsyncSymbolRequestCannotOverwriteNewerFileOrNoSymbolFile() async throws {
        let swiftFile = try writeFile("Code.swift", content: "struct LocalFallback {}\n")
        let mdFile = try writeFile("Guide.md", content: "# Overview\n## Details\n")
        let plainFile = try writeFile("Notes.txt", content: "plain text with no symbols\n")
        workspace.reloadWorkspace(refreshGit: false)

        let slowContinuationBox = AsyncGate()
        workspace.documentSymbolsProvider = { url, _, _, _ in
            if url.lastPathComponent == "Code.swift" {
                await slowContinuationBox.wait()
                return [
                    LSPDocumentSymbol(
                        name: "StaleLSPSymbolFromCode",
                        detail: "struct",
                        kind: .struct,
                        range: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 10)),
                        selectionRange: LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 10)),
                        containerName: nil,
                        depth: 0
                    )
                ]
            }
            return []
        }

        // Open Swift file (starts slow LSP request), then quickly switch to Markdown, then plain text.
        workspace.openFile(url: swiftFile)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["LocalFallback"])

        workspace.openFile(url: mdFile)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["Overview", "Details"])

        workspace.openFile(url: plainFile)
        XCTAssertTrue(workspace.activeDocumentSymbols.isEmpty)
        XCTAssertNil(workspace.currentBreadcrumbSymbol)

        // Now release the stale Code.swift response and yield to MainActor.
        await slowContinuationBox.release()
        try? await Task.sleep(for: .milliseconds(30))

        // Must NOT pollute Notes.txt with stale symbols from Code.swift.
        XCTAssertEqual(workspace.focusedTab?.url?.lastPathComponent, "Notes.txt")
        XCTAssertTrue(workspace.activeDocumentSymbols.isEmpty)
        XCTAssertNil(workspace.currentBreadcrumbSymbol)
    }

    func testOutlineJumpRecordsNavigationHistoryAndTracksCursor() throws {
        let swiftFile = try writeFile(
            "Sample.swift",
            content: """
            struct First {
                func alpha() {
                    let a = 1
                }
                func beta() {
                    let b = 2
                }
            }
            """
        )
        workspace.reloadWorkspace(refreshGit: false)
        workspace.openFile(url: swiftFile)

        var jumpedTarget: (Int, Int?)? = nil
        workspace.onJumpToLocationRequested = { line, col in
            jumpedTarget = (line, col)
        }

        // Place cursor at line 2 (alpha), then jump to beta via outline.
        let tabID = try XCTUnwrap(workspace.focusedTabID)
        workspace.updateTabCursor(tabID: tabID, line: 2, column: 5, range: NSRange(location: 0, length: 0), pane: .primary)
        XCTAssertEqual(workspace.currentBreadcrumbSymbol?.name, "alpha")

        let betaSymbol = try XCTUnwrap(workspace.activeDocumentSymbols.first { $0.name == "beta" })
        workspace.jumpToOutlineSymbol(betaSymbol)

        XCTAssertEqual(jumpedTarget?.0, 5)
        XCTAssertEqual(workspace.currentBreadcrumbSymbol?.name, "beta")
        XCTAssertTrue(workspace.navigationHistory.canGoBack)
    }

    func testOutlineAutoScrollPolicyRespectsHoverAndManualScrollCooldown() {
        var policy = OutlineAutoScrollPolicy(suppressDurationSeconds: 4.0)
        XCTAssertTrue(policy.shouldAutoScroll(at: 100.0))

        policy.recordManualScroll(at: 100.0)
        XCTAssertFalse(policy.shouldAutoScroll(at: 102.0))
        XCTAssertTrue(policy.shouldAutoScroll(at: 104.5))

        policy.isPointerHovering = true
        XCTAssertFalse(policy.shouldAutoScroll(at: 120.0))

        policy.isPointerHovering = false
        policy.recordManualScroll(at: 120.0)
        policy.resetForDocumentChange()
        XCTAssertTrue(policy.shouldAutoScroll(at: 120.5))
    }

    // MARK: - 3. Compact Folders, On-Demand Loading, Inline Rename Un-compacting & Sticky Parents

    func testCompactFoldersOnDemandAndToggleBehavior() throws {
        _ = try writeFile("SingleChain/Level2/Level3/Leaf.swift", content: "let leaf = 1\n")
        _ = try writeFile("UnexpandedDeep/HiddenA/HiddenB/File.swift", content: "let h = 1\n")
        _ = try writeFile("WithSibling/OnlySub/File.swift", content: "let s = 1\n")
        _ = try writeFile("WithSibling/Sibling.swift", content: "let sib = 1\n")
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)

        // Collapsed directories MUST NOT be scanned to determine compaction!
        let singleChain = try XCTUnwrap(workspace.rootItems.first { $0.name == "SingleChain" })
        let unexpandedDeep = try XCTUnwrap(workspace.rootItems.first { $0.name == "UnexpandedDeep" })
        XCTAssertFalse(singleChain.isExpanded)
        XCTAssertNil(singleChain.children)
        XCTAssertNil(unexpandedDeep.children)

        // Expanding SingleChain on demand loads and compacts the single-directory chain, while UnexpandedDeep stays untouched.
        workspace.expandDirectoryOnDemand(singleChain, compactFolders: true)
        XCTAssertNil(unexpandedDeep.children, "Unexpanded sibling tree must never be scanned")

        let compactRows = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: true,
            inlineEdit: nil,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .all,
            visibleColorTagPaths: nil,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )

        let compactedRow = try XCTUnwrap(compactRows.first { $0.headItem?.name == "SingleChain" })
        XCTAssertEqual(compactedRow.segments.map(\.name), ["SingleChain", "Level2", "Level3"])
        XCTAssertEqual(compactedRow.depth, 0)
        let leafRow = try XCTUnwrap(compactRows.first { $0.primaryItem?.name == "Leaf.swift" })
        XCTAssertEqual(leafRow.depth, 1)

        // Directory with a visible sibling file MUST NOT merge.
        let withSibling = try XCTUnwrap(workspace.rootItems.first { $0.name == "WithSibling" })
        workspace.expandDirectoryOnDemand(withSibling, compactFolders: true)
        let rowsWithSibling = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: true,
            inlineEdit: nil,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .all,
            visibleColorTagPaths: nil,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )
        let siblingDirRow = try XCTUnwrap(rowsWithSibling.first { $0.headItem?.name == "WithSibling" })
        XCTAssertEqual(siblingDirRow.segments.map(\.name), ["WithSibling"])

        // Disabling compactFolders expands the chain back to individual nested rows.
        let uncompactedRows = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: false,
            inlineEdit: nil,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .all,
            visibleColorTagPaths: nil,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )
        let l1 = try XCTUnwrap(uncompactedRows.first { $0.primaryItem?.name == "SingleChain" })
        let l2 = try XCTUnwrap(uncompactedRows.first { $0.primaryItem?.name == "Level2" })
        let l3 = try XCTUnwrap(uncompactedRows.first { $0.primaryItem?.name == "Level3" })
        XCTAssertEqual([l1.depth, l2.depth, l3.depth], [0, 1, 2])
    }

    func testCompactFoldersRespectsFileTagFilterAndUncompactsForInlineRename() throws {
        let taggedFile = try writeFile("Pkg/Sub/Target.swift", content: "let t = 1\n")
        _ = try writeFile("Pkg/Other.swift", content: "let o = 1\n")
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)

        // Tag only Target.swift as red; filtering by red hides Pkg/Other.swift, leaving Sub as sole visible child of Pkg!
        workspace.setFileTag(.red, for: [taggedFile])
        workspace.setFileTagFilter(.color(.red))
        let pkg = try XCTUnwrap(workspace.rootItems.first { $0.name == "Pkg" })
        workspace.expandDirectoryOnDemand(pkg, compactFolders: true)

        let visibleColorPaths = workspace.fileTags.visiblePaths(matching: .red)
        let filteredRows = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: true,
            inlineEdit: nil,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .color(.red),
            visibleColorTagPaths: visibleColorPaths,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )
        let pkgRow = try XCTUnwrap(filteredRows.first { $0.headItem?.name == "Pkg" })
        XCTAssertEqual(pkgRow.segments.map(\.name), ["Pkg", "Sub"])

        // Initiating inline rename on intermediate directory "Pkg" (or "Sub") must un-compact the path.
        let subURL = tempDir.appendingPathComponent("Pkg/Sub", isDirectory: true).standardized
        workspace.beginInlineRename(at: subURL, isDirectory: true)
        let renameRows = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: true,
            inlineEdit: workspace.explorerInlineEdit,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .color(.red),
            visibleColorTagPaths: visibleColorPaths,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )
        XCTAssertTrue(renameRows.contains { $0.segments.map(\.name) == ["Pkg"] })
        XCTAssertTrue(renameRows.contains { $0.segments.map(\.name) == ["Sub"] })
    }

    func testStickyParentHeadersCapsAtTwoScrolledOutLayers() throws {
        for i in 1...12 {
            _ = try writeFile("L0/L1/L2/L3/File\(String(format: "%02d", i)).swift", content: "let x = \(i)\n")
        }
        _ = try writeFile("SiblingRoot/End.swift", content: "let end = 1\n")
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)

        // Expand L0 -> L1 -> L2 -> L3 without compaction so there are 4 nested directory levels.
        let deepDir = tempDir.appendingPathComponent("L0/L1/L2/L3", isDirectory: true).standardized
        workspace.expandDirectory(at: deepDir)

        let rows = FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: false,
            inlineEdit: nil,
            pendingPermanentDelete: nil,
            gitIgnoredPaths: [],
            fileTags: workspace.fileTags,
            fileTagFilter: .all,
            visibleColorTagPaths: nil,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )

        // At scroll top: no sticky parents.
        let atTop = FileTreeStickyHeaderCalculator.stickyAncestors(
            rows: rows,
            scrollOffsetY: 0,
            estimatedRowHeight: 24,
            topPadding: 4,
            maxLayers: 2
        )
        XCTAssertTrue(atTop.isEmpty)

        // Scrolled deep into File01..File12 (y = 140): all 4 ancestors scrolled out, capped to 2 deepest ("L2", "L3").
        let deepSticky = FileTreeStickyHeaderCalculator.stickyAncestors(
            rows: rows,
            scrollOffsetY: 140,
            estimatedRowHeight: 24,
            topPadding: 4,
            maxLayers: 2
        )
        XCTAssertEqual(deepSticky.count, 2)
        XCTAssertEqual(deepSticky.map(\.primaryItem.name), ["L2", "L3"])
    }

    func testRapidSwitchBetweenCodeMarkdownUntitledAndSplitNeverLeaksStaleOutline() throws {
        let codeURL = try writeFile("Src/Engine.swift", content: "struct Engine {\n    func run() {}\n}\n")
        let mdURL = try writeFile("Docs/Spec.md", content: "# Spec\n## Goals\n")
        let emptyURL = try writeFile("Docs/Plain.txt", content: "just plain text\n")
        workspace.reloadWorkspace(refreshGit: false)

        workspace.openFile(url: codeURL)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["Engine", "run"])

        workspace.openFile(url: mdURL)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["Spec", "Goals"])

        // Toggle split: secondary opens previously open tab or active tab; switching focus updates outline cleanly.
        workspace.toggleSplitEditor()
        XCTAssertTrue(workspace.isSplitEditorActive)
        XCTAssertEqual(workspace.focusedEditorPane, .secondary)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["Engine", "run"])

        // Switch secondary pane to plain text file -> outline must immediately clear.
        workspace.openFile(url: emptyURL, targetPane: .secondary)
        XCTAssertTrue(workspace.activeDocumentSymbols.isEmpty)
        XCTAssertNil(workspace.currentBreadcrumbSymbol)

        // Focus primary pane (Markdown) -> Markdown headings reappear.
        workspace.focusPane(.primary)
        XCTAssertEqual(workspace.activeDocumentSymbols.map(\.name), ["Spec", "Goals"])

        // Create new untitled buffer -> outline must immediately clear.
        workspace.createNewUntitledFile()
        XCTAssertTrue(workspace.activeDocumentSymbols.isEmpty)
        XCTAssertNil(workspace.currentBreadcrumbSymbol)
    }

    func testBatch1LocalizationKeysExistInEnglishAndSimplifiedChinese() {
        let keys = [
            "breadcrumb.directoryHelp",
            "breadcrumb.ellipsisHelp",
            "breadcrumb.fileOutlineHelp",
            "breadcrumb.emptyFolder",
            "breadcrumb.parentFolderHelp",
            "breadcrumb.collapsedParentsTitle",
            "sidebar.outline.title",
            "sidebar.outline.toggleHelp",
            "sidebar.outline.noFile",
            "sidebar.outline.empty",
            "sidebar.outline.openModalHelp",
            "tree.compactFolders",
            "tree.compactFoldersNote",
            "command.toggleCompactFolders",
            "status.compactFoldersEnabled",
            "status.compactFoldersDisabled"
        ]
        for key in keys {
            XCTAssertNotNil(LocalizationManager.defaultEnglishStrings[key], "Missing EN key: \(key)")
            XCTAssertNotNil(LocalizationManager.fallbackSimplifiedChineseStrings[key], "Missing ZH key: \(key)")
        }
    }

    func testOffscreenUIHostingClassicAndFloatingLayouts() throws {
        let originalStyle = ThemeManager.shared.windowLayoutStyle
        let originalCompact = ThemeManager.shared.editing.compactFolders
        defer {
            ThemeManager.shared.windowLayoutStyle = originalStyle
            ThemeManager.shared.editing.compactFolders = originalCompact
        }

        let leftFile = try writeFile(
            "Packages/Core/FeatureA/Nested/Index.swift",
            content: """
            struct FeatureA {
                func start() {}
                func render() {}
            }
            """
        )
        let rightFile = try writeFile(
            "Packages/Core/FeatureB/Deep/Index.swift",
            content: """
            struct FeatureB {
                func compute() {}
            }
            """
        )
        let mdFile = try writeFile(
            "Docs/Architecture/Guide.md",
            content: """
            # Architecture Guide
            Intro text.
            ```swift
            // # not a heading
            # FakeHeading
            ```
            ## File Tree
            ### Compact Folders
            ## Outline
            """
        )
        let plainFile = try writeFile("Docs/Notes.txt", content: "Plain text without symbols.\n")
        workspace.reloadWorkspace(resetExpansion: true, refreshGit: false)
        ThemeManager.shared.editing.compactFolders = true
        workspace.isSidebarOutlineExpanded = true

        // Expand deep branches so compact folders + indent guides render in the tree.
        workspace.revealFile(leftFile, explicit: false)
        workspace.revealFile(rightFile, explicit: false)

        // Open both identically named files in split panes.
        workspace.openFile(url: leftFile)
        let leftTab = try XCTUnwrap(workspace.activeTab)
        workspace.openFile(url: rightFile)
        let rightTab = try XCTUnwrap(workspace.activeTab)
        workspace.selectTab(id: leftTab.id, in: .primary)
        workspace.openInSecondaryPane(tabID: rightTab.id)
        workspace.focusPane(.primary)
        workspace.updateTabCursor(tabID: leftTab.id, line: 3, column: 5, range: NSRange(location: 0, length: 0), pane: .primary)

        let snapshotDir = ProcessInfo.processInfo.environment["SWIFTFLASH_SNAPSHOT_DIR"]

        func renderOffscreen(name: String, size: CGSize, style: WindowLayoutStyle) throws {
            ThemeManager.shared.windowLayoutStyle = style
            let rootView = HStack(spacing: 0) {
                SidebarView(workspace: workspace)
                    .frame(width: 240, height: size.height)
                EditorWorkspaceView(workspace: workspace)
                    .frame(width: max(320, size.width - 240), height: size.height)
            }
            .frame(width: size.width, height: size.height)

            let hosting = NSHostingView(rootView: rootView)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            hosting.layoutSubtreeIfNeeded()

            XCTAssertEqual(hosting.bounds.size.width, size.width, accuracy: 1)
            XCTAssertEqual(hosting.bounds.size.height, size.height, accuracy: 1)

            if let snapshotDir, !snapshotDir.isEmpty {
                let dirURL = URL(fileURLWithPath: snapshotDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: dirURL.appendingPathComponent("\(name).png"))
                    }
                }
            }
            window.orderOut(nil)
        }

        try renderOffscreen(name: "floating-split-wide", size: CGSize(width: 1120, height: 640), style: .floatingIslands)
        try renderOffscreen(name: "floating-split-narrow", size: CGSize(width: 780, height: 520), style: .floatingIslands)

        // Switch primary to Markdown and check Classic layout + outline headings.
        workspace.openFile(url: mdFile, targetPane: .primary)
        try renderOffscreen(name: "classic-markdown-split", size: CGSize(width: 1020, height: 600), style: .classic)

        // Switch to plain text file -> verify outline clears cleanly.
        workspace.openFile(url: plainFile, targetPane: .primary)
        XCTAssertTrue(workspace.activeDocumentSymbols.isEmpty)
        try renderOffscreen(name: "classic-nosymbol-narrow", size: CGSize(width: 780, height: 520), style: .classic)
    }
}

private actor AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}
