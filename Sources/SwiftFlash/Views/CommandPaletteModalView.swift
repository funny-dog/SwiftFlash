import AppKit
import SwiftUI

struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let category: String
    let shortcut: String
    let icon: String
    let keywords: String
    let action: @MainActor () -> Void
}

struct CommandPaletteModalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var autoUpdater = AutoUpdateManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var countBox = SwitcherCountBox()
    @State private var eventMonitor: Any?
    @State private var discoveredScripts: [UserScriptItem] = []
    @FocusState private var isInputFocused: Bool

    private var allCommands: [PaletteCommand] {
        var commands: [PaletteCommand] = [
            PaletteCommand(id: "git.timeline.open", title: L10n("git.timeline.open"), category: "Git", shortcut: "",
                           icon: "clock.arrow.circlepath", keywords: "git history graph log") { workspace.openGitHistory() },
            PaletteCommand(id: "git.timeline.selection", title: L10n("git.timeline.selection"), category: "Git", shortcut: "",
                           icon: "text.line.first.and.arrowtriangle.forward", keywords: "git log selection lines") {
                workspace.openSelectionHistory()
            },
            PaletteCommand(id: "git.timeline.blame", title: L10n(workspace.showsLineBlame ? "git.timeline.hideBlame" : "git.timeline.showBlame"),
                           category: "Git", shortcut: "", icon: "person.text.rectangle", keywords: "git blame author") {
                workspace.showsLineBlame.toggle()
            },
            PaletteCommand(id: "explorer.newFile", title: L10n("explorer.context.newFile"), category: "File", shortcut: "", icon: "doc.badge.plus", keywords: "new file create explorer") {
                guard workspace.hasWorkspaceOpen else { return }
                let targetDir = workspace.explorerSelection.first.map {
                    WorkspaceState.isExistingDirectory($0) ? $0 : $0.deletingLastPathComponent()
                } ?? workspace.rootURL
                workspace.beginInlineNewFile(inside: targetDir)
            },
            PaletteCommand(id: "explorer.newFolder", title: L10n("explorer.context.newFolder"), category: "File", shortcut: "", icon: "folder.badge.plus", keywords: "new folder directory create explorer") {
                guard workspace.hasWorkspaceOpen else { return }
                let targetDir = workspace.explorerSelection.first.map {
                    WorkspaceState.isExistingDirectory($0) ? $0 : $0.deletingLastPathComponent()
                } ?? workspace.rootURL
                workspace.beginInlineNewFolder(inside: targetDir)
            },
            PaletteCommand(id: "file.compare", title: L10n("compare.title"), category: "File", shortcut: "", icon: "arrow.left.arrow.right", keywords: "compare files diff") { workspace.chooseFilesToCompare() },
            PaletteCommand(id: "file.open", title: L10n("file.open"), category: "File", shortcut: "⌘O", icon: "doc", keywords: "open files folder") { workspace.openFilesPanel() },
            PaletteCommand(id: "file.saveAs", title: L10n("file.saveAs"), category: "File", shortcut: "⌘⇧S", icon: "square.and.arrow.down", keywords: "save as") { workspace.saveAs() },
            PaletteCommand(id: "file.saveAll", title: L10n("file.saveAll"), category: "File", shortcut: "⌥⌘S", icon: "square.stack", keywords: "save all") { Task { await workspace.saveAll() } },
            PaletteCommand(id: "file.history", title: L10n("history.title"), category: "File", shortcut: "", icon: "clock.arrow.circlepath", keywords: "local history restore versions") {
                workspace.showFileHistory(for: workspace.focusedTab)
            },
            PaletteCommand(id: "file.revert", title: L10n("file.revert"), category: "File", shortcut: "", icon: "arrow.counterclockwise", keywords: "reload from disk") {
                if let tab = workspace.focusedTab { workspace.revertFile(tab) }
            },
            PaletteCommand(id: "tab.reopen", title: L10n("tab.reopen"), category: "File", shortcut: "⌘⇧T", icon: "arrow.uturn.backward", keywords: "reopen closed tab") { workspace.reopenClosedFile() },
            PaletteCommand(id: "tree.reveal", title: L10n("tree.reveal"), category: "File", shortcut: "", icon: "scope", keywords: "reveal in explorer") { workspace.revealFile(workspace.focusedFileURL) },
            PaletteCommand(
                id: "file.quickOpen",
                title: L10n("menu.view.quickOpen"),
                category: "File",
                shortcut: "⌘P",
                icon: "doc.text.magnifyingglass",
                keywords: "open file quick",
                action: { workspace.toggleOverlay(.quickOpen) }
            ),
            PaletteCommand(
                id: "symbols.outline",
                title: L10n("symbols.title"),
                category: "Go",
                shortcut: "⌘⇧O",
                icon: "list.bullet.indent",
                keywords: "symbol outline function class struct",
                action: { workspace.toggleOverlay(.symbolOutline) }
            ),
            PaletteCommand(
                id: "symbols.workspace",
                title: L10n("symbols.workspaceTitle"),
                category: "Go",
                shortcut: "⌘T",
                icon: "magnifyingglass.circle",
                keywords: "workspace symbol global type function class struct",
                action: { workspace.toggleOverlay(.workspaceSymbols) }
            ),
            PaletteCommand(
                id: "editor.format",
                title: L10n("menu.edit.formatDocument"),
                category: "Editor",
                shortcut: "⌥⇧F",
                icon: "wand.and.stars",
                keywords: "format pretty prettier swiftformat",
                action: { workspace.formatActiveDocument() }
            ),
            PaletteCommand(
                id: "editor.formatSelection",
                title: L10n("menu.edit.formatSelection"),
                category: "Editor",
                shortcut: "",
                icon: "wand.and.stars.inverse",
                keywords: "format selection range",
                action: { workspace.formatSelectionOrDocument() }
            ),
            PaletteCommand(
                id: "lsp.definition",
                title: L10n("menu.edit.goToDefinition"),
                category: "LSP",
                shortcut: "F12",
                icon: "arrow.right.circle",
                keywords: "definition jump goto",
                action: { workspace.onGoToDefinitionAction?() }
            ),
            PaletteCommand(
                id: "lsp.declaration",
                title: L10n("menu.go.declaration"),
                category: "LSP",
                shortcut: "",
                icon: "arrow.right.to.line",
                keywords: "declaration jump goto",
                action: { workspace.onGoToDeclarationAction?() }
            ),
            PaletteCommand(
                id: "lsp.typeDefinition",
                title: L10n("menu.go.typeDefinition"),
                category: "LSP",
                shortcut: "",
                icon: "cube",
                keywords: "type definition jump goto",
                action: { workspace.onGoToTypeDefinitionAction?() }
            ),
            PaletteCommand(
                id: "lsp.implementation",
                title: L10n("menu.go.implementation"),
                category: "LSP",
                shortcut: "",
                icon: "arrow.triangle.branch",
                keywords: "implementation override conforming",
                action: { workspace.onGoToImplementationAction?() }
            ),
            PaletteCommand(
                id: "lsp.peekDefinition",
                title: L10n("lsp.navigation.peekDefinition"),
                category: "LSP",
                shortcut: "",
                icon: "eye",
                keywords: "peek preview definition",
                action: { workspace.onPeekDefinitionAction?() }
            ),
            PaletteCommand(
                id: "lsp.references",
                title: L10n("menu.edit.findReferences"),
                category: "LSP",
                shortcut: "⇧F12",
                icon: "point.3.connected.trianglepath.dotted",
                keywords: "references usages callers",
                action: { workspace.onFindReferencesAction?() }
            ),
            PaletteCommand(
                id: "lsp.hover",
                title: L10n("menu.edit.showHover"),
                category: "LSP",
                shortcut: "⌘K",
                icon: "info.circle",
                keywords: "hover docs type info",
                action: { workspace.onShowHoverAction?() }
            ),
            PaletteCommand(
                id: "lsp.quickFix",
                title: L10n("menu.edit.quickFix"),
                category: "LSP",
                shortcut: "⌥↵",
                icon: "lightbulb",
                keywords: "quick fix code action refactor import fixit",
                action: { workspace.onRequestCodeActionsAction?() }
            ),
            PaletteCommand(
                id: "lsp.rename",
                title: L10n("menu.edit.renameSymbol"),
                category: "LSP",
                shortcut: "F2",
                icon: "pencil.line",
                keywords: "rename symbol refactor identifier",
                action: { workspace.onRequestRenameAction?() }
            ),
            PaletteCommand(
                id: "lsp.nextProblem",
                title: L10n("menu.go.nextProblem"),
                category: "Go",
                shortcut: "F8",
                icon: "exclamationmark.triangle",
                keywords: "next problem diagnostic error warning",
                action: { _ = workspace.jumpToDiagnostic(next: true) }
            ),
            PaletteCommand(
                id: "lsp.previousProblem",
                title: L10n("menu.go.previousProblem"),
                category: "Go",
                shortcut: "⇧F8",
                icon: "exclamationmark.triangle",
                keywords: "previous problem diagnostic error warning",
                action: { _ = workspace.jumpToDiagnostic(next: false) }
            ),
            PaletteCommand(
                id: "runner.runSwiftTestAtCursor",
                title: L10n("command.runTestAtCursor"),
                category: "Run",
                shortcut: "",
                icon: "play.circle.fill",
                keywords: "swift test xctest filter run unit test cursor",
                action: { workspace.onRunTestAtCursorAction?() }
            ),
            PaletteCommand(
                id: "nav.back",
                title: L10n("menu.go.back"),
                category: "Go",
                shortcut: "⌃-",
                icon: "chevron.backward",
                keywords: "navigate back history previous",
                action: { workspace.navigateBack() }
            ),
            PaletteCommand(
                id: "nav.forward",
                title: L10n("menu.go.forward"),
                category: "Go",
                shortcut: "⌃⇧-",
                icon: "chevron.forward",
                keywords: "navigate forward history next",
                action: { workspace.navigateForward() }
            ),
            PaletteCommand(
                id: "nav.history",
                title: L10n("command.showNavigationHistory"),
                category: "Go",
                shortcut: "",
                icon: "clock.arrow.circlepath",
                keywords: "navigation history jump list back forward locations",
                action: { workspace.toggleOverlay(.navigationHistory) }
            ),
            PaletteCommand(
                id: "bookmarks.toggle",
                title: L10n("command.toggleBookmark"),
                category: "Bookmarks",
                shortcut: "",
                icon: "bookmark",
                keywords: "bookmark toggle line add remove",
                action: { _ = workspace.toggleBookmark() }
            ),
            PaletteCommand(
                id: "bookmarks.list",
                title: L10n("command.showBookmarks"),
                category: "Bookmarks",
                shortcut: "",
                icon: "bookmark.fill",
                keywords: "bookmarks list show view jump",
                action: { workspace.toggleOverlay(.bookmarks) }
            ),
            PaletteCommand(
                id: "bookmarks.next",
                title: L10n("command.nextBookmark"),
                category: "Bookmarks",
                shortcut: "",
                icon: "chevron.down.circle",
                keywords: "bookmark next jump",
                action: { _ = workspace.jumpToAdjacentBookmark(next: true) }
            ),
            PaletteCommand(
                id: "bookmarks.previous",
                title: L10n("command.previousBookmark"),
                category: "Bookmarks",
                shortcut: "",
                icon: "chevron.up.circle",
                keywords: "bookmark previous prev jump",
                action: { _ = workspace.jumpToAdjacentBookmark(next: false) }
            ),
            PaletteCommand(
                id: "bookmarks.clearInvalid",
                title: L10n("command.clearInvalidBookmarks"),
                category: "Bookmarks",
                shortcut: "",
                icon: "bookmark.slash",
                keywords: "bookmarks clear remove invalid stale missing",
                action: { _ = workspace.removeInvalidBookmarks() }
            ),
            PaletteCommand(
                id: "editor.split",
                title: L10n("menu.view.toggleSplitEditor"),
                category: "View",
                shortcut: "⌘\\",
                icon: "rectangle.split.2x1",
                keywords: "split pane side by side editor",
                action: { workspace.toggleSplitEditor() }
            ),
            PaletteCommand(
                id: "markdown.preview",
                title: L10n("menu.view.toggleMarkdownPreview"),
                category: "View",
                shortcut: "⌘⇧V",
                icon: "eye",
                keywords: "markdown preview render md split",
                action: { workspace.toggleMarkdownPreview() }
            ),
            PaletteCommand(
                id: "markdown.fullPreview",
                title: L10n("editor.markdown.fullPreview"),
                category: "View",
                shortcut: "",
                icon: "doc.richtext",
                keywords: "markdown full preview render md",
                action: { workspace.toggleFullMarkdownPreview() }
            ),
            PaletteCommand(
                id: "window.new",
                title: L10n("menu.file.newWindow"),
                category: "Window",
                shortcut: "⌘⇧N",
                icon: "macwindow.badge.plus",
                keywords: "new window multi",
                action: { workspace.onNewWindowRequested?() }
            ),
            PaletteCommand(
                id: "file.openFolderNewWindow",
                title: L10n("menu.file.openFolderNewWindow"),
                category: "Window",
                shortcut: "",
                icon: "folder.badge.plus",
                keywords: "open folder new window project",
                action: { workspace.onOpenFolderInNewWindowRequested?() }
            ),
            PaletteCommand(
                id: "file.new",
                title: L10n("menu.file.new"),
                category: "File",
                shortcut: "⌘N",
                icon: "doc.badge.plus",
                keywords: "new untitled buffer",
                action: { workspace.createNewUntitledFile() }
            ),
            PaletteCommand(
                id: "cli.installSwiftFlash",
                title: L10n("command.installSwiftFlashCLI"),
                category: "Shell",
                shortcut: "",
                icon: "terminal",
                keywords: "swiftflash cli command path install shell terminal wait stdin git_editor",
                action: {
                    switch AppDelegate.installSwiftFlashCLI() {
                    case .success(let path):
                        workspace.statusMessage = L10n("status.cliNamedInstalledFormat", "swiftflash", path)
                    case .failure(let error):
                        workspace.statusMessage = L10n("status.cliNamedInstallFailedFormat", "swiftflash", error.localizedDescription)
                    }
                }
            ),
            PaletteCommand(
                id: "cli.installFlash",
                title: L10n("command.installFlashCLI"),
                category: "Shell",
                shortcut: "",
                icon: "terminal.fill",
                keywords: "flash cli command path install shell terminal",
                action: {
                    switch AppDelegate.installFlashCLI() {
                    case .success(let path):
                        workspace.statusMessage = L10n("status.cliInstalledFormat", path)
                    case .failure(let error):
                        workspace.statusMessage = L10n("status.cliInstallFailedFormat", error.localizedDescription)
                    }
                }
            ),
            PaletteCommand(
                id: "file.openFolder",
                title: L10n("menu.file.openFolder"),
                category: "File",
                shortcut: "",
                icon: "folder",
                keywords: "open directory project",
                action: { workspace.openFolderPanel() }
            ),
            PaletteCommand(
                id: "file.save",
                title: L10n("menu.file.save"),
                category: "File",
                shortcut: "⌘S",
                icon: "square.and.arrow.down",
                keywords: "save write file",
                action: { workspace.saveActiveTabWithOptionalFormatting() }
            ),
            PaletteCommand(
                id: "project.switch",
                title: L10n("menu.file.switchProject"),
                category: "Project",
                shortcut: "⌃⌘O",
                icon: "folder.badge.gearshape",
                keywords: "switch project recent",
                action: { workspace.toggleOverlay(.projectSwitcher) }
            ),
            PaletteCommand(
                id: "git.worktree",
                title: L10n("menu.view.switchWorktree"),
                category: "Git",
                shortcut: "⌘⇧W",
                icon: "arrow.up.right.and.arrow.down.left",
                keywords: "git worktree switch",
                action: { workspace.toggleOverlay(.worktreeSwitcher) }
            ),
            PaletteCommand(
                id: "git.branch",
                title: L10n("menu.view.switchBranch"),
                category: "Git",
                shortcut: "⌘⇧B",
                icon: "arrow.triangle.branch",
                keywords: "git branch checkout",
                action: { workspace.toggleOverlay(.branchSwitcher) }
            ),
            PaletteCommand(
                id: "git.panel",
                title: L10n("menu.view.toggleGitPanel"),
                category: "Git",
                shortcut: "⌃⇧G",
                icon: "arrow.triangle.pull",
                keywords: "git changes commit stage",
                action: { workspace.toggleDockPanel(.git) }
            ),
            PaletteCommand(
                id: "git.diff",
                title: L10n("git.diff.allUncommitted"),
                category: "Git",
                shortcut: "⌃⌘D",
                icon: "plusminus",
                keywords: "git diff all uncommitted changes review",
                action: { workspace.openGitDiffInEditor() }
            ),
            PaletteCommand(
                id: "search.workspace",
                title: L10n("menu.edit.findInWorkspace"),
                category: "Search",
                shortcut: "⌘⇧F",
                icon: "magnifyingglass",
                keywords: "global search find replace workspace",
                action: {
                    workspace.toggleDockPanel(.search)
                    workspace.searchFocusNonce &+= 1
                }
            ),
            PaletteCommand(
                id: "search.replacePreview",
                title: L10n("search.replacePreview.title"),
                category: "Search",
                shortcut: "",
                icon: "eye",
                keywords: "batch replace preview diff workspace",
                action: { workspace.startReplace(.preview) }
            ),
            PaletteCommand(
                id: "search.nextResult",
                title: L10n("search.nextResult"),
                category: "Search",
                shortcut: "",
                icon: "arrow.down",
                keywords: "next search match result",
                action: { workspace.selectNextSearchResult() }
            ),
            PaletteCommand(
                id: "search.prevResult",
                title: L10n("search.prevResult"),
                category: "Search",
                shortcut: "",
                icon: "arrow.up",
                keywords: "previous search match result",
                action: { workspace.selectPreviousSearchResult() }
            ),
            PaletteCommand(
                id: "git.conflict.next",
                title: L10n("git.conflict.next"),
                category: "Git",
                shortcut: "",
                icon: "exclamationmark.triangle",
                keywords: "next merge conflict",
                action: { workspace.jumpToAdjacentMergeConflict(next: true) }
            ),
            PaletteCommand(
                id: "git.conflict.prev",
                title: L10n("git.conflict.prev"),
                category: "Git",
                shortcut: "",
                icon: "exclamationmark.triangle",
                keywords: "previous merge conflict",
                action: { workspace.jumpToAdjacentMergeConflict(next: false) }
            ),
            PaletteCommand(
                id: "git.stash",
                title: L10n("git.tab.stash"),
                category: "Git",
                shortcut: "",
                icon: "tray.full",
                keywords: "git stash list pop apply drop",
                action: {
                    workspace.gitPanelTab = .stash
                    workspace.toggleDockPanel(.git)
                    workspace.refreshGitStashes()
                }
            ),
            PaletteCommand(
                id: "run.rerunLast",
                title: L10n("runner.rerunLast"),
                category: "Run",
                shortcut: "",
                icon: "arrow.clockwise.circle",
                keywords: "rerun repeat last task",
                action: { workspace.rerunLastTask() }
            ),
            PaletteCommand(
                id: "settings.reloadProject",
                title: L10n("settings.reloadProject"),
                category: "Settings",
                shortcut: "",
                icon: "gearshape.arrow.triangle.2.circlepath",
                keywords: "reload project settings.json",
                action: { workspace.reloadProjectSettings() }
            ),
            PaletteCommand(
                id: "fileTag.importJSON",
                title: L10n("fileTag.menu.importJSON"),
                category: "Explorer",
                shortcut: "",
                icon: "tag.fill",
                keywords: "tag tags import json file color mastery label",
                action: { workspace.presentImportFileTagsPanel() }
            ),
            PaletteCommand(
                id: "fileTag.customizeLabels",
                title: L10n("fileTag.menu.customizeLabels"),
                category: "Explorer",
                shortcut: "",
                icon: "tag",
                keywords: "tag tags customize rename label color mastery",
                action: {
                    workspace.onEnsureSidebarModeAction?(.explorer)
                    workspace.isFileTagLabelsEditorPresented = true
                }
            ),
            PaletteCommand(
                id: "search.file",
                title: L10n("menu.edit.find"),
                category: "Search",
                shortcut: "⌘F",
                icon: "text.magnifyingglass",
                keywords: "find file",
                action: { workspace.presentFindBar(replace: false) }
            ),
            PaletteCommand(
                id: "search.replace",
                title: L10n("menu.edit.findReplace"),
                category: "Search",
                shortcut: "⌥⌘F",
                icon: "arrow.2.squarepath",
                keywords: "find replace file",
                action: { workspace.presentFindBar(replace: true) }
            ),
            PaletteCommand(
                id: "go.line",
                title: L10n("menu.edit.goToLine"),
                category: "Go",
                shortcut: "⌘L",
                icon: "number",
                keywords: "goto line number",
                action: { workspace.presentGoToLine() }
            ),
            PaletteCommand(
                id: "edit.selectNext",
                title: L10n("menu.edit.selectNextOccurrence"),
                category: "Edit",
                shortcut: "⌘D",
                icon: "cursorarrow.click.2",
                keywords: "multi cursor select next occurrence word",
                action: { workspace.onSelectNextOccurrenceAction?() }
            ),
            PaletteCommand(
                id: "edit.deleteLine",
                title: L10n("menu.edit.deleteLine"),
                category: "Edit",
                shortcut: "⌘⇧K",
                icon: "trash",
                keywords: "delete remove line",
                action: { workspace.onDeleteLinesAction?() }
            ),
            PaletteCommand(
                id: "ai.chat",
                title: L10n("ai.palette.openChat"),
                category: "AI",
                shortcut: "",
                icon: "sparkles",
                keywords: "ai chat assistant ask llm",
                action: { workspace.showAIChat() }
            ),
            PaletteCommand(
                id: "ai.explain",
                title: L10n("ai.palette.explain"),
                category: "AI",
                shortcut: "",
                icon: "text.magnifyingglass",
                keywords: "ai explain selection code",
                action: { workspace.aiExplainSelection() }
            ),
            PaletteCommand(
                id: "ai.edit",
                title: L10n("ai.palette.edit"),
                category: "AI",
                shortcut: "",
                icon: "wand.and.stars",
                keywords: "ai edit refactor rewrite selection",
                action: { workspace.promptAIEditSelection() }
            ),
            PaletteCommand(
                id: "edit.toggleComment",
                title: L10n("menu.edit.toggleComment"),
                category: "Edit",
                shortcut: "⌘/",
                icon: "text.bubble",
                keywords: "comment toggle line",
                action: { workspace.onToggleCommentRequested?() }
            ),
            PaletteCommand(
                id: "terminal.toggle",
                title: L10n("menu.view.toggleTerminal"),
                category: "Terminal",
                shortcut: "⌘J",
                icon: "terminal",
                keywords: "terminal shell pty bottom",
                action: { workspace.onToggleTerminalAction?() }
            ),
            PaletteCommand(
                id: "terminal.newTab",
                title: L10n("terminal.newTab"),
                category: "Terminal",
                shortcut: "⌃⇧`",
                icon: "plus.rectangle",
                keywords: "new terminal tab shell pty",
                action: {
                    workspace.showBottomPanel(.terminal)
                    workspace.onNewTerminalTabAction?()
                }
            ),
            PaletteCommand(
                id: "terminal.splitRight",
                title: L10n("terminal.split.right"),
                category: "Terminal",
                shortcut: "",
                icon: "rectangle.split.2x1",
                keywords: "split terminal right horizontal",
                action: {
                    NSApp.sendAction(#selector(AppDelegate.splitTerminalRightAction(_:)), to: nil, from: nil)
                }
            ),
            PaletteCommand(
                id: "terminal.splitDown",
                title: L10n("terminal.split.down"),
                category: "Terminal",
                shortcut: "",
                icon: "rectangle.split.1x2",
                keywords: "split terminal down vertical",
                action: {
                    NSApp.sendAction(#selector(AppDelegate.splitTerminalDownAction(_:)), to: nil, from: nil)
                }
            ),
            PaletteCommand(
                id: "layout.compact",
                title: L10n("settings.layout.compact"),
                category: "View",
                shortcut: "",
                icon: "rectangle.compress.vertical",
                keywords: "compact layout small screen winc",
                action: {
                    themeManager.windowLayoutStyle = .compact
                }
            ),
            PaletteCommand(
                id: "panel.dock.bottom",
                title: L10n("panel.dock.bottom"),
                category: "View",
                shortcut: "",
                icon: "rectangle.bottomthird.inset.filled",
                keywords: "panel dock bottom tool",
                action: {
                    workspace.setToolPanelDockPosition(.bottom)
                }
            ),
            PaletteCommand(
                id: "panel.dock.right",
                title: L10n("panel.dock.right"),
                category: "View",
                shortcut: "",
                icon: "rectangle.rightthird.inset.filled",
                keywords: "panel dock right side tool",
                action: {
                    workspace.setToolPanelDockPosition(.right)
                }
            ),
            PaletteCommand(
                id: "panel.maximize",
                title: L10n(workspace.isToolPanelMaximized ? "panel.restore" : "panel.maximize"),
                category: "View",
                shortcut: "",
                icon: workspace.isToolPanelMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                keywords: "panel maximize restore size tool",
                action: {
                    workspace.toggleToolPanelMaximized()
                }
            ),
            PaletteCommand(
                id: "terminal.moveHost",
                title: L10n(workspace.isTerminalHostedInEditor ? "terminal.tab.moveBackToPanelKeepSession" : "terminal.tab.moveToEditor"),
                category: "Terminal",
                shortcut: "",
                icon: workspace.isTerminalHostedInEditor ? "rectangle.bottomthird.inset.filled" : "arrow.up.right.square",
                keywords: "terminal move editor tab dock panel keep session",
                action: {
                    if workspace.isTerminalHostedInEditor {
                        workspace.moveTerminalBackToPanel(showPanel: true)
                    } else {
                        workspace.moveTerminalToEditorTab()
                    }
                }
            ),
            PaletteCommand(
                id: "panel.problems",
                title: L10n("menu.view.showProblems"),
                category: "View",
                shortcut: "",
                icon: "exclamationmark.triangle",
                keywords: "problems errors warnings diagnostics",
                action: { workspace.showBottomPanel(.problems) }
            ),
            PaletteCommand(
                id: "run.project",
                title: L10n("menu.run.run"),
                category: "Run",
                shortcut: "⌘R",
                icon: "play.fill",
                keywords: "run build execute task",
                action: { workspace.runDefaultRunTask() }
            ),
            PaletteCommand(
                id: "run.test",
                title: L10n("menu.run.test"),
                category: "Run",
                shortcut: "⌘U",
                icon: "checkmark.diamond",
                keywords: "test unit pytest cargo swift",
                action: { workspace.runDefaultTestTask() }
            ),
            PaletteCommand(
                id: "run.stop",
                title: L10n("menu.run.stop"),
                category: "Run",
                shortcut: "⌘.",
                icon: "stop.fill",
                keywords: "stop cancel task",
                action: { workspace.stopRunningTask() }
            ),
            PaletteCommand(
                id: "view.sidebar",
                title: L10n("menu.view.toggleSidebar"),
                category: "View",
                shortcut: "⌘B",
                icon: "sidebar.left",
                keywords: "sidebar explorer toggle",
                action: { workspace.onToggleSidebarAction?() }
            ),
            PaletteCommand(
                id: "settings.open",
                title: L10n("menu.app.settings"),
                category: "Settings",
                shortcut: "⌘,",
                icon: "paintbrush",
                keywords: "settings theme font language",
                action: { workspace.openSettings(section: .appearance) }
            ),
            PaletteCommand(
                id: "settings.lsp",
                title: L10n("settings.tab.languageServers"),
                category: "Settings",
                shortcut: "",
                icon: "server.rack",
                keywords: "lsp language server install status",
                action: { workspace.openSettings(section: .languageServers) }
            ),
            PaletteCommand(
                id: "app.checkForUpdates",
                title: L10n("command.checkForUpdates"),
                category: "App",
                shortcut: "",
                icon: "arrow.triangle.2.circlepath",
                keywords: "update check version upgrade release",
                action: {
                    NSApp.sendAction(#selector(AppDelegate.checkForUpdatesAction(_:)), to: nil, from: nil)
                }
            ),
            PaletteCommand(
                id: "settings.toggleInvisibles",
                title: L10n("command.toggleInvisibles"),
                category: "View",
                shortcut: "",
                icon: "paragraphsign",
                keywords: "invisible characters whitespace spaces tabs",
                action: {
                    ThemeManager.shared.showInvisibleCharacters.toggle()
                    workspace.statusMessage = ThemeManager.shared.showInvisibleCharacters
                        ? L10n("status.invisiblesEnabled")
                        : L10n("status.invisiblesDisabled")
                }
            ),
            PaletteCommand(
                id: "settings.toggleBreadcrumbs",
                title: L10n("command.toggleBreadcrumbs"),
                category: "View",
                shortcut: "",
                icon: "chevron.right.square",
                keywords: "breadcrumb path header bar",
                action: {
                    ThemeManager.shared.showBreadcrumbs.toggle()
                    workspace.statusMessage = ThemeManager.shared.showBreadcrumbs
                        ? L10n("status.breadcrumbsEnabled")
                        : L10n("status.breadcrumbsDisabled")
                }
            ),
            PaletteCommand(
                id: "settings.toggleCompactFolders",
                title: L10n("command.toggleCompactFolders"),
                category: "View",
                shortcut: "",
                icon: "folder.badge.minus",
                keywords: "compact folders tree explorer single child",
                action: {
                    ThemeManager.shared.editing.compactFolders.toggle()
                    workspace.statusMessage = ThemeManager.shared.editing.compactFolders
                        ? L10n("status.compactFoldersEnabled")
                        : L10n("status.compactFoldersDisabled")
                }
            ),
            PaletteCommand(
                id: "settings.togglePerformanceStats",
                title: L10n("command.togglePerformanceStats"),
                category: "View",
                shortcut: "",
                icon: "speedometer",
                keywords: "performance latency stats ms status bar",
                action: {
                    ThemeManager.shared.showPerformanceStats.toggle()
                    workspace.statusMessage = ThemeManager.shared.showPerformanceStats
                        ? L10n("status.performanceStatsEnabled")
                        : L10n("status.performanceStatsDisabled")
                }
            ),
            PaletteCommand(
                id: "settings.toggleFormatOnSave",
                title: L10n("command.toggleFormatOnSave"),
                category: "Settings",
                shortcut: "",
                icon: "checkmark.seal",
                keywords: "format on save auto",
                action: {
                    if workspace.projectSettings.formatOnSave == nil { ThemeManager.shared.formatOnSave.toggle() }
                    workspace.statusMessage = workspace.effectiveFormatOnSave
                        ? L10n("status.formatOnSaveEnabled")
                        : L10n("status.formatOnSaveDisabled")
                }
            ),
            PaletteCommand(
                id: "scripts.openFolder",
                title: L10n("scripts.menu.openFolder"),
                category: "Scripts",
                shortcut: "",
                icon: "folder.badge.gearshape",
                keywords: "user scripts folder open shell python swift",
                action: {
                    UserScriptRunner.openScriptsFolder()
                }
            )
        ]
        if let release = autoUpdater.readyRelease {
            commands.append(
                PaletteCommand(
                    id: "app.restartToUpdate",
                    title: L10n("command.restartToUpdateFormat", release.version),
                    category: "App",
                    shortcut: "",
                    icon: "arrow.triangle.2.circlepath",
                    keywords: "update upgrade restart install new version",
                    action: {
                        AutoUpdateManager.shared.restartAndApplyUpdate()
                    }
                )
            )
        }
        commands.append(
            PaletteCommand(id: "editing.wrap", title: L10n("editing.wrap"), category: "Editor", shortcut: "⌥Z", icon: "text.word.spacing", keywords: "word wrap") {
                if workspace.projectSettings.wordWrap == nil { themeManager.editing.wrap.toggle() }
            }
        )
        commands.append(
            PaletteCommand(id: "editor.scrollToLineStart", title: L10n("command.scrollToLineStart"), category: "Editor", shortcut: "", icon: "arrow.left.to.line", keywords: "scroll left edge line start horizontal origin") {
                workspace.scrollFocusedEditorToLineStart()
            }
        )
        commands.append(contentsOf: EditorCommand.allCases.map { command in
            PaletteCommand(id: command.key, title: L10n(command.key), category: "Editor", shortcut: "", icon: "textformat", keywords: command.rawValue) {
                workspace.handlers(for: workspace.focusedEditorPane)?.performEdit?(command)
            }
        })
        commands.append(contentsOf: discoveredScripts.map { script in
            PaletteCommand(
                id: "scripts.run.\(script.id)",
                title: L10n("scripts.command.runFormat", script.name),
                category: "Scripts",
                shortcut: "",
                icon: "terminal",
                keywords: "script user \(script.name) \(script.url.lastPathComponent)",
                action: {
                    workspace.runUserScript(script)
                }
            )
        })
        return commands
    }

    private var filteredCommands: [PaletteCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return allCommands }
        return allCommands.filter { cmd in
            switcherFuzzyMatches(query: trimmed, candidate: cmd.title)
                || switcherFuzzyMatches(query: trimmed, candidate: "\(cmd.category) \(cmd.keywords)")
        }
    }

    var body: some View {
        let items = filteredCommands
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.dismissOverlay()
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "command")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                    TextField(L10n("commandPalette.placeholder"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .focused($isInputFocused)
                        .onSubmit {
                            executeSelected(items: items)
                        }

                    Text("⌘⇧P")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(nsColor: ZedTheme.background))
                        .cornerRadius(4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().overlay(Color(nsColor: ZedTheme.border))

                if items.isEmpty {
                    Text(L10n("commandPalette.empty"))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, cmd in
                                    let isSelected = idx == selectedIndex
                                    Button {
                                        run(cmd)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: cmd.icon)
                                                .font(.system(size: 13.5))
                                                .foregroundColor(Color(nsColor: isSelected ? ZedTheme.function : ZedTheme.secondaryText))
                                                .frame(width: 16)

                                            Text(cmd.category)
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                .frame(minWidth: 52, alignment: .leading)

                                            Text(cmd.title)
                                                .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                                .lineLimit(1)

                                            Spacer()

                                            let shortcut = ShortcutStore.shared.display(forTitle: cmd.title) ?? cmd.shortcut
                                            if !shortcut.isEmpty {
                                                Text(shortcut)
                                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                                    .foregroundColor(Color(nsColor: ZedTheme.function))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color(nsColor: ZedTheme.background))
                                                    .cornerRadius(4)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(idx)
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 380)
                        .onChange(of: selectedIndex) { _, newIdx in
                            proxy.scrollTo(newIdx, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 600)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )
            .shadow(color: .black.opacity(ZedTheme.isDark ? 0.55 : 0.2), radius: 28, y: 12)
            .padding(.top, 70)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            discoveredScripts = UserScriptRunner.discoverScripts()
            query = ""
            selectedIndex = 0
            countBox.count = filteredCommands.count
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isInputFocused = true
            }
            installKeyMonitor()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            countBox.count = filteredCommands.count
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        eventMonitor = ModalListKeyboardMonitor.install(
            countBox: countBox,
            hostWindow: { workspace.hostWindow },
            selectedIndex: { selectedIndex },
            setSelectedIndex: { selectedIndex = $0 },
            onDismiss: { workspace.dismissOverlay() }
        )
    }

    private func removeKeyMonitor() {
        ModalListKeyboardMonitor.remove(&eventMonitor)
    }

    private func executeSelected(items: [PaletteCommand]) {
        guard !items.isEmpty else { return }
        let idx = min(max(0, selectedIndex), items.count - 1)
        run(items[idx])
    }

    private func run(_ cmd: PaletteCommand) {
        workspace.dismissOverlay()
        DispatchQueue.main.async {
            cmd.action()
        }
    }
}

enum ModalListKeyAction: Equatable {
    case dismiss
    case moveSelection(Int)
    case consumeNoOp
    case passThrough
}

@MainActor
enum ModalListKeyboardMonitor {
    static func shouldHandleKeyEvent(
        eventWindow: NSWindow?,
        hostWindow: NSWindow?,
        isHostKeyWindow: Bool,
        hasActiveMarkedText: Bool
    ) -> Bool {
        guard let hostWindow,
              eventWindow === hostWindow,
              isHostKeyWindow,
              !hasActiveMarkedText else {
            return false
        }
        return true
    }

    static func action(forKeyCode keyCode: Int, selectedIndex: Int, itemCount: Int) -> ModalListKeyAction {
        switch keyCode {
        case 53: // Escape
            return .dismiss
        case 125: // Down Arrow
            guard itemCount > 0 else { return .consumeNoOp }
            return .moveSelection(min(selectedIndex + 1, itemCount - 1))
        case 126: // Up Arrow
            guard itemCount > 0 else { return .consumeNoOp }
            return .moveSelection(max(selectedIndex - 1, 0))
        default:
            return .passThrough
        }
    }

    static func install(
        countBox: SwitcherCountBox,
        hostWindow: @escaping () -> NSWindow?,
        selectedIndex: @escaping () -> Int,
        setSelectedIndex: @escaping (Int) -> Void,
        onDismiss: @escaping () -> Void
    ) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let targetHost = hostWindow()
            guard shouldHandleKeyEvent(
                eventWindow: event.window,
                hostWindow: targetHost,
                isHostKeyWindow: targetHost?.isKeyWindow ?? false,
                hasActiveMarkedText: SwitcherKeyboardSupport.hasActiveMarkedText()
            ) else {
                return event
            }
            switch action(forKeyCode: Int(event.keyCode), selectedIndex: selectedIndex(), itemCount: countBox.count) {
            case .dismiss:
                onDismiss()
                return nil
            case .moveSelection(let next):
                setSelectedIndex(next)
                return nil
            case .consumeNoOp:
                return nil
            case .passThrough:
                return event
            }
        }
    }

    static func remove(_ monitor: inout Any?) {
        if let active = monitor {
            NSEvent.removeMonitor(active)
            monitor = nil
        }
    }
}
