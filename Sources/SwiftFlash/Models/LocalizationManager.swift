import AppKit
import Combine
import Foundation

// MARK: - Localization Shorthand

@MainActor
func L10n(_ key: String) -> String {
    LocalizationManager.shared.tr(key)
}

@MainActor
func L10n(_ key: String, _ args: CVarArg...) -> String {
    let format = LocalizationManager.shared.tr(key)
    let fallbackFormat = LocalizationManager.defaultEnglishStrings[key] ?? key
    // Defense-in-depth: never pass a format string with mismatched C format specifiers into String(format:).
    let safeFormat = LocalizationManager.hasMatchingFormatSpecifiers(format, reference: fallbackFormat)
        ? format
        : fallbackFormat
    return String(format: safeFormat, arguments: args)
}

// MARK: - LocalizationManager

@MainActor
final class LocalizationManager: ObservableObject {
    static let shared = LocalizationManager()

    static let builtInEnglishID = ""

    private enum Keys {
        static let activeLanguagePluginID = "swiftflash.activeLanguagePluginID"
    }

    private nonisolated static let formatSpecifierRegex = try! NSRegularExpression(
        pattern: #"%(?:%|(?:\d+\$)?[-+# 0]*(?:\d{1,3})?(?:\.\d{1,3})?(?:ll|l|h|hh|z|t|j)?[@dDuUxXoOfeEgGcCsSpaAF])"#
    )

    /// The language plugin ID saved for the next launch (persisted immediately).
    @Published var selectedLanguagePluginID: String {
        didSet {
            UserDefaults.standard.set(selectedLanguagePluginID, forKey: Keys.activeLanguagePluginID)
        }
    }

    /// The language plugin ID actually loaded during this app launch.
    @Published private(set) var loadedLanguagePluginID: String = ""
    @Published private(set) var loadedLanguageDisplayName: String = "English"

    private var activeStrings: [String: String] = [:]

    var needsRestartToApply: Bool {
        selectedLanguagePluginID != loadedLanguagePluginID
    }

    private init() {
        let savedID = UserDefaults.standard.string(forKey: Keys.activeLanguagePluginID) ?? ""
        self.selectedLanguagePluginID = savedID
        loadLanguagePackOnStartup(pluginID: savedID)
    }

    func tr(_ key: String) -> String {
        if let localized = activeStrings[key], !localized.isEmpty {
            return localized
        }
        if loadedLanguagePluginID == "com.swiftflash.lang.zh-cn",
           let zhFallback = Self.fallbackSimplifiedChineseStrings[key] {
            return zhFallback
        }
        return Self.defaultEnglishStrings[key] ?? key
    }

    func selectLanguagePlugin(id: String) {
        selectedLanguagePluginID = id
    }

    /// Loads the configured language plugin from disk. Called at startup (or in tests).
    func loadLanguagePackOnStartup(pluginID: String) {
        guard !pluginID.isEmpty,
              PluginManager.isValidPluginID(pluginID),
              let result = Self.readLanguagePluginStrings(pluginID: pluginID) else {
            activeStrings = [:]
            loadedLanguagePluginID = ""
            loadedLanguageDisplayName = "English"
            if !pluginID.isEmpty {
                // Plugin missing or invalid on disk; fall back cleanly to built-in English.
                selectedLanguagePluginID = ""
            }
            return
        }

        // Filter out any entries whose format specifiers don't match the canonical English string.
        var validated: [String: String] = [:]
        validated.reserveCapacity(result.strings.count)
        for (key, value) in result.strings {
            if let reference = Self.defaultEnglishStrings[key],
               !Self.hasMatchingFormatSpecifiers(value, reference: reference) {
                continue
            }
            validated[key] = value
        }

        activeStrings = validated
        loadedLanguagePluginID = pluginID
        loadedLanguageDisplayName = result.nativeName
    }

    struct ParsedFormatSpecifier: Equatable, Sendable {
        let position: Int?
        let lengthModifier: String
        let conversion: String
    }

    nonisolated static func parseFormatSpecifiers(from text: String) -> [ParsedFormatSpecifier]? {
        let ns = text as NSString
        let matches = formatSpecifierRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        // Reject any '%' that is not covered by a valid allowed specifier match (catches %*d, %n, %99999d, lone %).
        var covered = Array(repeating: false, count: ns.length)
        var parsed: [ParsedFormatSpecifier] = []
        for match in matches {
            let start = match.range.location
            let end = start + match.range.length
            for idx in start..<end where idx >= 0 && idx < covered.count {
                covered[idx] = true
            }
            let token = ns.substring(with: match.range)
            if token == "%%" { continue }
            guard let lastChar = token.last else { return nil }
            var position: Int?
            let afterPercent = token.dropFirst()
            var rest = afterPercent[...]
            if let dollarIdx = afterPercent.firstIndex(of: "$") {
                let digits = String(afterPercent[..<dollarIdx])
                if let p = Int(digits), p >= 1, p <= 32 {
                    position = p
                } else {
                    return nil
                }
                rest = afterPercent[afterPercent.index(after: dollarIdx)...]
            }
            // Extract optional C length modifier directly preceding the conversion char.
            let body = rest.dropLast()
            var lengthModifier = ""
            for mod in ["ll", "hh", "l", "h", "z", "t", "j"] {
                if body.hasSuffix(mod) {
                    lengthModifier = mod
                    break
                }
            }
            parsed.append(ParsedFormatSpecifier(
                position: position,
                lengthModifier: lengthModifier,
                conversion: String(lastChar)
            ))
        }
        // Any uncovered '%' (0x0025) means an unescaped or disallowed format sequence.
        for idx in 0..<ns.length where ns.character(at: idx) == 0x0025 && !covered[idx] {
            return nil
        }
        return parsed
    }

    nonisolated static func hasMatchingFormatSpecifiers(_ candidate: String, reference: String) -> Bool {
        guard let refSpecs = parseFormatSpecifiers(from: reference),
              let candSpecs = parseFormatSpecifiers(from: candidate) else {
            return false
        }

        // Reject unescaped stray '%' or invalid positional specs
        guard candSpecs.count == refSpecs.count else { return false }
        if refSpecs.isEmpty { return true }

        // Build expected type+length signature list by 1-based argument index from reference
        var refTypes = Array(repeating: "", count: refSpecs.count)
        for (idx, spec) in refSpecs.enumerated() {
            let slot = (spec.position ?? (idx + 1)) - 1
            guard slot >= 0 && slot < refTypes.count else { return false }
            refTypes[slot] = spec.lengthModifier + spec.conversion
        }

        let hasPositional = candSpecs.contains { $0.position != nil }
        let hasSequential = candSpecs.contains { $0.position == nil }
        // Never allow mixing positional (n$) and sequential specifiers in untrusted translations
        if hasPositional && hasSequential { return false }

        if hasPositional {
            var seenPositions = Set<Int>()
            for spec in candSpecs {
                guard let pos = spec.position, pos >= 1, pos <= refTypes.count else {
                    return false
                }
                guard seenPositions.insert(pos).inserted else { return false }
                guard refTypes[pos - 1] == spec.lengthModifier + spec.conversion else { return false }
            }
            return true
        } else {
            return candSpecs.map { $0.lengthModifier + $0.conversion } == refTypes
        }
    }

    func restartApplication() {
        // Confirm unsaved changes and persist sessions BEFORE launching a new app instance
        // so cancelling never leaves duplicate instances running.
        if let delegate = NSApp.delegate as? AppDelegate {
            guard delegate.prepareForRestart() else { return }
        }

        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            let folderArgs = Array(CommandLine.arguments.dropFirst())
            if !folderArgs.isEmpty {
                config.arguments = folderArgs
            }
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
                Task { @MainActor in
                    NSApp.terminate(nil)
                }
            }
        } else if let executableURL = Bundle.main.executableURL {
            let process = Process()
            process.executableURL = executableURL
            process.arguments = Array(CommandLine.arguments.dropFirst())
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    private static func readLanguagePluginStrings(pluginID: String) -> (nativeName: String, strings: [String: String])? {
        guard let pluginDir = PluginStorage.validatedPluginDirectory(id: pluginID) else {
            return nil
        }
        let manifestURL = pluginDir.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(PluginManifest.self, from: manifestData),
              manifest.type == .language,
              let loc = manifest.contributes?.localization,
              let stringsURL = PluginStorage.validatedRelativeFile(loc.stringsFile, inside: pluginDir),
              let stringsData = try? Data(contentsOf: stringsURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: stringsData) else {
            return nil
        }

        return (loc.nativeName, decoded)
    }

    // MARK: - Built-in English Strings

    static let defaultEnglishStrings: [String: String] = [
        "file.open": "Open Files or Folder…",
        "file.recent": "Open Recent File",
        "file.clearRecent": "Clear Recent Files",
        "file.saveAs": "Save As…",
        "file.saveAll": "Save All",
        "file.revert": "Reload from Disk",
        "file.revertWarning": "Discard unsaved changes to “%@” and reload it?",
        "file.inUse": "“%@” is already open. Choose a different destination.",
        "file.saveStopped": "Saved %d files. Stopped at %@. %@",
        "file.savedCount": "Saved %d files",
        "tab.reopen": "Reopen Closed Tab",
        "tab.pin": "Pin Tab",
        "tab.unpin": "Unpin Tab",
        "tab.closeLeft": "Close to the Left",
        "tab.closeAll": "Close Unpinned Tabs",
        "tab.closeSaved": "Close Saved Tabs",
        "tree.reveal": "Reveal in Explorer",
        "tree.copyName": "Copy File Name",
        "tree.terminal": "Open in New Terminal Tab",
        "tree.outside": "This file is outside the current folder.",
        "tree.hidden": "The file is missing or hidden by a filter.",
        "tree.both": "Keep Both",
        "tree.replace": "Move Existing Item to Trash and Replace",
        "tree.trash": "Move %d items to the Trash?",
        "tree.collapse": "Collapse All Folders",
        "tree.follow": "Follow Active File",
        "tree.showHidden": "Show Hidden Files",
        "tree.exclude": "Exclude Files and Folders",
        "tree.excludeNote": "Separate glob patterns with commas. Press Return to apply.",
        "find.selection": "Find in Selection",
        "find.invalid": "Invalid regex",
        "edit.selectMatches": "Select All Occurrences",
        "edit.matchingBracket": "Go to Matching Bracket",
        "edit.uppercase": "Convert to Uppercase",
        "edit.lowercase": "Convert to Lowercase",
        "edit.ascending": "Sort Lines Ascending",
        "edit.descending": "Sort Lines Descending",
        "edit.uniqueLines": "Remove Duplicate Lines",
        "edit.trimLines": "Trim Trailing Whitespace",
        "edit.removeBlank": "Remove Blank Lines",
        "edit.spacesToTabs": "Convert Indentation to Tabs",
        "edit.tabsToSpaces": "Convert Indentation to Spaces",
        "editing.behavior": "Editing Behavior",
        "editing.wrap": "Word Wrap",
        "editing.guides": "Show Indent Guides",
        "editing.pairs": "Auto-close Brackets and Quotes",
        "editing.smart": "Smart Indentation",
        "editing.detect": "Detect Indentation",
        "editing.indentation": "Default Indentation",
        "editing.spaces": "Spaces",
        "editing.width": "Tab Width",
        "editing.ending": "Default Line Ending",
        "editing.trim": "Trim Trailing Whitespace on Save",
        "editing.trimNote": "Markdown keeps trailing spaces unless EditorConfig requests trimming.",
        "editing.final": "Insert Final Newline on Save",
        "editing.config": "Use EditorConfig",
        "editing.configNote": "Project rules override defaults. Encoding rules apply to new files only.",
        "keys.title": "Keyboard Shortcuts",
        "keys.note": "Click a shortcut and press a key combination. Escape cancels recording.",
        "keys.search": "Search commands",
        "keys.resetAll": "Reset All",
        "keys.record": "Record",
        "keys.recording": "Press keys…",
        "keys.clear": "Clear",
        "keys.invalid": "Use a modifier or a function key. Reserved shortcuts are unavailable.",
        "keys.conflict": "Already assigned to “%@”.",
        "common.cancel": "Cancel",
        "common.discard": "Discard",
        "common.discardAll": "Discard All",
        "common.dontSave": "Don't Save",
        "common.reset": "Reset",
        "common.save": "Save",
        "common.unsavedBuffer": "Unsaved Buffer",
        "common.close": "Close",

        "menu.app.about": "About SwiftFlash",
        "menu.app.settings": "Theme, Font & Language Settings...",
        "menu.app.quit": "Quit SwiftFlash",
        "menu.file": "File",
        "menu.file.new": "New File",
        "menu.file.openFolder": "Open Folder...",
        "menu.file.switchProject": "Switch Project...",
        "menu.file.save": "Save",
        "menu.file.closeTab": "Close Tab",
        "menu.edit": "Edit",
        "menu.edit.undo": "Undo",
        "menu.edit.redo": "Redo",
        "menu.edit.cut": "Cut",
        "menu.edit.copy": "Copy",
        "menu.edit.paste": "Paste",
        "menu.edit.selectAll": "Select All",
        "menu.edit.toggleComment": "Toggle Line Comment",
        "menu.edit.findInWorkspace": "Find in Workspace",
        "menu.view": "View",
        "menu.view.quickOpen": "Quick Open File...",
        "menu.view.switchWorktree": "Switch Git Worktree...",
        "menu.view.switchBranch": "Switch Git Branch...",
        "menu.view.zoomIn": "Zoom In",
        "menu.view.zoomOut": "Zoom Out",
        "menu.view.resetZoom": "Reset Zoom",
        "menu.view.toggleSidebar": "Toggle Sidebar",
        "menu.view.toggleGitPanel": "Toggle Git Panel",
        "menu.view.viewGitDiff": "View Git Diff",
        "menu.view.toggleTerminal": "Toggle Integrated Terminal",

        "header.project.help": "Switch Project / Directory (⌃⌘O)",
        "header.worktree.local": "local",
        "header.worktree.help": "Switch Git Worktree (⌘⇧W)",
        "header.branch.help": "Switch Git Branch (⌘⇧B)",
        "header.quickOpen.help": "Quick Open File (⌘P)",
        "header.settings.help": "Theme, Font & Language Settings (⌘,)",
        "header.sidebar.help": "Toggle Sidebar (⌘B)",
        "header.terminal.help": "Toggle Terminal (⌘J)",

        "switcher.project.searchPlaceholder": "Search projects...",
        "switcher.project.thisWindow": "This Window",
        "switcher.project.recentProjects": "Recent Projects",
        "switcher.project.empty": "No matching projects",
        "switcher.project.openFolders": "Open Local Folders",
        "switcher.project.addFolder": "Add Folder to Window",

        "switcher.worktree.searchPlaceholder": "Search worktrees or type new name...",
        "switcher.worktree.section": "Git Worktrees",
        "switcher.worktree.createFormat": "Create Worktree \"%@\"",
        "switcher.worktree.openFolder": "Open Folder as Worktree...",

        "switcher.branch.searchPlaceholder": "Search branches or create new branch...",
        "switcher.branch.local": "Local Branches",
        "switcher.branch.remote": "Remote Branches",
        "switcher.branch.empty": "No branches found",
        "switcher.branch.createFormat": "Create & checkout branch \"%@\"",
        "switcher.branch.worktreeBadge": "worktree",

        "settings.title": "Theme, Typography & Language",
        "settings.section.theme": "COLOR THEME",
        "settings.theme.dark": "Dark",
        "settings.theme.light": "Light",
        "settings.section.fontFamily": "EDITOR FONT FAMILY",
        "settings.section.sizeSpacing": "SIZE & SPACING",
        "settings.fontSize": "Editor Font Size",
        "settings.lineHeight": "Line Height Multiplier",
        "settings.uiFontSize": "Sidebar UI Font Size",
        "settings.section.preview": "LIVE PREVIEW",
        "settings.preview.comment": "    // Instant 120Hz CoreText preview",
        "settings.section.languagePlugins": "INTERFACE LANGUAGE",
        "settings.language.active": "Display Language",
        "settings.language.builtinEnglish": "English (Built-in)",
        "settings.language.installOptionSuffix": "%@ (Install...)",
        "settings.language.confirmTitleFormat": "Install \"%@\" language pack?",
        "settings.language.confirmBodyFormat": "Download v%@ from the plugin registry. It will take effect after restarting SwiftFlash.",
        "settings.language.confirmInstallButton": "Install",
        "settings.language.pendingRestartBanner": "Language changed. Restart SwiftFlash to apply \"%@\".",
        "settings.language.restartNow": "Restart Now",
        "settings.plugins.downloading": "Downloading...",
        "settings.plugins.refreshHelp": "Refresh available languages",
        "settings.plugins.uninstallHelp": "Uninstall language pack",

        "sidebar.explorer.switchProjectHelp": "Switch Project (⌃⌘O)",
        "sidebar.explorer.newFileHelp": "New File in Workspace",
        "sidebar.explorer.openFolderHelp": "Open Folder (⌘O)",
        "sidebar.explorer.refreshHelp": "Refresh Explorer",
        "sidebar.explorer.newFilePlaceholder": "filename.swift",

        "explorer.context.open": "Open",
        "explorer.context.newFile": "New File...",
        "explorer.context.newFolder": "New Folder...",
        "explorer.context.rename": "Rename...",
        "explorer.context.duplicate": "Duplicate",
        "explorer.context.delete": "Move to Trash...",
        "explorer.context.copyPath": "Copy Path",
        "explorer.context.copyRelativePath": "Copy Relative Path",
        "explorer.context.revealInFinder": "Reveal in Finder",
        "explorer.context.refresh": "Refresh Explorer",
        "explorer.dialog.newFileTitle": "New File",
        "explorer.dialog.newFileMessage": "Enter a file name to create in \"%@\":",
        "explorer.dialog.newFilePlaceholder": "filename.swift",
        "explorer.dialog.create": "Create",
        "explorer.dialog.newFolderTitle": "New Folder",
        "explorer.dialog.newFolderMessage": "Enter a folder name to create in \"%@\":",
        "explorer.dialog.newFolderPlaceholder": "NewFolder",
        "explorer.dialog.renameTitle": "Rename \"%@\"",
        "explorer.dialog.renameMessage": "Enter a new name:",
        "explorer.dialog.renameConfirm": "Rename",
        "explorer.dialog.deleteTitle": "Move \"%@\" to Trash?",
        "explorer.dialog.deleteFolderMessage": "This folder and all of its contents will be moved to the Trash.",
        "explorer.dialog.deleteFileMessage": "This file will be moved to the Trash.",
        "explorer.dialog.deleteConfirm": "Move to Trash",
        "status.createdFileFormat": "Created %@",
        "status.createdFolderFormat": "Created folder %@",
        "status.renamedFormat": "Renamed to %@",
        "status.duplicatedFormat": "Duplicated as %@",
        "status.movedToTrashFormat": "Moved %@ to Trash",
        "status.copiedPathFormat": "Copied path: %@",
        "status.itemExistsFormat": "Already exists: %@",
        "status.fileOpFailedFormat": "Operation failed: %@",
        "status.invalidPath": "Invalid file or folder name",
        "status.fileTooLargeFormat": "File too large to open in editor (%@): %@",
        "status.gitTimedOutFormat": "Git %@ timed out",

        "git.notARepo.title": "Not a Git repository",
        "git.notARepo.detail": "Current directory is not a Git repository",
        "git.init.button": "Initialize Repository",
        "git.init.buttonFull": "Initialize Git Repository (git init)",
        "git.tab.changes": "Changes",
        "git.tab.history": "History",
        "git.filter.all": "Uncommitted",
        "git.filter.staged": "Staged",
        "git.filter.unstaged": "Unstaged",
        "git.filter.untracked": "Untracked",
        "git.action.viewDiff": "View Diff",
        "git.action.viewDiffHelp": "View Diff  ⌃⌘D",
        "git.action.refreshStatus": "Refresh Status",
        "git.action.stageAllChanges": "Stage All Changes",
        "git.action.stageTrackedOnly": "Stage Tracked Only",
        "git.action.unstageAllChanges": "Unstage All Changes",
        "git.action.discardAllUnstaged": "Discard All Unstaged...",
        "git.action.optionsHelp": "Git Options",
        "git.action.stageAll": "Stage All",
        "git.action.unstageAll": "Unstage All",
        "git.action.stageTracked": "Stage Tracked",
        "git.empty.noChanges": "No changes to commit",
        "git.empty.filteredFormat": "No %@ changes",
        "git.history.recentCommitsFormat": "Recent Commits (%d)",
        "git.history.refreshHelp": "Refresh Commit History",
        "git.history.empty": "No commits yet",
        "git.remote.fetch": "Fetch",
        "git.remote.fetchPrune": "Fetch (--prune)",
        "git.remote.pull": "Pull",
        "git.remote.push": "Push",
        "git.commit.placeholder": "Enter commit message (⌘↵ to commit)",
        "git.commit.collapseHelp": "Collapse Commit Editor",
        "git.commit.expandHelp": "Expand Commit Editor",
        "git.commit.optionsHelp": "Commit Options",
        "git.commit.generateHelp": "Generate Commit Message",
        "git.commitMode.tracked": "Commit Tracked",
        "git.commitMode.staged": "Commit Staged",
        "git.commitMode.all": "Commit All",
        "git.commitMode.amend": "Commit Amend",
        "git.commit.viewLastHelpFormat": "View Last Commit (%@)",
        "git.commit.undoLastHelp": "Undo Last Commit (git reset --soft HEAD~1)",
        "git.commit.showLastDiffHelp": "Show Last Commit Diff",
        "git.file.stage": "Stage File",
        "git.file.unstage": "Unstage File",
        "git.file.open": "Open File",
        "git.file.discard": "Discard Changes",
        "git.file.discardEllipsis": "Discard Changes...",

        "statusbar.dock.explorerHelp": "Project Panel (⌘B)",
        "statusbar.dock.gitHelp": "Git Panel (⌃⇧G)",
        "statusbar.dock.searchHelp": "Search Panel (⌘⇧F)",
        "statusbar.terminal": "Terminal",
        "statusbar.terminal.help": "Toggle Integrated Terminal (⌘J)",
        "statusbar.cursorFormat": "Ln %d, Col %d",
        "statusbar.spacesFormat": "Spaces: 4",

        "search.placeholder": "Search in workspace...",
        "search.searching": "Searching...",
        "search.matchesFormat": "%d matches",
        "search.hint": "Press ⌘⇧F anytime to search",

        "quickOpen.placeholder": "Search files by name (⌘P)...",
        "quickOpen.empty": "No matching files found",

        "editor.modifiedHint": "Modified • Press ⌘S to Save",
        "editor.welcome.subtitle": "Native AppKit + CoreText B-Tree Viewport Engine",
        "editor.welcome.switchProject": "Switch Project",
        "editor.welcome.switchWorktree": "Switch Git Worktree",
        "editor.welcome.switchBranch": "Switch Git Branch",
        "editor.welcome.settings": "Theme & Font Settings",
        "editor.welcome.quickOpen": "Quick Open File",
        "editor.welcome.globalSearch": "Global Search",
        "editor.welcome.toggleTerminal": "Toggle Terminal",
        "editor.welcome.toggleSidebar": "Toggle Sidebar",

        "terminal.stop": "Stop",
        "terminal.clearHelp": "Clear Terminal",
        "terminal.hideHelp": "Hide Terminal (⌘J)",
        "terminal.inputPlaceholder": "Run zsh command (e.g. swift build, ls, git status)...",
        "terminal.readyBannerFormat": "SwiftFlash Terminal (%@) — Ready",
        "terminal.workspaceChangedFormat": "→ Workspace changed to %@",
        "terminal.processTerminated": "^C Process terminated",
        "terminal.failedExecuteFormat": "Failed to execute: %@",
        "terminal.exitCodeFormat": "[exit %d]",
        "terminal.cdNoSuchDirFormat": "cd: no such directory: %@",

        "status.ready": "CoreText B-Tree • Ready",
        "status.folderNotFoundFormat": "Folder not found: %@",
        "status.switchedToFormat": "Switched to %@",
        "status.worktreeSwitchedFormat": "Worktree: %@ (%@)",
        "status.openedWorktreeFormat": "Opened existing worktree %@",
        "status.createdWorktreeFormat": "Created worktree %@ [%@]",
        "status.failedWorktree": "Failed to create worktree",
        "status.switchedBranchFormat": "Switched to branch %@",
        "status.gitCheckoutFailed": "Git checkout failed",
        "status.initializedGitFormat": "Initialized Git repository in %@",
        "status.gitInitFailedFormat": "git init failed: %@",
        "status.stagedFileFormat": "Staged %@",
        "status.unstagedFileFormat": "Unstaged %@",
        "status.stagedAllTracked": "Staged all tracked changes",
        "status.stagedAll": "Staged all changes",
        "status.unstagedAll": "Unstaged all changes",
        "status.discardedFileFormat": "Discarded changes to %@",
        "status.failedDiscardFileFormat": "Failed to discard %@",
        "status.discardedAll": "Discarded all unstaged changes",
        "status.failedDiscardAll": "Failed to discard changes",
        "status.enterCommitMessage": "Enter a commit message before committing",
        "status.committedFormat": "Committed: %@",
        "status.amended": "amended",
        "status.commitFailed": "Commit failed",
        "status.noCommitToUndo": "No commit to undo",
        "status.uncommittedLast": "Uncommitted last commit",
        "status.failedUndoCommit": "Failed to undo commit",
        "status.noChangesForDraft": "No changes to generate commit message",
        "status.generatedDraft": "Generated commit message draft",
        "status.runningGitFormat": "Running git %@...",
        "status.gitCompletedFormat": "Git %@ completed",
        "status.gitFailedFormat": "Git %@ failed",
        "status.noUncommittedDiff": "No uncommitted changes to view",
        "status.noFileDiffFormat": "No diff available for %@",
        "status.failedLoadCommitFormat": "Failed to load commit %@",
        "status.gitOpFailed": "Git operation failed",
        "status.failedOpenFileFormat": "Failed to open %@: %@",
        "status.binaryFileFormat": "Binary file cannot be displayed as text: %@",
        "status.openedFileFormat": "Opened %@ in %.2f ms",
        "status.createdBuffer": "Created new buffer",
        "status.diffReadOnly": "Diff view is read-only",
        "status.savedFileFormat": "Saved %@ (%.2f ms)",
        "status.saveFailedFormat": "Save failed: %@",

        "dialog.openFolder.prompt": "Open Folder",
        "dialog.openFolder.message": "Select a project folder to open in SwiftFlash",
        "dialog.addFolder.prompt": "Add to Window",
        "dialog.addFolder.message": "Add a project folder to This Window switcher",

        "alert.saveChanges.titleFormat": "Save changes to \"%@\"?",
        "alert.saveChanges.message": "Your changes will be lost if you don't save them.",
        "alert.unsavedQuit.titleFormat": "You have %d unsaved file(s). Save changes before quitting?",
        "alert.unsavedFiles.titleFormat": "You have %d unsaved file(s). Save changes before continuing?",
        "alert.unsavedQuit.message": "Unsaved changes will be lost if you quit without saving.",
        "alert.unsavedQuit.saveAll": "Save All & Quit",
        "alert.unsavedQuit.quitWithoutSaving": "Quit Without Saving",
        "alert.discardFile.titleFormat": "Discard changes to \"%@\"?",
        "alert.discardFile.untrackedMsg": "This untracked file will be permanently deleted from disk.",
        "alert.discardFile.modifiedMsg": "Your uncommitted modifications to this file will be reverted.",
        "alert.discardAll.title": "Discard all uncommitted changes?",
        "alert.discardAll.message": "Tracked modifications will be reverted and untracked files will be removed.",

        "menu.edit.find": "Find...",
        "menu.edit.findReplace": "Find and Replace...",
        "menu.edit.findNext": "Find Next",
        "menu.edit.findPrevious": "Find Previous",
        "menu.edit.goToLine": "Go to Line...",
        "menu.edit.triggerCompletion": "Code Completion",
        "menu.edit.goToDefinition": "Go to Definition (F12 / ⌘Click)",
        "menu.view.showProblems": "Show Problems",
        "menu.run": "Run",
        "menu.run.run": "Run Project / File",
        "menu.run.test": "Run Tests",
        "menu.run.stop": "Stop Running Task",

        "find.toggleReplaceHelp": "Toggle Replace",
        "find.placeholder": "Find in file...",
        "find.caseSensitiveHelp": "Match Case",
        "find.regexHelp": "Regular Expression",
        "find.previousHelp": "Previous Match (⇧⌘G)",
        "find.nextHelp": "Next Match (⌘G)",
        "find.replacePlaceholder": "Replace with...",
        "find.replaceButton": "Replace",
        "find.replaceAllButton": "Replace All",
        "find.noResults": "No results",
        "find.replacedAllCountFormat": "Replaced %d occurrence(s)",
        "goToLine.label": "Go to Line:",
        "goToLine.placeholder": "Line number",
        "goToLine.jump": "Go",

        "panel.tab.terminal": "Terminal",
        "panel.tab.run": "Run",
        "panel.tab.problems": "Problems",
        "runner.run": "Run",
        "runner.rerun": "Rerun",
        "runner.stop": "Stop",
        "runner.clearHelp": "Clear Run Output",
        "runner.empty": "Run a project task or script to view output here.",
        "runner.exitCodeFormat": "[process exited with code %d]",
        "runner.selectTaskHelp": "Select Task",
        "runner.runHelp": "Run Selected Task (⌘R)",
        "runner.testHelp": "Run Project Tests (⌘U)",
        "runner.stopHelp": "Stop Running Task (⌘.)",
        "problems.empty": "No problems detected in workspace",
        "problems.summaryFormat": "%d errors, %d warnings",
        "statusbar.problemsHelp": "Show Problems Panel",

        "settings.tab.appearance": "Appearance",
        "settings.tab.languageServers": "Language Servers",
        "settings.lsp.subtitle": "Manage language servers for completion, diagnostics, and go-to-definition.",
        "settings.lsp.storageHintFormat": "Managed directory: %@",
        "settings.lsp.rescan": "Rescan",
        "settings.lsp.running": "Active",
        "settings.lsp.detected": "Detected",
        "settings.lsp.installed": "Installed",
        "settings.lsp.notInstalled": "Not installed",
        "settings.lsp.update": "Reinstall",
        "settings.lsp.uninstallHelp": "Uninstall managed language server",
        "settings.lsp.readyBadge": "Ready",
        "settings.lsp.installingBadge": "Installing",
        "settings.lsp.detectButton": "Detect",
        "settings.lsp.installButton": "Install",
        "settings.lsp.currentFile": "Auto-selected for Current File",
        "statusbar.lsp.help": "Auto-selected Language Server for current file (click to configure)",

        "lsp.status.preparing": "Preparing...",
        "lsp.status.detecting": "Detecting toolchain...",
        "lsp.status.downloading": "Downloading...",
        "lsp.status.extracting": "Extracting...",
        "lsp.status.fetchingRelease": "Checking latest release...",
        "lsp.status.installingNpm": "Installing via npm...",
        "lsp.status.installingGo": "Installing via go...",
        "lsp.error.xcodeToolsRequired": "Not found. Run `%@` in Terminal to install Xcode Command Line Tools.",
        "lsp.error.checksumMismatch": "Downloaded binary checksum verification failed.",
        "lsp.error.npmMissing": "npm not found in PATH. Install Node.js or run `%@`.",
        "lsp.error.goMissing": "go toolchain not found in PATH. Install Go or run `%@`.",
        "lsp.definition.notFound": "Definition not found",
        "lsp.references.notFound": "No references found",
        "lsp.references.foundCountFormat": "Found %d references",
        "lsp.references.loading": "Searching references...",
        "lsp.references.empty": "Press Shift+F12 on a symbol to find all references.",
        "lsp.format.unavailable": "Formatter unavailable for this file",
        "status.formattedFormat": "Formatted %@",
        "status.alreadyFormatted": "Document is already formatted",
        "status.formatOnSaveEnabled": "Format on Save enabled",
        "status.formatOnSaveDisabled": "Format on Save disabled",
        "status.externalFileChangedFormat": "%@ changed on disk",
        "status.externalFileDeletedFormat": "%@ was deleted on disk",
        "alert.externalConflict.titleFormat": "\"%@\" changed on disk",
        "alert.externalConflict.overwriteMessage": "Another program modified this file after you opened or saved it. Saving will overwrite the changes on disk.",
        "alert.externalConflict.deletedMessage": "This file was deleted or moved on disk. Saving will recreate the file at the original path.",
        "alert.externalConflict.overwriteButton": "Overwrite",
        "alert.externalConflict.recreateButton": "Recreate",
        "status.gitNotReady": "Git repository state is still refreshing",
        "git.hunk.revertRequiresClean": "Save or resolve changes before reverting a Git hunk",
        "git.hunk.revertConcurrentEdit": "Hunk reverted on disk, but new local edits were preserved",
        "git.hunk.stale": "Git hunk is out of date; refreshed diff",
        "runner.noTestTask": "No test task found for this project",
        "runner.noRunTask": "No runnable task found for this project",
        "runner.saveRequiredFailed": "Save failed or was cancelled; task was not started",
        "search.resultsTruncated": "Results truncated (limit reached); replace will only update listed files",
        "search.matchesLinesFilesFormat": "%d matches (%d lines) in %d files",
        "search.replaceAll.confirmTruncatedNote": "Note: Search results are truncated at the limit, so only listed files will be replaced.",
        "search.replaceAll.staleResults": "Search results are outdated; please wait for the search to finish",
        "search.replacedSummaryWithIssuesFormat": "Replaced %d occurrences across %d files (%d skipped/failed)",
        "status.reloadedFromDiskFormat": "Reloaded %@ from disk",

        "menu.file.newWindow": "New Window",
        "menu.file.openFolderNewWindow": "Open Folder in New Window...",
        "menu.edit.selectNextOccurrence": "Add Selection to Next Find Match",
        "menu.edit.deleteLine": "Delete Line",
        "menu.edit.formatDocument": "Format Document",
        "menu.edit.showHover": "Show Hover Documentation",
        "menu.edit.findReferences": "Find All References (⇧F12)",
        "menu.go": "Go",
        "menu.go.back": "Go Back",
        "menu.go.forward": "Go Forward",
        "menu.go.previousTab": "Previous Tab",
        "menu.go.nextTab": "Next Tab",
        "menu.view.toggleSplitEditor": "Toggle Split Editor",
        "menu.view.showReferences": "Show References Panel",

        "panel.tab.references": "References",
        "terminal.newTab": "New Terminal Tab",
        "terminal.restartHelp": "Restart shell session",

        "tab.context.openToSide": "Open to Side",
        "tab.context.close": "Close",
        "tab.context.closeOthers": "Close Others",
        "tab.context.closeToRight": "Close to the Right",
        "editor.split.toggleHelp": "Toggle Split Editor (⌘\\)",
        "editor.split.closeHelp": "Close Split Editor",
        "editor.externalConflict.message": "%@ was modified externally while you have unsaved changes.",
        "editor.externalConflict.reload": "Reload from Disk",
        "editor.externalConflict.keepLocal": "Keep Mine",

        "search.wholeWordHelp": "Match Whole Word",
        "search.filesFilter": "Files",
        "search.includePlaceholder": "Include globs (e.g. *.swift, Sources/**)",
        "search.excludePlaceholder": "Exclude globs (e.g. Tests/**, *.md)",
        "search.matchesInFilesFormat": "%d matches in %d files",
        "search.replaceFileHelp": "Replace all matches in this file",
        "search.replaceAll.help": "Replace all matches across workspace",
        "search.replaceAll.confirmTitleFormat": "Replace %d matches across %d files?",
        "search.replaceAll.confirmMessageFormat": "Replace \"%@\" with \"%@\" on disk.",
        "search.replacedSummaryFormat": "Replaced %d occurrences across %d files",

        "symbols.title": "Go to Symbol in File...",
        "symbols.searchPlaceholder": "Filter symbols in current file...",
        "symbols.empty": "No symbols found in current file",
        "symbols.breadcrumbHelp": "Jump to Symbol in File (⌘⇧O)",

        "commandPalette.title": "Command Palette...",
        "commandPalette.help": "Command Palette (⌘⇧P)",
        "commandPalette.placeholder": "Type a command to run...",
        "commandPalette.empty": "No matching commands",
        "command.toggleFormatOnSave": "Toggle Format on Save",
        "command.installFlashCLI": "Install 'flash' Command in PATH",
        "settings.formatOnSave": "Format Document on Save",
        "settings.autoSave": "Auto Save",
        "settings.autoSave.off": "Off",
        "settings.autoSave.afterDelay": "After Delay",
        "settings.autoSave.onFocusChange": "On Focus Change",
        "settings.autoSave.delay": "Auto Save Delay",
        "status.autoSavedFileFormat": "Auto-saved %@",
        "statusbar.indent.spacesFormat": "Spaces: %d",
        "statusbar.indent.tabsFormat": "Tabs: %d",
        "statusbar.indent.help": "Select Indentation",
        "statusbar.lineEnding.help": "Select End of Line Sequence",
        "statusbar.encoding.help": "Select Encoding",
        "statusbar.encoding.reopen": "Reopen with Encoding",
        "statusbar.encoding.saveWith": "Save with Encoding",
        "status.indentChangedFormat": "Indentation set to %@",
        "status.lineEndingChangedFormat": "Line endings set to %@",
        "status.encodingFailedFormat": "Failed to decode file as %@",
        "status.reopenedEncodingFormat": "Reopened %@ as %@",
        "status.cliInstalledFormat": "Installed 'flash' CLI at %@",
        "status.cliInstallFailedFormat": "Failed to install 'flash' CLI: %@",
        "command.toggleInvisibles": "Toggle Invisible Characters",
        "settings.showInvisibles": "Show Invisible Characters (Spaces, Tabs, Newlines)",
        "status.invisiblesEnabled": "Invisible characters shown",
        "status.invisiblesDisabled": "Invisible characters hidden",
        "menu.edit.quickFix": "Quick Fix / Code Actions...",
        "menu.edit.renameSymbol": "Rename Symbol...",
        "menu.go.nextProblem": "Next Problem",
        "menu.go.previousProblem": "Previous Problem",
        "lsp.diagnostics.none": "No diagnostics to navigate",
        "lsp.codeAction.none": "No code actions available at cursor",
        "lsp.codeAction.hint": "Press ⌥↵ for Quick Fix",
        "lsp.rename.title": "Rename Symbol",
        "lsp.rename.prompt": "Enter a new symbol name:",
        "lsp.rename.confirm": "Rename",
        "lsp.rename.unavailable": "Symbol cannot be renamed at cursor",
        "lsp.edit.appliedFormat": "Applied edits to %d file(s)",
        "lsp.edit.appliedNamedFormat": "Applied \"%@\" (%d file(s))",
        "runner.swiftpmTargets": "SwiftPM Targets",
        "runner.noSwiftTestAtCursor": "No XCTest or @Test function found in this Swift file",
        "command.runTestAtCursor": "Run Swift Test at Cursor",
        "git.hunk.menuTitle": "Git Hunk",
        "git.hunk.stage": "Stage Hunk",
        "git.hunk.revert": "Revert Hunk",
        "git.hunk.staged": "Staged hunk",
        "git.hunk.reverted": "Reverted hunk",
        "statusbar.largeFileMode": "Large File Mode",
        "statusbar.largeFileMode.help": "File exceeds 5 MB: full regex highlighting, symbol scan, and LSP are paused for 120Hz scrolling",
        "symbols.workspaceTitle": "Go to Symbol in Workspace...",
        "symbols.workspacePlaceholder": "Search symbols across workspace...",
        "symbols.workspaceEmpty": "No matching workspace symbols",
        "settings.section.communityThemes": "Community Themes",
        "settings.theme.uninstallPlugin": "Uninstall Theme Plugin",
        "menu.scripts": "Scripts",
        "scripts.menu.empty": "No User Scripts Found",
        "scripts.menu.openFolder": "Open Scripts Folder",
        "scripts.command.runFormat": "Run Script: %@",
        "scripts.status.runningFormat": "Running script \"%@\"...",
        "scripts.status.completedFormat": "Script \"%@\" completed",
        "scripts.status.failedFormat": "Script \"%@\" failed (exit %d)",
        "scripts.status.timedOut": "Script timed out",
        "settings.showBreadcrumbs": "Show Editor Breadcrumbs",
        "settings.showPerformanceStats": "Show Render Latency in Status Bar",
        "command.toggleBreadcrumbs": "Toggle Editor Breadcrumbs",
        "command.togglePerformanceStats": "Toggle Render Latency in Status Bar",
        "status.breadcrumbsEnabled": "Breadcrumbs shown",
        "status.breadcrumbsDisabled": "Breadcrumbs hidden",
        "status.performanceStatsEnabled": "Status bar render latency shown",
        "status.performanceStatsDisabled": "Status bar render latency hidden",
        "sidebar.explorer.title": "Explorer",
        "editor.welcome.recentProjects": "Recent Projects",
        "editor.welcome.openWorkspaceHint": "Open a folder or pick a recent project to start",
        "settings.section.uiFontFamily": "INTERFACE FONT",
        "settings.font.systemUI": "System UI",
        "git.action.selectAll": "Select All",
        "git.action.deselectAll": "Deselect All",
        "status.generatingCommitFormat": "Generating commit message (%@)...",
        "status.generatedAICommitFormat": "Generated commit message (%@)",
        "status.aiCommitFallbackFormat": "AI unavailable (%@), used local template",
        "settings.section.commitAI": "GIT COMMIT AI",
        "settings.commitAI.detectedFormat": "Using %@ · %@",
        "settings.commitAI.notConfigured": "No commit model configured (using local template)",
        "settings.commitAI.customize": "Custom Override",
        "settings.commitAI.apiURL": "API Base URL",
        "settings.commitAI.model": "Model",
        "settings.commitAI.envVar": "API Key Env Var",
        "settings.commitAI.reloadZed": "Auto-Detect",
        "menu.view.toggleMarkdownPreview": "Toggle Markdown Preview",
        "editor.markdown.fullPreview": "Toggle Full Markdown Preview",
        "editor.markdown.previewHelp": "Toggle Markdown Preview (⌘⇧V)",
        "editor.markdown.previewTitle": "Preview",
        "editor.markdown.expandPreviewHelp": "Switch to Full Preview",
        "editor.markdown.splitPreviewHelp": "Switch to Split Preview",
        "editor.markdown.closePreviewHelp": "Close Preview",
        "editor.markdown.copyCode": "Copy",
        "editor.markdown.copiedCode": "Copied",
        "editor.markdown.previewTabTitleFormat": "%@ · Preview",
        "editor.markdown.editSourceHelp": "Open Source Beside Preview",
        "editor.markdown.previewReadOnly": "Markdown preview is read-only",
        "tab.context.openPreviewToSide": "Open Preview to Side",
        "settings.commitAI.quickPresets": "Quick Presets",
        "settings.commitAI.clearOverride": "Clear",
        "settings.commitAI.apiKey": "API Key (Keychain)",
        "settings.commitAI.apiKeyPlaceholder": "Optional (stored locally in Keychain)",
        "settings.commitAI.apiKeySavedPlaceholder": "Saved in Keychain (enter to replace)",
        "settings.commitAI.clearKey": "Remove",
        "settings.commitAI.apiKeySaved": "API key saved to local macOS Keychain.",
        "settings.commitAI.apiKeySaveFailed": "Failed to save API key to Keychain.",
        "settings.commitAI.privacyNote": "API keys are stored only in your local macOS Keychain (or read from the env var above), never synced or uploaded.",
        "settings.commitAI.keyBadgeKeychain": "Keychain",
        "settings.commitAI.keyBadgeEnv": "Env Var",
        "settings.commitAI.keyBadgeLocal": "Local",
        "settings.commitAI.keyBadgeNone": "No Key",
        "settings.commitAI.sourceCustom": "Custom",
        "settings.terminalFontSize": "Terminal Font Size",
        "settings.section.layout": "WINDOW LAYOUT",
        "settings.layout.classic": "Classic",
        "settings.layout.classicDesc": "Edge-to-edge panels with hairline dividers and full status bar",
        "settings.layout.floatingIslands": "Floating Islands",
        "settings.layout.floatingIslandsDesc": "Frosted glass canvas, rounded panels & Dynamic Capsule",
        "floating.aiCommit": "AI Commit",
        "floating.aiCommitHelp": "Open Git panel and generate a commit message draft",
        "floating.terminal": "Terminal",
        "floating.lspReady": "LSP",
        "floating.filesCountFormat": "%d files",
        "floating.editorMetaHelp": "Indent, Line Ending & Encoding",
        "floating.aheadBehindHelp": "Ahead/behind remote commits — open Git panel",
        "sidebar.tab.files": "Files",
        "sidebar.tab.git": "Git",
        "sidebar.tab.search": "Search",
        "settings.group.general": "General",
        "settings.group.intelligence": "Extensions & AI",
        "settings.nav.appearance": "Appearance",
        "settings.nav.editor": "Editor",
        "settings.nav.typography": "Typography",
        "settings.nav.commitAI": "Commit AI",
        "settings.nav.languageServers": "Language Servers",
        "settings.page.appearance.subtitle": "Window layout, color themes & language packs",
        "settings.page.editor.subtitle": "Saving behavior & workspace display toggles",
        "settings.page.typography.subtitle": "Editor & interface fonts, sizing & live preview",
        "settings.page.commitAI.subtitle": "Model provider, endpoint & Keychain credentials",
        "settings.page.languageServers.subtitle": "Manage local language servers for diagnostics & completion",
        "settings.section.saving": "Saving",
        "settings.section.display": "Display",
        "settings.autoSave.desc": "Automatically write modified files without prompting",
        "settings.autoSave.delayDesc": "Idle interval before saving after you stop typing",
        "settings.formatOnSave.desc": "Run document formatter on explicit Save (⌘S)",
        "settings.showInvisibles.desc": "Render spaces, tabs and line breaks inside the editor",
        "settings.showBreadcrumbs.desc": "Show file path & symbol hierarchy above the editor",
        "settings.showPerformanceStats.desc": "Display frame & tokenize latency metrics in status bar",
        "settings.closeHint": "Close (ESC)"
    ]

    static let fallbackSimplifiedChineseStrings: [String: String] = [
        "file.open": "打开文件或文件夹…",
        "file.recent": "打开最近文件",
        "file.clearRecent": "清空最近文件",
        "file.saveAs": "另存为…",
        "file.saveAll": "全部保存",
        "file.revert": "从磁盘重新加载",
        "file.revertWarning": "放弃“%@”的未保存修改并重新加载？",
        "file.inUse": "“%@”已打开，请选择其他位置。",
        "file.saveStopped": "已保存 %d 个文件，在 %@ 处停止。%@",
        "file.savedCount": "已保存 %d 个文件",
        "tab.reopen": "恢复最近关闭的标签页",
        "tab.pin": "固定标签页",
        "tab.unpin": "取消固定",
        "tab.closeLeft": "关闭左侧标签页",
        "tab.closeAll": "关闭未固定标签页",
        "tab.closeSaved": "关闭已保存标签页",
        "tree.reveal": "在文件树中定位",
        "tree.copyName": "复制文件名",
        "tree.terminal": "在新终端标签页中打开",
        "tree.outside": "文件位于当前文件夹之外。",
        "tree.hidden": "文件不存在或已被过滤。",
        "tree.both": "保留两者",
        "tree.replace": "将原项目移至废纸篓并替换",
        "tree.trash": "将 %d 项移至废纸篓？",
        "tree.collapse": "折叠全部目录",
        "tree.follow": "自动定位当前文件",
        "tree.showHidden": "显示隐藏文件",
        "tree.exclude": "排除文件和目录",
        "tree.excludeNote": "用逗号分隔通配符规则，按回车应用。",
        "find.selection": "仅在选区内查找",
        "find.invalid": "正则无效",
        "edit.selectMatches": "选中所有相同内容",
        "edit.matchingBracket": "跳转到匹配括号",
        "edit.uppercase": "转换为大写",
        "edit.lowercase": "转换为小写",
        "edit.ascending": "行升序排序",
        "edit.descending": "行降序排序",
        "edit.uniqueLines": "删除重复行",
        "edit.trimLines": "删除行尾空格",
        "edit.removeBlank": "删除空白行",
        "edit.spacesToTabs": "将缩进转换为制表符",
        "edit.tabsToSpaces": "将缩进转换为空格",
        "editing.behavior": "编辑行为",
        "editing.wrap": "自动换行",
        "editing.guides": "显示缩进参考线",
        "editing.pairs": "自动补全括号与引号",
        "editing.smart": "智能缩进",
        "editing.detect": "自动检测文件缩进",
        "editing.indentation": "默认缩进方式",
        "editing.spaces": "空格",
        "editing.width": "制表符宽度",
        "editing.ending": "默认换行符",
        "editing.trim": "保存时删除行尾空格",
        "editing.trimNote": "Markdown 保留行尾空格，除非 EditorConfig 明确要求清理。",
        "editing.final": "保存时补齐文件末尾换行",
        "editing.config": "启用 EditorConfig",
        "editing.configNote": "项目规则优先于全局默认值。编码规则仅用于新文件。",
        "keys.title": "快捷键",
        "keys.note": "点击快捷键后按下新组合键，按 Esc 取消录制。",
        "keys.search": "搜索命令",
        "keys.resetAll": "全部重置",
        "keys.record": "录制",
        "keys.recording": "请按键…",
        "keys.clear": "清除",
        "keys.invalid": "请使用修饰键组合或功能键，避开保留快捷键。",
        "keys.conflict": "该快捷键已用于“%@”。",
        "explorer.context.open": "打开",
        "explorer.context.newFile": "新建文件...",
        "explorer.context.newFolder": "新建文件夹...",
        "explorer.context.rename": "重命名...",
        "explorer.context.duplicate": "创建副本",
        "explorer.context.delete": "移到废纸篓...",
        "explorer.context.copyPath": "复制路径",
        "explorer.context.copyRelativePath": "复制相对路径",
        "explorer.context.revealInFinder": "在访达中显示",
        "explorer.context.refresh": "刷新文件树",
        "explorer.dialog.newFileTitle": "新建文件",
        "explorer.dialog.newFileMessage": "输入要在 \"%@\" 中创建的文件名：",
        "explorer.dialog.newFilePlaceholder": "filename.swift",
        "explorer.dialog.create": "创建",
        "explorer.dialog.newFolderTitle": "新建文件夹",
        "explorer.dialog.newFolderMessage": "输入要在 \"%@\" 中创建的文件夹名称：",
        "explorer.dialog.newFolderPlaceholder": "NewFolder",
        "explorer.dialog.renameTitle": "重命名 \"%@\"",
        "explorer.dialog.renameMessage": "请输入新名称：",
        "explorer.dialog.renameConfirm": "重命名",
        "explorer.dialog.deleteTitle": "将 \"%@\" 移到废纸篓？",
        "explorer.dialog.deleteFolderMessage": "该文件夹及其所有内容将被移到废纸篓。",
        "explorer.dialog.deleteFileMessage": "该文件将被移到废纸篓。",
        "explorer.dialog.deleteConfirm": "移到废纸篓",
        "status.createdFileFormat": "已创建 %@",
        "status.createdFolderFormat": "已创建文件夹 %@",
        "status.renamedFormat": "已重命名为 %@",
        "status.duplicatedFormat": "已创建副本 %@",
        "status.movedToTrashFormat": "已将 %@ 移到废纸篓",
        "status.copiedPathFormat": "已复制路径：%@",
        "status.itemExistsFormat": "已存在同名项目：%@",
        "status.fileOpFailedFormat": "操作失败：%@",
        "status.invalidPath": "无效的文件或文件夹名称",
        "status.fileTooLargeFormat": "文件过大无法在编辑器中打开（%@）：%@",
        "status.gitTimedOutFormat": "Git %@ 执行超时",

        "alert.unsavedQuit.titleFormat": "有 %d 个未保存的文件，退出前是否保存更改？",
        "alert.unsavedFiles.titleFormat": "有 %d 个未保存的文件，继续前是否保存更改？",
        "alert.unsavedQuit.message": "如果不保存直接退出，未保存的修改将会丢失。",
        "alert.unsavedQuit.saveAll": "全部保存并退出",
        "alert.unsavedQuit.quitWithoutSaving": "不保存并退出",

        "statusbar.dock.gitHelp": "Git 面板 (⌃⇧G)",
        "git.commit.placeholder": "输入提交说明 (⌘↵ 提交)",

        "menu.edit.find": "查找...",
        "menu.edit.findReplace": "查找并替换...",
        "menu.edit.findNext": "查找下一个",
        "menu.edit.findPrevious": "查找上一个",
        "menu.edit.goToLine": "跳转到行...",
        "menu.edit.triggerCompletion": "代码补全",
        "menu.edit.goToDefinition": "跳转到定义 (F12 / ⌘点击)",
        "menu.view.showProblems": "显示问题面板",
        "menu.run": "运行",
        "menu.run.run": "运行项目 / 文件",
        "menu.run.test": "运行测试",
        "menu.run.stop": "停止运行",

        "find.toggleReplaceHelp": "展开/收起替换",
        "find.placeholder": "在当前文件中查找...",
        "find.caseSensitiveHelp": "区分大小写",
        "find.regexHelp": "正则表达式",
        "find.previousHelp": "上一个匹配 (⇧⌘G)",
        "find.nextHelp": "下一个匹配 (⌘G)",
        "find.replacePlaceholder": "替换为...",
        "find.replaceButton": "替换",
        "find.replaceAllButton": "全部替换",
        "find.noResults": "无匹配",
        "find.replacedAllCountFormat": "已替换 %d 处",
        "goToLine.label": "跳转到行：",
        "goToLine.placeholder": "输入行号",
        "goToLine.jump": "跳转",

        "panel.tab.terminal": "终端",
        "panel.tab.run": "运行输出",
        "panel.tab.problems": "问题",
        "runner.run": "运行",
        "runner.rerun": "重新运行",
        "runner.stop": "停止",
        "runner.clearHelp": "清空运行输出",
        "runner.empty": "运行项目任务或当前脚本后，输出将显示在此处。",
        "runner.exitCodeFormat": "[进程已退出，退出码 %d]",
        "runner.selectTaskHelp": "选择运行任务",
        "runner.runHelp": "运行当前任务 (⌘R)",
        "runner.testHelp": "运行项目测试 (⌘U)",
        "runner.stopHelp": "停止当前任务 (⌘.)",
        "problems.empty": "工作区暂无错误或警告",
        "problems.summaryFormat": "%d 个错误，%d 个警告",
        "statusbar.problemsHelp": "打开问题面板",

        "settings.tab.appearance": "外观与语言",
        "settings.tab.languageServers": "语言服务器 (LSP)",
        "settings.lsp.subtitle": "管理代码补全、错误诊断与跳转定义所需的语言服务器。",
        "settings.lsp.storageHintFormat": "托管目录：%@",
        "settings.lsp.rescan": "重新扫描",
        "settings.lsp.running": "运行中",
        "settings.lsp.detected": "已检测到",
        "settings.lsp.installed": "已安装",
        "settings.lsp.notInstalled": "未安装",
        "settings.lsp.update": "重新安装",
        "settings.lsp.uninstallHelp": "卸载托管的语言服务器",
        "settings.lsp.readyBadge": "就绪",
        "settings.lsp.installingBadge": "安装中",
        "settings.lsp.detectButton": "检测",
        "settings.lsp.installButton": "安装",
        "settings.lsp.currentFile": "当前文件自动匹配",
        "statusbar.lsp.help": "当前文件自动选择的语言服务器（点击管理）",
        "common.close": "关闭",

        "lsp.status.preparing": "准备中...",
        "lsp.status.detecting": "正在检测工具链...",
        "lsp.status.downloading": "正在下载...",
        "lsp.status.extracting": "正在解压...",
        "lsp.status.fetchingRelease": "获取最新版本...",
        "lsp.status.installingNpm": "正在通过 npm 安装...",
        "lsp.status.installingGo": "正在通过 go 安装...",
        "lsp.error.xcodeToolsRequired": "未找到工具链，请在终端运行 `%@` 安装 Xcode Command Line Tools。",
        "lsp.error.checksumMismatch": "下载包 SHA-256 校验失败。",
        "lsp.error.npmMissing": "未在 PATH 中找到 npm，请先安装 Node.js 或执行 `%@`。",
        "lsp.error.goMissing": "未在 PATH 中找到 go，请先安装 Go 或执行 `%@`。",
        "lsp.definition.notFound": "未找到符号定义",
        "lsp.references.notFound": "未找到符号引用",
        "lsp.references.foundCountFormat": "共找到 %d 处引用",
        "lsp.references.loading": "正在查找引用...",
        "lsp.references.empty": "将光标放在符号上按 Shift+F12 可查找所有引用。",
        "lsp.format.unavailable": "当前文件暂无可用的格式化程序",
        "status.formattedFormat": "已格式化 %@",
        "status.alreadyFormatted": "文档已是规范格式",
        "status.formatOnSaveEnabled": "已开启保存时自动格式化",
        "status.formatOnSaveDisabled": "已关闭保存时自动格式化",
        "status.externalFileChangedFormat": "%@ 已在外部被修改",
        "status.externalFileDeletedFormat": "%@ 已在外部被删除或移动",
        "alert.externalConflict.titleFormat": "“%@”已在外部变更",
        "alert.externalConflict.overwriteMessage": "其他程序在你打开或上次保存后修改了此文件。继续保存将会覆盖磁盘上的外部修改。",
        "alert.externalConflict.deletedMessage": "此文件已在磁盘上被删除或移动。继续保存将在原路径重新创建该文件。",
        "alert.externalConflict.overwriteButton": "覆盖保存",
        "alert.externalConflict.recreateButton": "重新创建",
        "status.gitNotReady": "Git 仓库状态仍在刷新中",
        "git.hunk.revertRequiresClean": "请先保存或解决当前文件的修改/冲突后再撤销 Git 变更块",
        "git.hunk.revertConcurrentEdit": "磁盘变更块已撤销，但已保留你刚输入的新编辑内容",
        "git.hunk.stale": "该 Git 变更块已过期，已刷新差异",
        "runner.noTestTask": "当前项目未检测到测试任务",
        "runner.noRunTask": "当前项目未检测到可运行任务",
        "runner.saveRequiredFailed": "保存失败或已取消，未启动任务",
        "search.resultsTruncated": "搜索结果已达上限被截断，替换仅作用于已列出的文件",
        "search.matchesLinesFilesFormat": "共 %d 处匹配（%d 行，%d 个文件）",
        "search.replaceAll.confirmTruncatedNote": "注意：搜索结果已达上限并被截断，替换仅会处理当前已列出的文件。",
        "search.replaceAll.staleResults": "搜索结果已过期或正在搜索中，请等待搜索完成后再替换",
        "search.replacedSummaryWithIssuesFormat": "已在 %2$d 个文件中替换 %1$d 处（%3$d 个文件跳过或失败）",
        "status.reloadedFromDiskFormat": "已从磁盘重新加载 %@",

        "menu.file.newWindow": "新建窗口",
        "menu.file.openFolderNewWindow": "在新窗口中打开文件夹...",
        "menu.edit.selectNextOccurrence": "选中下一个相同匹配 (多光标)",
        "menu.edit.deleteLine": "删除当前行",
        "menu.edit.formatDocument": "格式化文档",
        "menu.edit.showHover": "显示悬浮类型/文档",
        "menu.edit.findReferences": "查找所有引用 (⇧F12)",
        "menu.go": "转到",
        "menu.go.back": "后退",
        "menu.go.forward": "前进",
        "menu.go.previousTab": "上一个标签页",
        "menu.go.nextTab": "下一个标签页",
        "menu.view.toggleSplitEditor": "切换左右分屏编辑",
        "menu.view.showReferences": "显示引用面板",

        "panel.tab.references": "引用",
        "terminal.newTab": "新建终端标签页",
        "terminal.restartHelp": "重启 Shell 会话",

        "tab.context.openToSide": "在右侧分屏打开",
        "tab.context.close": "关闭",
        "tab.context.closeOthers": "关闭其他标签页",
        "tab.context.closeToRight": "关闭右侧标签页",
        "editor.split.toggleHelp": "切换左右分屏编辑 (⌘\\)",
        "editor.split.closeHelp": "关闭分屏",
        "editor.externalConflict.message": "%@ 已在磁盘被外部修改，当前标签页存在未保存更改。",
        "editor.externalConflict.reload": "从磁盘重载",
        "editor.externalConflict.keepLocal": "保留本地修改",

        "search.wholeWordHelp": "全词匹配",
        "search.filesFilter": "文件过滤",
        "search.includePlaceholder": "包含文件通配符（如 *.swift, Sources/**）",
        "search.excludePlaceholder": "排除文件通配符（如 Tests/**, *.md）",
        "search.matchesInFilesFormat": "在 %2$d 个文件中找到 %1$d 处匹配",
        "search.replaceFileHelp": "替换此文件中的所有匹配",
        "search.replaceAll.help": "在整个工作区全部替换",
        "search.replaceAll.confirmTitleFormat": "确定替换 %2$d 个文件中的 %1$d 处匹配？",
        "search.replaceAll.confirmMessageFormat": "将磁盘文件中的 \"%@\" 替换为 \"%@\"。",
        "search.replacedSummaryFormat": "已在 %2$d 个文件中替换 %1$d 处",

        "symbols.title": "转到文件符号...",
        "symbols.searchPlaceholder": "搜索当前文件中的符号...",
        "symbols.empty": "当前文件未识别到符号",
        "symbols.breadcrumbHelp": "转到文件符号 (⌘⇧O)",

        "commandPalette.title": "命令面板...",
        "commandPalette.help": "打开命令面板 (⌘⇧P)",
        "commandPalette.placeholder": "输入要执行的命令...",
        "commandPalette.empty": "没有匹配的命令",
        "command.toggleFormatOnSave": "切换保存时自动格式化",
        "command.installFlashCLI": "安装 'flash' 命令行工具到 PATH",
        "settings.formatOnSave": "保存时自动格式化文档",
        "settings.autoSave": "自动保存",
        "settings.autoSave.off": "关闭",
        "settings.autoSave.afterDelay": "延迟自动保存",
        "settings.autoSave.onFocusChange": "失焦或切标签时",
        "settings.autoSave.delay": "自动保存延迟",
        "status.autoSavedFileFormat": "已自动保存 %@",
        "statusbar.indent.spacesFormat": "空格: %d",
        "statusbar.indent.tabsFormat": "制表符: %d",
        "statusbar.indent.help": "切换缩进方式",
        "statusbar.lineEnding.help": "切换换行符格式 (LF / CRLF)",
        "statusbar.encoding.help": "重新打开或转换文件编码",
        "statusbar.encoding.reopen": "以指定编码重新打开",
        "statusbar.encoding.saveWith": "转换编码并保存",
        "status.indentChangedFormat": "缩进已切换为 %@",
        "status.lineEndingChangedFormat": "换行符已切换为 %@",
        "status.encodingFailedFormat": "无法以 %@ 编码解码该文件",
        "status.reopenedEncodingFormat": "已使用 %2$@ 重新打开 %1$@",
        "status.cliInstalledFormat": "已将 'flash' 命令安装至 %@",
        "status.cliInstallFailedFormat": "安装 'flash' 命令失败：%@",
        "command.toggleInvisibles": "切换显示不可见字符",
        "settings.showInvisibles": "显示不可见字符（空格、制表符、换行符）",
        "status.invisiblesEnabled": "已显示不可见字符",
        "status.invisiblesDisabled": "已隐藏不可见字符",
        "menu.edit.quickFix": "快速修复 / 代码操作...",
        "menu.edit.renameSymbol": "重命名符号...",
        "menu.go.nextProblem": "下一个问题",
        "menu.go.previousProblem": "上一个问题",
        "lsp.diagnostics.none": "当前没有可跳转的诊断问题",
        "lsp.codeAction.none": "光标位置没有可用的快速修复操作",
        "lsp.codeAction.hint": "按 ⌥↵ 触发快速修复",
        "lsp.rename.title": "重命名符号",
        "lsp.rename.prompt": "请输入新的符号名称：",
        "lsp.rename.confirm": "重命名",
        "lsp.rename.unavailable": "当前位置无法重命名符号",
        "lsp.edit.appliedFormat": "已应用修改至 %d 个文件",
        "lsp.edit.appliedNamedFormat": "已应用“%@”（%d 个文件）",
        "runner.swiftpmTargets": "SwiftPM 目标",
        "runner.noSwiftTestAtCursor": "当前 Swift 文件未检测到 XCTest 或 @Test 测试函数",
        "command.runTestAtCursor": "运行光标处的 Swift 测试",
        "git.hunk.menuTitle": "Git 变更块",
        "git.hunk.stage": "暂存此变更块 (Stage Hunk)",
        "git.hunk.revert": "撤销此变更块 (Revert Hunk)",
        "git.hunk.staged": "已暂存该变更块",
        "git.hunk.reverted": "已撤销该变更块",
        "statusbar.largeFileMode": "大文件极速浏览模式",
        "statusbar.largeFileMode.help": "文件超过 5 MB：已自动挂起全量高亮、符号扫描与 LSP，保持视口丝滑滚动与查找",
        "symbols.workspaceTitle": "转到工作区符号...",
        "symbols.workspacePlaceholder": "搜索整个工作区中的类型与函数...",
        "symbols.workspaceEmpty": "未找到匹配的工作区符号",
        "settings.section.communityThemes": "社区主题插件",
        "settings.theme.uninstallPlugin": "卸载主题插件",
        "menu.scripts": "脚本",
        "scripts.menu.empty": "未发现用户脚本",
        "scripts.menu.openFolder": "打开脚本文件夹",
        "scripts.command.runFormat": "运行脚本：%@",
        "scripts.status.runningFormat": "正在运行脚本“%@”...",
        "scripts.status.completedFormat": "脚本“%@”执行完成",
        "scripts.status.failedFormat": "脚本“%@”执行失败（退出码 %d）",
        "scripts.status.timedOut": "脚本执行超时",
        "settings.showBreadcrumbs": "显示编辑区面包屑路径",
        "settings.showPerformanceStats": "在状态栏显示渲染耗时",
        "command.toggleBreadcrumbs": "切换显示编辑区面包屑",
        "command.togglePerformanceStats": "切换状态栏渲染耗时显示",
        "status.breadcrumbsEnabled": "已显示编辑区面包屑",
        "status.breadcrumbsDisabled": "已隐藏编辑区面包屑",
        "status.performanceStatsEnabled": "已显示状态栏渲染耗时",
        "status.performanceStatsDisabled": "已隐藏状态栏渲染耗时",
        "sidebar.explorer.title": "文件",
        "editor.welcome.recentProjects": "最近项目",
        "editor.welcome.openWorkspaceHint": "打开文件夹或选择最近项目开始编写代码",
        "settings.section.uiFontFamily": "界面字体",
        "settings.font.systemUI": "系统默认",
        "git.action.selectAll": "全选",
        "git.action.deselectAll": "取消全选",
        "status.generatingCommitFormat": "正在生成提交信息（%@）...",
        "status.generatedAICommitFormat": "已生成提交信息（%@）",
        "status.aiCommitFallbackFormat": "AI 暂不可用（%@），已回退到本地模板",
        "settings.section.commitAI": "GIT 提交信息生成",
        "settings.commitAI.detectedFormat": "当前使用 %@ · %@",
        "settings.commitAI.notConfigured": "未配置提交模型（当前使用本地模板）",
        "settings.commitAI.customize": "自定义配置",
        "settings.commitAI.apiURL": "接口地址 (Base URL)",
        "settings.commitAI.model": "模型名称",
        "settings.commitAI.envVar": "API Key 环境变量名",
        "settings.commitAI.reloadZed": "自动探测",
        "menu.view.toggleMarkdownPreview": "切换 Markdown 预览",
        "editor.markdown.fullPreview": "切换 Markdown 纯预览",
        "editor.markdown.previewHelp": "切换 Markdown 预览 (⌘⇧V)",
        "editor.markdown.previewTitle": "预览",
        "editor.markdown.expandPreviewHelp": "切换为纯预览",
        "editor.markdown.splitPreviewHelp": "切换为分屏预览",
        "editor.markdown.closePreviewHelp": "关闭预览",
        "editor.markdown.copyCode": "复制",
        "editor.markdown.copiedCode": "已复制",
        "editor.markdown.previewTabTitleFormat": "%@ · 预览",
        "editor.markdown.editSourceHelp": "在侧边打开源文件",
        "editor.markdown.previewReadOnly": "Markdown 预览标签页为只读",
        "tab.context.openPreviewToSide": "在侧边打开预览",
        "settings.commitAI.quickPresets": "快速预设",
        "settings.commitAI.clearOverride": "清除",
        "settings.commitAI.apiKey": "API Key（钥匙串）",
        "settings.commitAI.apiKeyPlaceholder": "可选（仅保存至本机钥匙串）",
        "settings.commitAI.apiKeySavedPlaceholder": "已存于钥匙串（输入可覆盖）",
        "settings.commitAI.clearKey": "移除",
        "settings.commitAI.apiKeySaved": "API Key 已保存至本机 macOS 钥匙串。",
        "settings.commitAI.apiKeySaveFailed": "保存 API Key 到钥匙串失败。",
        "settings.commitAI.privacyNote": "API Key 仅保存在本机 macOS 钥匙串（或从上方环境变量读取），不会上传或写入仓库。",
        "settings.commitAI.keyBadgeKeychain": "钥匙串",
        "settings.commitAI.keyBadgeEnv": "环境变量",
        "settings.commitAI.keyBadgeLocal": "本地",
        "settings.commitAI.keyBadgeNone": "无密钥",
        "settings.commitAI.sourceCustom": "自定义",
        "settings.terminalFontSize": "终端字号",
        "settings.section.layout": "窗口布局",
        "settings.layout.classic": "经典三栏",
        "settings.layout.classicDesc": "贴边三栏与发丝线分割，配完整底部状态栏",
        "settings.layout.floatingIslands": "液态浮岛",
        "settings.layout.floatingIslandsDesc": "半透明毛玻璃底布、圆角浮岛面板与顶部动态胶囊",
        "floating.aiCommit": "AI 提交",
        "floating.aiCommitHelp": "打开 Git 面板并生成提交信息草稿",
        "floating.terminal": "终端",
        "floating.lspReady": "LSP",
        "floating.filesCountFormat": "%d 个文件",
        "floating.editorMetaHelp": "缩进、换行符与编码",
        "floating.aheadBehindHelp": "本地领先/落后提交数 — 打开 Git 面板",
        "sidebar.tab.files": "文件",
        "sidebar.tab.git": "Git",
        "sidebar.tab.search": "搜索",
        "settings.group.general": "基础",
        "settings.group.intelligence": "扩展与 AI",
        "settings.nav.appearance": "外观与主题",
        "settings.nav.editor": "编辑器",
        "settings.nav.typography": "字体与排版",
        "settings.nav.commitAI": "提交 AI",
        "settings.nav.languageServers": "语言服务",
        "settings.page.appearance.subtitle": "窗口布局、配色主题与界面语言包",
        "settings.page.editor.subtitle": "自动保存策略与编辑器显示选项",
        "settings.page.typography.subtitle": "代码与界面字体、字号行高与实时预览",
        "settings.page.commitAI.subtitle": "配置模型服务商、接口地址与钥匙串密钥",
        "settings.page.languageServers.subtitle": "管理本地语言服务以获得诊断与智能补全",
        "settings.section.saving": "保存",
        "settings.section.display": "显示",
        "settings.autoSave.desc": "自动将已打开文件的修改写入磁盘（不弹出保存框）",
        "settings.autoSave.delayDesc": "停止编辑后等待多久触发自动保存",
        "settings.formatOnSave.desc": "仅在手动保存（⌘S）时自动格式化文档",
        "settings.showInvisibles.desc": "在编辑区显示空格、制表符与换行符标记",
        "settings.showBreadcrumbs.desc": "在编辑区顶部显示文件路径与当前符号面包屑",
        "settings.showPerformanceStats.desc": "在底部状态栏展示渲染与词法耗时指标",
        "settings.closeHint": "关闭 (ESC)"
    ]
}
