import AppKit
@preconcurrency import CodeEditTextView
import Combine
import Foundation
import Observation

// MARK: - Isolated @Observable High-Frequency UI Sub-Models (Zero Whole-Window Redraws)

struct CompletedGlobalSearchSignature: Equatable, Sendable {
    let rootPath: String
    let query: String
    let options: WorkspaceSearchOptions
    let isTruncated: Bool
    let totalOccurrences: Int
    let matchingLineCount: Int
    let matchingFileCount: Int
}

struct SearchResultFileGroup: Identifiable, Equatable, Sendable {
    var id: String { url.standardized.path }
    let url: URL
    let relativePath: String
    var matches: [SearchMatch]
}

@MainActor
@Observable
final class GlobalSearchState {
    var searchQuery: String = ""
    var searchResults: [SearchMatch] = [] {
        didSet {
            guard !suppressResultsRebuild else { return }
            rebuildResultCache()
        }
    }
    private(set) var groupedResults: [SearchResultFileGroup] = []
    private(set) var totalOccurrenceCount: Int = 0
    @ObservationIgnored private var groupIndexByPath: [String: Int] = [:]
    @ObservationIgnored private var suppressResultsRebuild = false
    @ObservationIgnored private(set) var groupBuildCount: Int = 0

    var isSearching: Bool = false
    var searchFocusNonce: Int = 0
    var searchCaseSensitive: Bool = false
    var searchWholeWord: Bool = false
    var searchUseRegex: Bool = false
    var searchIncludeGlob: String = ""
    var searchExcludeGlob: String = ""
    var globalReplaceQuery: String = ""
    var isGlobalReplaceExpanded: Bool = false
    var searchRegexError: String? = nil
    var isResultTruncated: Bool = false
    var lastCompletedSearch: CompletedGlobalSearchSignature? = nil
    // Phase 3 additions
    var searchScope: WorkspaceSearchScope = .workspace
    var respectGitIgnore: Bool = true
    var includeHidden: Bool = false
    var includeExcluded: Bool = false
    var status: WorkspaceSearchStatus = .idle
    var selectedMatchID: UUID? = nil
    var historyEntries: [WorkspaceSearchHistoryEntry] = []
    var replaceTask: Task<Void, Never>?
    var replaceProgress = 0.0
    var activeReplacePlan: ReplacePreviewPlan? = nil
    var isReplacePreviewVisible: Bool = false
    var lastReplaceReport: ReplaceExecutionReport? = nil
    var pinnedSessionsByKey: [String: PinnedSearchResultSession] = [:]

    func appendSearchResults<S: Sequence>(_ chunk: S) where S.Element == SearchMatch {
        var added: [SearchMatch] = []
        for match in chunk {
            added.append(match)
        }
        guard !added.isEmpty else { return }
        var groups = groupedResults
        var indexMap = groupIndexByPath
        var occ = totalOccurrenceCount
        for match in added {
            occ += max(1, match.matchCount)
            let key = match.url.standardized.path
            if let existingIndex = indexMap[key] {
                groups[existingIndex].matches.append(match)
            } else {
                indexMap[key] = groups.count
                groups.append(SearchResultFileGroup(
                    url: match.url,
                    relativePath: match.relativePath,
                    matches: [match]
                ))
            }
        }
        suppressResultsRebuild = true
        searchResults.append(contentsOf: added)
        suppressResultsRebuild = false
        groupIndexByPath = indexMap
        groupedResults = groups
        totalOccurrenceCount = occ
        groupBuildCount += 1
    }

    private func rebuildResultCache() {
        var groups: [SearchResultFileGroup] = []
        var indexMap: [String: Int] = [:]
        var occ = 0
        for match in searchResults {
            occ += max(1, match.matchCount)
            let key = match.url.standardized.path
            if let existingIndex = indexMap[key] {
                groups[existingIndex].matches.append(match)
            } else {
                indexMap[key] = groups.count
                groups.append(SearchResultFileGroup(
                    url: match.url,
                    relativePath: match.relativePath,
                    matches: [match]
                ))
            }
        }
        groupIndexByPath = indexMap
        groupedResults = groups
        totalOccurrenceCount = occ
        groupBuildCount += 1
    }
}

@MainActor
@Observable
final class GitDraftState {
    var commitActionMode: GitCommitActionMode = .commitTracked
    var commitMessage: String = ""
    var isGeneratingCommitMessage: Bool = false
}

// MARK: - Editor Pane Handler Registration (Supports Split Editor)

@MainActor
struct EditorPaneHandlers {
    var toggleComment: (() -> Void)?
    var jumpToLocation: ((Int, Int?) -> Void)?
    var focusEditor: (() -> Void)?
    var requestCompletion: (() -> Void)?
    var goToDefinition: (() -> Void)?
    var goToDeclaration: (() -> Void)?
    var goToTypeDefinition: (() -> Void)?
    var goToImplementation: (() -> Void)?
    var peekDefinition: (() -> Void)?
    var findReferences: (() -> Void)?
    var showHover: (() -> Void)?
    var formatDocument: (() -> Void)?
    var findMatchesChanged: (() -> Void)?
    var highlightRange: ((NSRange) -> Void)?
    var replaceText: ((NSRange, String) -> Void)?
    var applyVerifiedTextReplacement: ((UUID, UInt64, NSRange, String, String) -> Bool)?
    var replaceAllText: ((String) -> Void)?
    var diagnosticsUpdated: (() -> Void)?
    var selectNextOccurrence: (() -> Void)?
    var moveLines: ((Bool) -> Void)?
    var duplicateLines: ((Bool) -> Void)?
    var deleteLines: (() -> Void)?
    var insertLine: ((Bool) -> Void)?
    var syncBufferExternally: ((UUID, String) -> Void)?
    var showDiagnosticPopover: ((LSPDiagnostic) -> Void)?
    var requestCodeActions: (() -> Void)?
    var requestCodeActionsForDiagnostic: ((LSPDiagnostic) -> Void)?
    var requestRename: (() -> Void)?
    var applyTextEdits: ((UUID, [LSPTextEdit]) -> Bool)?
    var runTestAtCursor: (() -> Void)?
    var gitDiffUpdated: (() -> Void)?
    var bookmarksUpdated: (() -> Void)?
    var selectedRange: (() -> NSRange)?
    var applySaveCleanup: ((UUID, String) -> Bool)?
    var performEdit: ((EditorCommand) -> Void)?
    var jumpToMatch: ((Int, Int?, Int?) -> Void)?
    var scrollToLineStart: (() -> Void)?
    var scrollToSourceLine: ((Int, Bool) -> Void)?
    var currentTopVisibleLine: (() -> Int?)?
    var openInlineAI: ((String?, Bool) -> Void)?
}

// MARK: - WorkspaceState (Coordinator)

@MainActor
final class WorkspaceState: ObservableObject {
    enum UnsavedPromptDecision: Equatable {
        case save
        case dontSave
        case cancel
    }

    let workspaceID = UUID()
    weak var hostWindow: NSWindow?
    /// Injectable prompt hook for unit tests; defaults to modal `NSAlert`.
    var unsavedChangesPromptHandler: ((_ title: String, _ message: String) -> UnsavedPromptDecision)?
    /// Injectable external-conflict overwrite prompt hook for unit tests; returns `true` to overwrite/recreate.
    var externalConflictPromptHandler: ((_ title: String, _ message: String, _ isDeleted: Bool) -> Bool)?
    /// Injectable confirmation hook when applying sidebar AI code over a selection exceeding `AICodeText.maxContextChars`.
    var aiOverlongApplyConfirmationHandler: ((_ selectedChars: Int, _ maxChars: Int) -> Bool)?
    /// Per-window, per-project AI sidebar chat store (isolated across windows and projects).
    let aiChatStore = AIChatStore()

    @Published var rootURL: URL
    @Published var hasWorkspaceOpen: Bool
    @Published var explorerSelection: Set<URL> = []
    @Published var explorerInlineEdit: ExplorerInlineEdit? = nil
    @Published var explorerPendingPermanentDelete: ExplorerPendingPermanentDelete? = nil
    @Published var explorerTrashUndoNotice: ExplorerTrashUndoNotice? = nil
    var explorerTrashUndoDismissTask: Task<Void, Never>? = nil
    @Published var revealRequest = UUID()
    @Published var explorerTreeRevision: UInt64 = 0
    @Published var isSidebarOutlineExpanded: Bool {
        didSet {
            userDefaults.set(isSidebarOutlineExpanded, forKey: Self.sidebarOutlineExpandedDefaultsKey)
        }
    }
    var cutChangeCount: Int?
    var onOpenTerminalAt: ((URL) -> Void)?
    var onRunCommandInTerminal: ((String, URL) -> Void)?
    @Published var rootItems: [FileItem] = []
    @Published var allWorkspaceFiles: [URL] = [] {
        didSet {
            cachedQuickOpenFiles = nil
            cachedQuickOpenRootPath = ""
        }
    }
    private var cachedQuickOpenFiles: [QuickOpenIndexedFile]? = nil
    private var cachedQuickOpenRootPath: String = ""

    /// Returns precomputed relative-path entries for `allWorkspaceFiles`, rebuilding only when
    /// `allWorkspaceFiles` or `rootURL.path` actually changes.
    func quickOpenIndexedWorkspaceFiles() -> [QuickOpenIndexedFile] {
        let rootPath = rootURL.path
        if let cached = cachedQuickOpenFiles, cachedQuickOpenRootPath == rootPath {
            return cached
        }
        let indexed = QuickOpenMatcher.buildIndex(urls: allWorkspaceFiles, rootPath: rootPath)
        cachedQuickOpenFiles = indexed
        cachedQuickOpenRootPath = rootPath
        return indexed
    }
    let recovery = DraftRecovery()
    var fileHistory: LocalFileHistory?
    @Published var historyTab: HistoryTarget?
    private var modeChecks: [UUID: Task<Void, Never>] = [:]
    private(set) var isTornDown = false

    @Published var openTabs: [EditorTab] = [] {
        didSet {
            // Structural changes, bulk edits, reloads and saves. Ordinary keystrokes
            // use the shared buffer and bypass this observer.
            guard isProductionDefaults, !isTornDown else { return }
            for tab in openTabs where tab.virtualKey == nil {
                recovery.record(tab, in: self)
            }
        }
    }
    @Published var activeTabID: UUID?

    // Split Editor State
    @Published var isSplitEditorActive: Bool = false
    @Published var secondaryTabID: UUID?
    @Published var focusedEditorPane: EditorPane = .primary

    // Markdown Preview State (independent virtual tabs survive closing the source tab)
    struct MarkdownScrollSyncSignal: Equatable, Sendable {
        enum Origin: Equatable, Sendable { case editor, preview }
        let sourceKey: String
        let origin: Origin
        let line: Int
        let fractionWithinLine: Double
        let force: Bool
    }
    var markdownPreviewSources: [UUID: MarkdownPreviewSource] = [:]
    let markdownContentDidChange = PassthroughSubject<UUID, Never>()
    let markdownScrollSync = PassthroughSubject<MarkdownScrollSyncSignal, Never>()

    @Published var sidebarMode: SidebarMode = .explorer
    @Published var isSidebarVisible: Bool = true
    @Published var isAISidebarVisible: Bool = false
    @Published var isTerminalVisible: Bool = true
    @Published var toolPanelDockPosition: ToolPanelDockPosition = .bottom
    @Published var isToolPanelMaximized: Bool = false
    @Published var isTerminalHostedInEditor: Bool = false
    @Published var isTransitioningTerminalHost: Bool = false
    @Published var isWindowFullScreen: Bool = false
    weak var terminalManagerRef: TerminalTabManager?
    @Published var activeOverlay: OverlayPanelMode = .none

    // Project Switcher & Bounded Session Snapshots (LRU up to 8 projects)
    @Published var windowProjects: [URL] = []
    @Published var recentProjects: [URL] = []
    var projectSessions: [String: ProjectSessionSnapshot] = [:]
    private var projectSessionOrder: [String] = []
    private static let maxCachedProjectSessions = 8

    // Git Worktree & Branch State
    @Published var isGitRepository: Bool = false
    @Published var showsLineBlame = false {
        didSet { userDefaults.set(showsLineBlame, forKey: "swiftflash.showsLineBlame") }
    }
    @Published var gitBranch: String = "no-git"
    @Published var currentWorktreeName: String = "main"
    @Published var gitWorktrees: [GitWorktreeItem] = []
    @Published var gitBranches: [GitBranchItem] = []
    @Published var isGitOperationInProgress: Bool = false
    @Published var gitPanelTab: GitPanelTab = .changes
    @Published var gitChangeFilter: GitChangeFilter = .all
    let gitDraft = GitDraftState()
    let gitWorkflow = GitWorkflowState()
    var historyRequest: UInt64 = 0
    var stashRequest: UInt64 = 0
    var gitCommitActionMode: GitCommitActionMode {
        get { gitDraft.commitActionMode }
        set { gitDraft.commitActionMode = newValue }
    }
    var gitCommitMessage: String {
        get { gitDraft.commitMessage }
        set { gitDraft.commitMessage = newValue }
    }
    @Published var gitChanges: [GitChangedFileItem] = []
    @Published var gitIgnoredPaths: Set<String> = []
    @Published var gitCommitHistory: [GitCommitLogItem] = []
    @Published var lastCommitSubject: String = ""
    @Published var lastCommitShortHash: String = ""
    @Published var gitAheadCount: Int = 0
    @Published var gitBehindCount: Int = 0
    @Published var gitPushTarget: GitPushTargetInfo? = nil
    var gitRepoTopLevel: URL?
    var gitRepoTopLevelOwnerRootPath: String?
    var gitContextID: UInt64 = 0
    var gitMetadataGeneration: UInt64 = 0
    var gitDraftGeneration: UInt64 = 0
    var gitCommitDraftsByProject: [String: (mode: GitCommitActionMode, message: String)] = [:]
    private var activeGitOperationCount: Int = 0

    // Advanced Global Search & Replace State (isolated in @Observable sub-model)
    let searchState = GlobalSearchState()
    var searchQuery: String {
        get { searchState.searchQuery }
        set { searchState.searchQuery = newValue }
    }
    var searchResults: [SearchMatch] {
        get { searchState.searchResults }
        set { searchState.searchResults = newValue }
    }
    var isSearching: Bool {
        get { searchState.isSearching }
        set { searchState.isSearching = newValue }
    }
    var searchFocusNonce: Int {
        get { searchState.searchFocusNonce }
        set { searchState.searchFocusNonce = newValue }
    }
    var searchCaseSensitive: Bool {
        get { searchState.searchCaseSensitive }
        set { searchState.searchCaseSensitive = newValue }
    }
    var searchWholeWord: Bool {
        get { searchState.searchWholeWord }
        set { searchState.searchWholeWord = newValue }
    }
    var searchUseRegex: Bool {
        get { searchState.searchUseRegex }
        set { searchState.searchUseRegex = newValue }
    }
    var searchIncludeGlob: String {
        get { searchState.searchIncludeGlob }
        set { searchState.searchIncludeGlob = newValue }
    }
    var searchExcludeGlob: String {
        get { searchState.searchExcludeGlob }
        set { searchState.searchExcludeGlob = newValue }
    }
    var globalReplaceQuery: String {
        get { searchState.globalReplaceQuery }
        set { searchState.globalReplaceQuery = newValue }
    }
    var isGlobalReplaceExpanded: Bool {
        get { searchState.isGlobalReplaceExpanded }
        set { searchState.isGlobalReplaceExpanded = newValue }
    }
    var searchRegexError: String? {
        get { searchState.searchRegexError }
        set { searchState.searchRegexError = newValue }
    }

    // High-frequency editor status isolated into its own ObservableObject
    let editorStatus = EditorStatusModel()

    var statusMessage: String {
        get { editorStatus.statusMessage }
        set { editorStatus.statusMessage = newValue }
    }

    var lastRenderLatencyMs: Double {
        get { editorStatus.lastRenderLatencyMs }
        set { editorStatus.lastRenderLatencyMs = newValue }
    }

    // Non-published per-tab scroll/selection cache (0 redraws while scrolling or moving caret)
    var configCache = EditorConfigCache()
    var projectSettingsCache = ProjectSettingsCache()
    var fileTagsCache = ProjectFileTagsCache()
    @Published var fileTags = ProjectFileTags()
    @Published var fileTagFilter: FileTagFilter = .all
    @Published var isFileTagLabelsEditorPresented: Bool = false
    var bookmarksCache = ProjectBookmarksCache()
    @Published var projectBookmarks: [ProjectBookmark] = []
    var onQuerySidebarWidth: (() -> Double?)?
    var onApplySidebarWidth: ((Double) -> Void)?
    var onQueryBottomPanelHeight: (() -> Double?)?
    var onApplyBottomPanelHeight: ((Double) -> Void)?
    var onQueryToolPanelSideWidth: (() -> Double?)?
    var onApplyToolPanelSideWidth: ((Double) -> Void)?
    var onApplyToolPanelDock: ((ToolPanelDockPosition) -> Void)?
    var onApplyToolPanelMaximized: ((Bool) -> Void)?
    var onExportTerminalLayout: (() -> PersistedTerminalLayout?)?
    var onRestoreTerminalLayout: ((PersistedTerminalLayout) -> Void)?
    var onOpenProjectInNewWindowRequested: ((URL) -> Void)?
    var closedFiles: [String: [ClosedFile]] = [:]
    var tabHistory: [UUID] = []
    var cyclingTabs: [UUID] = []
    @Published var tabSwitcher: TabSwitcherState? = nil
    var previewTabIDByPane: [EditorPane: UUID] = [:]
    var savingTabIDs: Set<UUID> = []
    var isChoosingSaveLocation = false
    var tabViewStates: [UUID: TabViewState] = [:]

    // Find & Replace, Diagnostics, References, Symbols, Navigation, Bottom Panel & Task Runner
    enum SettingsSection: String, CaseIterable, Sendable {
        case appearance
        case editor
        case shortcuts
        case typography
        case updates
        case commitAI
        case languageServers
    }

    let findState = EditorFindState()
    let taskRunner = TaskRunnerState()
    let navigationHistory = NavigationHistory()
    @Published var bottomPanelTab: BottomPanelTab = .terminal
    @Published var preferredSettingsSection: SettingsSection = .appearance
    @Published var diagnosticsByFile: [String: [LSPDiagnostic]] = [:]
    private var latestDiagnosticSessionByFile: [String: UUID] = [:]

    // LSP References, Document Symbols & Phase 4 Refactor/Navigation Sheets
    @Published var referenceResults: [WorkspaceReferenceEntry] = []
    @Published var referenceTargetTitle: String = ""
    @Published var referenceResultSource: NavigationResultSource = .lsp
    @Published var isLoadingReferences: Bool = false
    @Published var activeDocumentSymbols: [LSPDocumentSymbol] = []
    @Published var currentBreadcrumbSymbol: LSPDocumentSymbol?
    @Published var pendingRefactorPlan: RefactorPreviewPlan?
    @Published var activeLocationPicker: MultiLocationPickerState?
    @Published var activeNavigationOrigin: (pane: EditorPane, line: Int, column: Int)?

    // Split-aware Editor Pane Handlers
    private var paneHandlers: [EditorPane: EditorPaneHandlers] = [:]
    var onTabClosed: ((UUID) -> Void)?

    // Direct callbacks (backward compatible & split-routed)
    var onToggleCommentRequested: (() -> Void)? {
        get { activePaneHandlers?.toggleComment }
        set { setLegacyHandler(\.toggleComment, newValue) }
    }
    var onJumpToLocationRequested: ((Int, Int?) -> Void)? {
        get { activePaneHandlers?.jumpToLocation }
        set { setLegacyHandler(\.jumpToLocation, newValue) }
    }
    var onFocusEditorRequested: (() -> Void)? {
        get { activePaneHandlers?.focusEditor }
        set { setLegacyHandler(\.focusEditor, newValue) }
    }
    var onRequestCompletionAction: (() -> Void)? {
        get { activePaneHandlers?.requestCompletion }
        set { setLegacyHandler(\.requestCompletion, newValue) }
    }
    var onGoToDefinitionAction: (() -> Void)? {
        get { activePaneHandlers?.goToDefinition }
        set { setLegacyHandler(\.goToDefinition, newValue) }
    }
    var onGoToDeclarationAction: (() -> Void)? {
        get { activePaneHandlers?.goToDeclaration }
        set { setLegacyHandler(\.goToDeclaration, newValue) }
    }
    var onGoToTypeDefinitionAction: (() -> Void)? {
        get { activePaneHandlers?.goToTypeDefinition }
        set { setLegacyHandler(\.goToTypeDefinition, newValue) }
    }
    var onGoToImplementationAction: (() -> Void)? {
        get { activePaneHandlers?.goToImplementation }
        set { setLegacyHandler(\.goToImplementation, newValue) }
    }
    var onPeekDefinitionAction: (() -> Void)? {
        get { activePaneHandlers?.peekDefinition }
        set { setLegacyHandler(\.peekDefinition, newValue) }
    }
    var onFindReferencesAction: (() -> Void)? {
        get { activePaneHandlers?.findReferences }
        set { setLegacyHandler(\.findReferences, newValue) }
    }
    var onShowHoverAction: (() -> Void)? {
        get { activePaneHandlers?.showHover }
        set { setLegacyHandler(\.showHover, newValue) }
    }
    var onFormatDocumentAction: (() -> Void)? {
        get { activePaneHandlers?.formatDocument }
        set { setLegacyHandler(\.formatDocument, newValue) }
    }
    var onFindMatchesChanged: (() -> Void)? {
        get {
            { [weak self] in
                self?.paneHandlers[.primary]?.findMatchesChanged?()
                self?.paneHandlers[.secondary]?.findMatchesChanged?()
            }
        }
        set { setLegacyHandler(\.findMatchesChanged, newValue) }
    }
    var onHighlightRangeRequested: ((NSRange) -> Void)? {
        get { activePaneHandlers?.highlightRange }
        set { setLegacyHandler(\.highlightRange, newValue) }
    }
    var onReplaceTextInActiveEditor: ((NSRange, String) -> Void)? {
        get { activePaneHandlers?.replaceText }
        set { setLegacyHandler(\.replaceText, newValue) }
    }
    var onApplyVerifiedTextReplacementInActiveEditor: ((UUID, UInt64, NSRange, String, String) -> Bool)? {
        get { activePaneHandlers?.applyVerifiedTextReplacement }
        set { setLegacyHandler(\.applyVerifiedTextReplacement, newValue) }
    }
    var onOpenInlineAIRequested: ((String?, Bool) -> Void)? {
        get { activePaneHandlers?.openInlineAI }
        set { setLegacyHandler(\.openInlineAI, newValue) }
    }
    var onReplaceAllTextInActiveEditor: ((String) -> Void)? {
        get { activePaneHandlers?.replaceAllText }
        set { setLegacyHandler(\.replaceAllText, newValue) }
    }
    var onGetSelectedRangeInActiveEditor: (() -> NSRange)? {
        get { activePaneHandlers?.selectedRange }
        set { setLegacyHandler(\.selectedRange, newValue) }
    }
    var onDiagnosticsUpdated: (() -> Void)? {
        get {
            { [weak self] in
                self?.paneHandlers[.primary]?.diagnosticsUpdated?()
                self?.paneHandlers[.secondary]?.diagnosticsUpdated?()
            }
        }
        set { setLegacyHandler(\.diagnosticsUpdated, newValue) }
    }
    var onSelectNextOccurrenceAction: (() -> Void)? {
        get { activePaneHandlers?.selectNextOccurrence }
        set { setLegacyHandler(\.selectNextOccurrence, newValue) }
    }
    var onMoveLinesAction: ((Bool) -> Void)? {
        get { activePaneHandlers?.moveLines }
        set { setLegacyHandler(\.moveLines, newValue) }
    }
    var onDuplicateLinesAction: ((Bool) -> Void)? {
        get { activePaneHandlers?.duplicateLines }
        set { setLegacyHandler(\.duplicateLines, newValue) }
    }
    var onDeleteLinesAction: (() -> Void)? {
        get { activePaneHandlers?.deleteLines }
        set { setLegacyHandler(\.deleteLines, newValue) }
    }
    var onInsertLineAction: ((Bool) -> Void)? {
        get { activePaneHandlers?.insertLine }
        set { setLegacyHandler(\.insertLine, newValue) }
    }
    var onRequestCodeActionsAction: (() -> Void)? {
        get { activePaneHandlers?.requestCodeActions }
        set { setLegacyHandler(\.requestCodeActions, newValue) }
    }
    var onRequestCodeActionsForDiagnosticAction: ((LSPDiagnostic) -> Void)? {
        get { activePaneHandlers?.requestCodeActionsForDiagnostic }
        set { setLegacyHandler(\.requestCodeActionsForDiagnostic, newValue) }
    }
    var onRequestRenameAction: (() -> Void)? {
        get { activePaneHandlers?.requestRename }
        set { setLegacyHandler(\.requestRename, newValue) }
    }
    var onRunTestAtCursorAction: (() -> Void)? {
        get { activePaneHandlers?.runTestAtCursor }
        set { setLegacyHandler(\.runTestAtCursor, newValue) }
    }
    var onGitDiffUpdated: (() -> Void)? {
        get {
            { [weak self] in
                self?.paneHandlers[.primary]?.gitDiffUpdated?()
                self?.paneHandlers[.secondary]?.gitDiffUpdated?()
            }
        }
        set { setLegacyHandler(\.gitDiffUpdated, newValue) }
    }
    var onBookmarksUpdated: (() -> Void)? {
        get {
            { [weak self] in
                self?.paneHandlers[.primary]?.bookmarksUpdated?()
                self?.paneHandlers[.secondary]?.bookmarksUpdated?()
            }
        }
        set { setLegacyHandler(\.bookmarksUpdated, newValue) }
    }

    // Window / Chrome actions
    var onToggleSidebarAction: (() -> Void)?
    var onSelectSidebarModeAction: ((SidebarMode) -> Void)?
    var onEnsureSidebarModeAction: ((SidebarMode) -> Void)?
    var onToggleAISidebarAction: (() -> Void)?
    var onShowAISidebarAction: (() -> Void)?
    var onToggleTerminalAction: (() -> Void)?
    var onShowBottomPanelAction: ((BottomPanelTab) -> Void)?
    var onNewTerminalTabAction: (() -> Void)?
    var onNewWindowRequested: (() -> Void)?
    var onOpenFolderInNewWindowRequested: (() -> Void)?

    var fileIndexTask: Task<Void, Never>?
    var searchTask: Task<Void, Never>?
    var searchGeneration: UInt64 = 0
    var gitMetadataTask: Task<Void, Never>?
    var symbolsTask: Task<Void, Never>?
    var symbolsEditDebounceTask: Task<Void, Never>?
    var symbolRequestGeneration: UInt64 = 0
    /// Optional override for document symbol fetching (used by tests to simulate async/out-of-order LSP responses).
    var documentSymbolsProvider: ((URL, CodeLanguage, String, URL) async -> [LSPDocumentSymbol])?
    var autoSaveTasks: [UUID: Task<Void, Never>] = [:]
    private var hasLoadedWorkspaceTree = false
    private var isNavigatingHistory = false
    private var isPerformingFocusAutoSave = false
    private var fileWatcher: WorkspaceFileWatcher?
    private var fileWatcherGeneration: UInt64 = 0
    private var lspCancellables: Set<AnyCancellable> = []

    let userDefaults: UserDefaults
    var isProductionDefaults: Bool { userDefaults === UserDefaults.standard }

    private static let recentProjectsDefaultsKey = "swiftflash.recentProjects"
    private static let sidebarOutlineExpandedDefaultsKey = "swiftflash.sidebarOutlineExpanded"

    var activeTab: EditorTab? {
        guard let activeTabID else { return nil }
        return openTabs.first { $0.id == activeTabID }
    }

    var secondaryTab: EditorTab? {
        guard let secondaryTabID else { return nil }
        return openTabs.first { $0.id == secondaryTabID }
    }

    var focusedTabID: UUID? {
        if isSplitEditorActive && focusedEditorPane == .secondary {
            return secondaryTabID ?? activeTabID
        }
        return activeTabID
    }

    var focusedTab: EditorTab? {
        guard let id = focusedTabID else { return nil }
        return openTabs.first { $0.id == id }
    }

    func resolvedFileURL(for tab: EditorTab?) -> URL? {
        guard let tab else { return nil }
        if tab.isMarkdownPreview {
            return markdownPreviewSourceURL(for: tab.id)?.standardized
        }
        if let url = tab.url {
            return url.standardized
        }
        if let key = tab.virtualKey,
           let rel = gitWorkflow.diffSessionsByKey[key]?.parsed.relativePath,
           let repoTop = verifiedGitRepoTopLevel() {
            let candidate = repoTop.appendingPathComponent(rel).standardized
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
        return nil
    }

    var focusedFileURL: URL? {
        resolvedFileURL(for: focusedTab)
    }

    var secondaryOpenFilePath: String? {
        guard isSplitEditorActive else { return nil }
        let otherTab = focusedEditorPane == .secondary ? activeTab : secondaryTab
        guard otherTab?.id != focusedTabID else { return nil }
        return resolvedFileURL(for: otherTab)?.standardized.path
    }

    private var activePaneHandlers: EditorPaneHandlers? {
        if isSplitEditorActive, let h = paneHandlers[focusedEditorPane] {
            return h
        }
        return paneHandlers[.primary] ?? paneHandlers[.secondary]
    }

    private func setLegacyHandler<T>(_ keyPath: WritableKeyPath<EditorPaneHandlers, T?>, _ value: T?) {
        var h = paneHandlers[.primary] ?? EditorPaneHandlers()
        h[keyPath: keyPath] = value
        paneHandlers[.primary] = h
    }

    func registerEditorHandlers(_ handlers: EditorPaneHandlers, for pane: EditorPane) {
        paneHandlers[pane] = handlers
    }

    func unregisterEditorHandlers(for pane: EditorPane) {
        paneHandlers.removeValue(forKey: pane)
    }

    func handlers(for pane: EditorPane) -> EditorPaneHandlers? {
        paneHandlers[pane]
    }

    init(
        initialURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        restoreLastProjectIfNil: Bool = true,
        fileTagsStorageDirectory: URL? = nil,
        bookmarksStorageDirectory: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self.showsLineBlame = userDefaults.bool(forKey: "swiftflash.showsLineBlame")
        self.isSidebarOutlineExpanded = userDefaults.bool(forKey: Self.sidebarOutlineExpandedDefaultsKey)
        self.fileHistory = userDefaults === UserDefaults.standard ? .shared : nil
        if let fileTagsStorageDirectory {
            self.fileTagsCache = ProjectFileTagsCache(storageDirectory: fileTagsStorageDirectory)
        } else if userDefaults === UserDefaults.standard {
            self.fileTagsCache = ProjectFileTagsCache(storageDirectory: ProjectFileTagsLoader.defaultStorageDirectory)
        } else {
            let key = "swiftflash.testFileTagsStorageDir"
            let path = userDefaults.string(forKey: key) ?? {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("SwiftFlashFileTagsStore-\(UUID().uuidString)", isDirectory: true)
                userDefaults.set(dir.path, forKey: key)
                return dir.path
            }()
            self.fileTagsCache = ProjectFileTagsCache(storageDirectory: URL(fileURLWithPath: path, isDirectory: true))
        }
        if let bookmarksStorageDirectory {
            self.bookmarksCache = ProjectBookmarksCache(storageDirectory: bookmarksStorageDirectory)
        } else if userDefaults === UserDefaults.standard {
            self.bookmarksCache = ProjectBookmarksCache(storageDirectory: ProjectBookmarksLoader.defaultStorageDirectory)
        } else {
            let key = "swiftflash.testBookmarksStorageDir"
            let path = userDefaults.string(forKey: key) ?? {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("SwiftFlashBookmarksStore-\(UUID().uuidString)", isDirectory: true)
                userDefaults.set(dir.path, forKey: key)
                return dir.path
            }()
            self.bookmarksCache = ProjectBookmarksCache(storageDirectory: URL(fileURLWithPath: path, isDirectory: true))
        }

        let startURL: URL?
        if let initialURL, Self.isExistingDirectory(initialURL) {
            startURL = initialURL.standardized
        } else if restoreLastProjectIfNil {
            let savedPaths = userDefaults.stringArray(forKey: Self.recentProjectsDefaultsKey) ?? []
            startURL = savedPaths
                .map { URL(fileURLWithPath: $0).standardized }
                .first { Self.isExistingDirectory($0) }
        } else {
            startURL = nil
        }

        if let startURL {
            self.rootURL = startURL
            self.hasWorkspaceOpen = true
            self.windowProjects = [startURL]
            loadRecentProjects(currentURL: startURL)
            reloadFileTags(resetFilter: true)
            reloadBookmarks()
            reloadWorkspace()
            if !restorePersistedSessionIfAvailable(for: startURL) {
                openInitialFiles()
            }
            startFileWatcher(for: startURL)
        } else {
            self.rootURL = FileManager.default.homeDirectoryForCurrentUser.standardized
            self.hasWorkspaceOpen = false
            self.windowProjects = []
            self.recentProjects = []
            self.rootItems = []
            self.allWorkspaceFiles = []
        }
        self.aiChatStore.switchProject(to: self.aiProjectScopeKey)

        if isProductionDefaults {
            ThemeManager.shared.$editing.removeDuplicates().scan((preferences, preferences)) { ($0.1, $1) }
                .dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] previous, next in
                    guard let self else { return }
                    if previous.editorConfig != next.editorConfig || previous.width != next.width ||
                        previous.detectIndent != next.detectIndent || previous.useTabs != next.useTabs || previous.crlf != next.crlf {
                        self.refreshEditingRules()
                    }
                    if self.hasWorkspaceOpen && (previous.excluded != next.excluded || previous.showHidden != next.showHidden) {
                        self.reloadWorkspace(refreshGit: false)
                    }
                }.store(in: &lspCancellables)
            if self.hasWorkspaceOpen {
                LSPManager.shared.registerWorkspaceOwner(self.rootURL, ownerID: self.workspaceID)
            }
            NotificationCenter.default.publisher(
                for: LSPManager.diagnosticsDidUpdateNotification,
                object: LSPManager.shared
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self,
                      let url = note.userInfo?["url"] as? URL,
                      let diagnostics = note.userInfo?["diagnostics"] as? [LSPDiagnostic] else { return }
                let incomingRoot = (note.userInfo?["workspaceRoot"] as? URL)?.standardized
                let incomingSession = note.userInfo?["sessionID"] as? UUID
                let key = url.standardized.path
                let matchesWorkspace = (incomingRoot == nil) || (incomingRoot?.path == self.rootURL.standardized.path)
                let isOpenHere = self.openTabs.contains { $0.url?.standardized.path == key }
                guard matchesWorkspace || isOpenHere else { return }

                if let incomingSession {
                    if diagnostics.isEmpty {
                        if let existingSession = self.latestDiagnosticSessionByFile[key], existingSession != incomingSession {
                            return
                        }
                        self.latestDiagnosticSessionByFile.removeValue(forKey: key)
                    } else {
                        self.latestDiagnosticSessionByFile[key] = incomingSession
                    }
                }
                if diagnostics.isEmpty {
                    self.diagnosticsByFile.removeValue(forKey: key)
                } else {
                    self.diagnosticsByFile[key] = diagnostics
                }
                self.onDiagnosticsUpdated?()
            }
            .store(in: &lspCancellables)

            NotificationCenter.default.publisher(
                for: LSPManager.serverBecameReadyNotification,
                object: LSPManager.shared
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.connectActiveTabToLSP()
            }
            .store(in: &lspCancellables)

            NotificationCenter.default.publisher(
                for: LSPManager.applyWorkspaceEditNotification,
                object: LSPManager.shared
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self,
                      let edit = note.userInfo?["edit"] as? LSPWorkspaceEdit else { return }
                let incomingRoot = (note.userInfo?["workspaceRoot"] as? URL)?.standardized
                if let incomingRoot, incomingRoot.path != self.rootURL.standardized.path {
                    return
                }
                let label = note.userInfo?["label"] as? String
                _ = self.applyWorkspaceEdit(edit, description: label)
            }
            .store(in: &lspCancellables)

            LSPManager.shared.refreshStatuses()
        }
    }

    deinit {
        fileWatcher?.stop()
    }

    func teardownResources() {
        isTornDown = true
        gitWorkflow.comparisonTask?.cancel()
        cancelPendingOpens()
        searchState.replaceTask?.cancel()
        restoreTask?.cancel()
        captureClosingHistory(openTabs)
        for (key, session) in projectSessions where key != rootURL.standardized.path {
            captureClosingHistory(session.openTabs)
        }
        recovery.finish()
        cancelModeChecks()
        fileWatcherGeneration &+= 1
        searchGeneration &+= 1
        gitMetadataGeneration &+= 1
        activeOverlay = .none
        persistCurrentProjectSession()
        if isProductionDefaults {
            for tab in openTabs {
                if let url = tab.url {
                    LSPManager.shared.notifyDocumentClosed(
                        url: url,
                        language: tab.language,
                        workspaceRoot: rootURL,
                        ownerID: tab.id
                    )
                }
            }
            LSPManager.shared.unregisterWorkspaceOwner(rootURL, ownerID: workspaceID)
        }
        fileWatcher?.stop()
        fileWatcher = nil
        fileIndexTask?.cancel()
        searchTask?.cancel()
        gitMetadataTask?.cancel()
        symbolsTask?.cancel()
        symbolsEditDebounceTask?.cancel()
        symbolRequestGeneration &+= 1
        cancelAllAutoSaves()
        taskRunner.resetProject()
        aiChatStore.cancel()
        lspCancellables.removeAll()
    }

    static func isExistingDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.standardized.path, isDirectory: &isDir) && isDir.boolValue
    }

    func beginGitOperation() {
        activeGitOperationCount += 1
        isGitOperationInProgress = true
    }

    func endGitOperation() {
        activeGitOperationCount = max(0, activeGitOperationCount - 1)
        isGitOperationInProgress = activeGitOperationCount > 0
    }

    // MARK: - FSEvents File Watcher

    func startFileWatcher(for directory: URL) {
        fileWatcher?.stop()
        fileWatcherGeneration &+= 1
        let expectedGen = fileWatcherGeneration
        let expectedRootPath = directory.standardized.path
        guard Self.isExistingDirectory(directory) else { return }
        let watcher = WorkspaceFileWatcher(debounceInterval: 0.28) { [weak self] batch in
            Task { @MainActor [weak self] in
                guard let self,
                      self.fileWatcherGeneration == expectedGen,
                      self.rootURL.standardized.path == expectedRootPath else { return }
                self.handleExternalFileChangeBatch(batch)
            }
        }
        watcher.start(watching: directory)
        self.fileWatcher = watcher
    }

    func handleExternalFileChangeBatch(_ batch: WorkspaceFileChangeBatch) {
        guard hasWorkspaceOpen else { return }

        if batch.modifiedFilePaths.contains(where: { $0.hasSuffix("/.editorconfig") }) || (batch.structureChanged && configCache.hasChanges) {
            refreshEditingRules()
        }
        if batch.modifiedFilePaths.contains(where: { $0.hasSuffix("/.swiftflash/settings.json") }) || (batch.structureChanged && projectSettingsCache.hasDiskChange(for: rootURL)) {
            reloadProjectSettings()
            if !batch.structureChanged { reloadWorkspace(refreshGit: false) }
        }
        if batch.modifiedFilePaths.contains(where: { $0.hasSuffix("/.swiftflash/file-tags.json") }) || (batch.structureChanged && fileTagsCache.hasDiskChange(for: rootURL)) {
            reloadFileTags()
        }
        if !batch.structureChanged && batch.modifiedFilePaths.contains(where: { $0.hasSuffix("/.swiftflash/tasks.json") || $0 == rootURL.appendingPathComponent("Package.swift").path }) {
            refreshTasksForCurrentContext()
        }
        if batch.structureChanged {
            reloadWorkspace(refreshGit: false)
        }
        if batch.gitChanged || batch.structureChanged {
            refreshGitMetadata()
        }

        if batch.structureChanged {
            recheckOpenTabsDiskState(onlyPaths: nil)
        } else if !batch.modifiedFilePaths.isEmpty {
            let modifiedSet = Set(batch.modifiedFilePaths.map { URL(fileURLWithPath: $0).standardized.path })
            recheckOpenTabsDiskState(onlyPaths: modifiedSet)
        }

        if !batch.modifiedFilePaths.isEmpty || batch.structureChanged {
            let modifiedSet = batch.structureChanged
                ? nil
                : Set(batch.modifiedFilePaths.map { URL(fileURLWithPath: $0).standardized.path })
            // Also keep detached Markdown preview tabs fresh if their source file changed on disk after closing.
            var updatedTabs = openTabs
            var anyPreviewMutated = false
            for idx in updatedTabs.indices where updatedTabs[idx].isMarkdownPreview {
                let previewID = updatedTabs[idx].id
                guard let source = markdownPreviewSources[previewID],
                      let sourceURL = source.sourceURL else { continue }
                let sourcePath = sourceURL.standardized.path
                let resolvedPath = sourceURL.resolvingSymlinksInPath().standardized.path
                if let modifiedSet,
                   !modifiedSet.contains(sourcePath) && !modifiedSet.contains(resolvedPath) {
                    continue
                }
                let hasDirtySourceTab = updatedTabs.contains {
                    !$0.isMarkdownPreview && $0.isDirty && $0.url?.standardized.path == sourcePath
                }
                guard !hasDirtySourceTab,
                      FileManager.default.fileExists(atPath: sourcePath),
                      Self.isWithinEditableFileSizeLimit(sourceURL),
                      let data = try? Data(contentsOf: sourceURL),
                      let decoded = Self.decodeTextFileWithEncoding(data),
                      !DocumentPolicy.identical(updatedTabs[idx].content, decoded.text) else { continue }
                updatedTabs[idx].replaceBufferAndMarkSaved(decoded.text)
                updatedTabs[idx].externalReloadRevision += 1
                anyPreviewMutated = true
            }
            if anyPreviewMutated {
                openTabs = updatedTabs
            }
        }
    }

    enum DiskRecheckProbeResult: Equatable, Sendable {
        case missingOnDisk
        case skippedLargeUnchanged(isReadOnly: Bool)
        case unreadable(isReadOnly: Bool)
        case loaded(
            isReadOnly: Bool,
            snapshot: FileDiskSnapshot?,
            text: String,
            encoding: String.Encoding,
            hasUTF8BOM: Bool,
            hash: Data
        )
    }

    /// Pure disk probe for `recheckOpenTabsDiskState`: reads filesystem state, preserves same-size/same-mtime
    /// byte-hash detection for files <= 1 MB, and keeps > 1 MB unchanged-metadata fast-skip.
    nonisolated static func probeDiskStateForRecheck(
        url: URL,
        onlyPaths: Set<String>?,
        wasDeleted: Bool,
        baselineSnapshot: FileDiskSnapshot?,
        hasExternalConflict: Bool
    ) -> DiskRecheckProbeResult {
        let fm = FileManager.default
        let tabPath = url.standardized.path
        guard fm.fileExists(atPath: tabPath) else {
            return .missingOnDisk
        }
        let isReadOnly = !fm.isWritableFile(atPath: url.path)
        let currentMeta = FileDiskSnapshot.capture(at: url)
        if onlyPaths == nil, !wasDeleted,
           let baseline = baselineSnapshot,
           let currentMeta,
           currentMeta == baseline,
           !hasExternalConflict,
           (currentMeta.fileSize ?? 0) > 1_048_576 {
            return .skippedLargeUnchanged(isReadOnly: isReadOnly)
        }
        guard Self.isWithinEditableFileSizeLimit(url),
              let data = try? Data(contentsOf: url),
              let decoded = SafeTextFileIO.decode(data, mode: .allowLatin1Fallback) else {
            return .unreadable(isReadOnly: isReadOnly)
        }
        let diskHash = Self.sha256Digest(of: data)
        let hasBOM = data.starts(with: SafeTextFileIO.utf8BOM)
        return .loaded(
            isReadOnly: isReadOnly,
            snapshot: currentMeta,
            text: decoded.text,
            encoding: decoded.encoding,
            hasUTF8BOM: hasBOM,
            hash: diskHash
        )
    }

    func recheckOpenTabsDiskState(onlyPaths: Set<String>? = nil, dirtyOnly: Bool = false) {
        var updatedTabs = openTabs
        var anyTabsMutated = false
        var anyFocusedChanged = false
        var previewSyncs: [(url: URL, content: String)] = []

        for idx in updatedTabs.indices {
            guard updatedTabs[idx].virtualKey == nil,
                  let tabURL = updatedTabs[idx].url else { continue }
            if dirtyOnly && !updatedTabs[idx].isDirty { continue }

            let tabPath = tabURL.standardized.path
            let resolvedTabPath = tabURL.resolvingSymlinksInPath().standardized.path
            if let onlyPaths,
               !onlyPaths.contains(tabPath) && !onlyPaths.contains(resolvedTabPath) {
                continue
            }

            var tab = updatedTabs[idx]
            var tabMutated = false
            let wasDeleted = tab.isDeletedOnDisk

            let probe = Self.probeDiskStateForRecheck(
                url: tabURL,
                onlyPaths: onlyPaths,
                wasDeleted: wasDeleted,
                baselineSnapshot: tab.savedDiskSnapshot,
                hasExternalConflict: tab.hasExternalConflict
            )

            switch probe {
            case .missingOnDisk:
                if !tab.isDeletedOnDisk {
                    tab.isDeletedOnDisk = true
                    tabMutated = true
                    cancelAutoSave(for: tab.id)
                    statusMessage = L10n("status.externalFileDeletedFormat", tab.title)
                }
                markExternalConflictDiffStaleIfNeeded(forTabID: tab.id, reason: L10n("editor.externalConflict.staleDiskDeleted"))

            case .skippedLargeUnchanged(let isReadOnly), .unreadable(let isReadOnly):
                if tab.isReadOnlyOnDisk != isReadOnly {
                    tab.isReadOnlyOnDisk = isReadOnly
                    tabMutated = true
                }
                if case .unreadable = probe {
                    markExternalConflictDiffStaleIfNeeded(forTabID: tab.id, reason: L10n("editor.externalConflict.staleDiskChanged"))
                }

            case .loaded(let isReadOnly, let currentMeta, let diskText, let diskEncoding, let hasBOM, let diskHash):
                if tab.isReadOnlyOnDisk != isReadOnly {
                    tab.isReadOnlyOnDisk = isReadOnly
                    tabMutated = true
                }

                if !tab.isDirty {
                    let textChanged = !DocumentPolicy.identical(tab.content, diskText)
                    let encodingChanged = tab.encoding != diskEncoding || tab.hadUTF8BOM != hasBOM
                    if textChanged || encodingChanged || wasDeleted || tab.hasExternalConflict {
                        tab.hadUTF8BOM = hasBOM
                        tab.encoding = diskEncoding
                        tab.lineEnding = LineEnding.detect(in: diskText)
                        tab.replaceBufferAndMarkSaved(
                            diskText,
                            diskSnapshot: currentMeta,
                            diskContentHash: diskHash,
                            isDeletedOnDisk: false
                        )
                        tab.externalReloadRevision += 1
                        tabMutated = true
                        previewSyncs.append((tabURL, diskText))
                        if isProductionDefaults && !tab.isLargeFileMode {
                            LSPManager.shared.recordOwnerBufferContent(url: tabURL, ownerID: tab.id, content: diskText)
                            LSPManager.shared.notifyDocumentChanged(
                                url: tabURL,
                                language: tab.language,
                                content: diskText,
                                workspaceRoot: rootURL
                            )
                        }
                        if tab.id == focusedTabID {
                            anyFocusedChanged = true
                        }
                    } else {
                        if tab.savedDiskSnapshot != currentMeta {
                            tab.savedDiskSnapshot = currentMeta
                            tabMutated = true
                        }
                        if tab.savedDiskContentHash != diskHash {
                            tab.savedDiskContentHash = diskHash
                            tabMutated = true
                        }
                    }
                } else {
                    if wasDeleted {
                        tab.isDeletedOnDisk = false
                        tabMutated = true
                    }
                    let baselineMatches: Bool
                    if let baselineHash = tab.savedDiskContentHash {
                        baselineMatches = (diskHash == baselineHash)
                    } else {
                        baselineMatches = (DocumentPolicy.identical(diskText, tab.savedContent) && diskEncoding == tab.encoding)
                    }
                    if baselineMatches {
                        if tab.savedDiskSnapshot != currentMeta {
                            tab.savedDiskSnapshot = currentMeta
                            tabMutated = true
                        }
                    } else if !DocumentPolicy.identical(diskText, tab.content) || diskEncoding != tab.encoding || wasDeleted {
                        if !tab.hasExternalConflict {
                            tab.hasExternalConflict = true
                            tabMutated = true
                            cancelAutoSave(for: tab.id)
                            statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                        }
                        if case .externalConflict(let conflict) = gitWorkflow.diffSessionsByKey[Self.externalConflictDiffKey(forTabID: tab.id)]?.origin,
                           conflict.diskContentHash != diskHash {
                            markExternalConflictDiffStaleIfNeeded(forTabID: tab.id, reason: L10n("editor.externalConflict.staleDiskChanged"))
                        }
                    }
                }
            }

            if tabMutated {
                updatedTabs[idx] = tab
                anyTabsMutated = true
            }
        }

        // Coalesce any Markdown preview updates into the same single openTabs assignment.
        for sync in previewSyncs {
            let key = EditorTab.markdownPreviewKeyPrefix + sync.url.standardized.path
            if let previewIdx = updatedTabs.firstIndex(where: { $0.virtualKey == key }),
               !DocumentPolicy.identical(updatedTabs[previewIdx].content, sync.content) {
                updatedTabs[previewIdx].replaceBufferAndMarkSaved(sync.content)
                updatedTabs[previewIdx].externalReloadRevision += 1
                anyTabsMutated = true
            }
        }

        if anyTabsMutated {
            openTabs = updatedTabs
        }

        if anyFocusedChanged {
            refreshActiveDocumentSymbols()
            syncFindStateAfterTabOrFocusChange()
            onGitDiffUpdated?()
        }
    }

    func reloadConflictedTab(id: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }), let url = openTabs[idx].url else { return }
        guard Self.isWithinEditableFileSizeLimit(url), let data = try? Data(contentsOf: url) else {
            statusMessage = L10n("status.failedOpenFileFormat", url.lastPathComponent, CocoaError(.fileReadUnknown).localizedDescription)
            return
        }
        guard let decoded = Self.decodeTextFileWithEncoding(data) else {
            statusMessage = L10n("status.binaryFileFormat", url.lastPathComponent)
            return
        }
        let diskText = decoded.text
        let diskMeta = FileDiskSnapshot.capture(at: url)
        let diskHash = Self.sha256Digest(of: data)
        cancelAutoSave(for: id)
        var updated = openTabs[idx]
        updated.hadUTF8BOM = data.starts(with: SafeTextFileIO.utf8BOM)
        updated.encoding = decoded.encoding
        updated.lineEnding = LineEnding.detect(in: diskText)
        updated.replaceBufferAndMarkSaved(
            diskText,
            diskSnapshot: diskMeta,
            diskContentHash: diskHash,
            isDeletedOnDisk: false
        )
        updated.externalReloadRevision += 1
        openTabs[idx] = updated
        refreshEditingRules()
        syncMarkdownPreviewIfOpen(forSourceURL: url, content: diskText)
        statusMessage = L10n("status.reloadedFromDiskFormat", updated.title)
        if isProductionDefaults {
            LSPManager.shared.recordOwnerBufferContent(url: url, ownerID: openTabs[idx].id, content: diskText)
            LSPManager.shared.notifyDocumentChanged(
                url: url,
                language: openTabs[idx].language,
                content: diskText,
                workspaceRoot: rootURL
            )
        }
        if id == focusedTabID {
            refreshActiveDocumentSymbols()
            syncFindStateAfterTabOrFocusChange()
        }
        onGitDiffUpdated?()
        markExternalConflictDiffResolvedIfNeeded(forTabID: id, message: L10n("editor.externalConflict.resolvedReloaded"))
    }

    func keepLocalChangesForTab(id: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return }
        if let url = openTabs[idx].url,
           FileManager.default.fileExists(atPath: url.standardized.path),
           let data = try? Data(contentsOf: url) {
            openTabs[idx].savedDiskSnapshot = FileDiskSnapshot.capture(at: url)
            openTabs[idx].savedDiskContentHash = Self.sha256Digest(of: data)
            openTabs[idx].isDeletedOnDisk = false
        }
        openTabs[idx].hasExternalConflict = false
        markExternalConflictDiffResolvedIfNeeded(forTabID: id, message: L10n("editor.externalConflict.resolvedKeptLocal"))
    }

    func autoSaveTabIfLeavingOnFocusChange(from leavingTabID: UUID?, to enteringTabID: UUID?) {
        guard !isPerformingFocusAutoSave,
              ThemeManager.shared.autoSaveMode == .onFocusChange,
              let leavingTabID,
              leavingTabID != enteringTabID else {
            return
        }
        isPerformingFocusAutoSave = true
        defer { isPerformingFocusAutoSave = false }
        autoSaveTabIfNeeded(id: leavingTabID)
    }

    // MARK: - Overlay Control

    func openSettings(section: SettingsSection = .appearance) {
        preferredSettingsSection = section
        activeOverlay = .settings
    }

    func toggleOverlay(_ mode: OverlayPanelMode) {
        cancelTabSwitcher()
        if activeOverlay == mode {
            dismissOverlay()
        } else {
            activeOverlay = mode
            if mode == .worktreeSwitcher || mode == .branchSwitcher {
                refreshGitMetadata()
            } else if mode == .symbolOutline {
                refreshActiveDocumentSymbols()
            }
        }
    }

    func dismissOverlay() {
        activeOverlay = .none
        onFocusEditorRequested?()
    }

    // MARK: - Navigation History (Back / Forward)

    func currentNavigationLocation() -> NavigationLocation? {
        guard let tab = focusedTab, let url = tab.url else { return nil }
        let state = tabViewStates[tab.id]
        let line = max(1, state?.cursorLine ?? editorStatus.cursorLine)
        let col = max(1, state?.cursorColumn ?? editorStatus.cursorColumn)
        return NavigationLocation(url: url, line: line, column: col)
    }

    func recordCurrentNavigationLocation() {
        guard !isNavigatingHistory, let loc = currentNavigationLocation() else { return }
        navigationHistory.record(loc)
    }

    func navigateBack() {
        guard let target = navigationHistory.goBack(from: currentNavigationLocation()) else { return }
        isNavigatingHistory = true
        defer { isNavigatingHistory = false }
        openFile(url: target.url, atLine: target.line, atColumn: target.column, recordHistory: false)
    }

    func navigateForward() {
        guard let target = navigationHistory.goForward(from: currentNavigationLocation()) else { return }
        isNavigatingHistory = true
        defer { isNavigatingHistory = false }
        openFile(url: target.url, atLine: target.line, atColumn: target.column, recordHistory: false)
    }

    func jumpToNavigationHistoryEntry(_ entry: NavigationHistoryEntry) {
        let stdURL = entry.location.url.standardized
        guard FileManager.default.fileExists(atPath: stdURL.path) else {
            statusMessage = L10n("status.externalFileDeletedFormat", stdURL.lastPathComponent)
            return
        }
        openFile(url: stdURL, atLine: entry.location.line, atColumn: entry.location.column, recordHistory: true)
    }

    // MARK: - Split Editor Controls

    func toggleSplitEditor() {
        if isSplitEditorActive {
            closeSplitEditor()
        } else {
            guard !openTabs.isEmpty else { return }
            let leavingTabID = focusedTabID
            isSplitEditorActive = true
            if let existingSecondary = secondaryTabID, openTabs.contains(where: { $0.id == existingSecondary }) {
                // Keep existing secondary tab
            } else if let otherTab = openTabs.first(where: { $0.id != activeTabID }) {
                secondaryTabID = otherTab.id
            } else {
                secondaryTabID = activeTabID
            }
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: secondaryTabID)
            focusedEditorPane = .secondary
            if let secID = secondaryTabID, let state = tabViewStates[secID] {
                editorStatus.cursorLine = state.cursorLine
                editorStatus.cursorColumn = state.cursorColumn
            } else {
                editorStatus.cursorLine = 1
                editorStatus.cursorColumn = 1
            }
            syncFindStateAfterTabOrFocusChange()
            refreshTasksForCurrentContext()
            refreshActiveDocumentSymbols()
            handlers(for: .secondary)?.focusEditor?()
            persistCurrentProjectSession()
        }
    }

    func closeSplitPane(_ pane: EditorPane) {
        guard isSplitEditorActive else { return }
        let leavingTabID = focusedTabID
        if pane == .primary {
            activeTabID = secondaryTabID ?? activeTabID
        }
        autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: activeTabID)
        secondaryTabID = nil
        isSplitEditorActive = false
        focusedEditorPane = .primary
        syncFindStateAfterTabOrFocusChange()
        refreshTasksForCurrentContext()
        refreshActiveDocumentSymbols()
        handlers(for: .primary)?.focusEditor?()
        persistCurrentProjectSession()
    }

    func closeSplitEditor() {
        closeSplitPane(.secondary)
    }

    // MARK: - Markdown Preview Controls (Independent Virtual Tabs)

    struct MarkdownPreviewSource: Equatable, Sendable {
        let sourceKey: String
        let sourceURL: URL?
        let sourceTitle: String
    }

    private func markdownSourceKey(for tab: EditorTab) -> String {
        if let url = tab.url {
            return url.standardized.path
        }
        return tab.id.uuidString
    }

    func markdownSourceKeyForTab(_ tab: EditorTab) -> String {
        if tab.isMarkdownPreview {
            return markdownPreviewSources[tab.id]?.sourceKey
                ?? tab.virtualKey.map { String($0.dropFirst(EditorTab.markdownPreviewKeyPrefix.count)) }
                ?? tab.id.uuidString
        }
        return markdownSourceKey(for: tab)
    }

    func isSplitShowingMarkdownPair(sourceKey: String) -> Bool {
        guard isSplitEditorActive,
              let primary = activeTab,
              let secondary = secondaryTab,
              primary.isMarkdownPreview != secondary.isMarkdownPreview else {
            return false
        }
        return markdownSourceKeyForTab(primary) == sourceKey
            && markdownSourceKeyForTab(secondary) == sourceKey
    }

    func markdownSourcePane(forPreviewTabID previewTabID: UUID) -> EditorPane? {
        guard isSplitEditorActive,
              let previewTab = openTabs.first(where: { $0.id == previewTabID }) else {
            return nil
        }
        let key = markdownSourceKeyForTab(previewTab)
        if let primary = activeTab, !primary.isMarkdownPreview, markdownSourceKey(for: primary) == key {
            return .primary
        }
        if let secondary = secondaryTab, !secondary.isMarkdownPreview, markdownSourceKey(for: secondary) == key {
            return .secondary
        }
        return nil
    }

    func currentMarkdownSourceTopLine(forPreviewTabID previewTabID: UUID) -> Int? {
        if let pane = markdownSourcePane(forPreviewTabID: previewTabID),
           let topLine = handlers(for: pane)?.currentTopVisibleLine?() {
            return max(1, topLine)
        }
        guard let source = markdownPreviewSources[previewTabID],
              let sourceTab = openTabs.first(where: { !$0.isMarkdownPreview && markdownSourceKey(for: $0) == source.sourceKey }) else {
            return nil
        }
        return tabViewStates[sourceTab.id].map { max(1, $0.cursorLine) }
    }

    func jumpToMarkdownSourceLine(_ line: Int, fromPreviewTabID previewTabID: UUID) {
        let targetLine = max(1, line)
        if let pane = markdownSourcePane(forPreviewTabID: previewTabID) {
            focusPane(pane)
            handlers(for: pane)?.jumpToLocation?(targetLine, 1)
            return
        }
        guard let source = markdownPreviewSources[previewTabID] else { return }
        if let existingSource = openTabs.first(where: { !$0.isMarkdownPreview && markdownSourceKey(for: $0) == source.sourceKey }) {
            let leavingTabID = focusedTabID
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: existingSource.id)
            activeTabID = existingSource.id
            secondaryTabID = previewTabID
            isSplitEditorActive = true
            focusedEditorPane = .primary
            if let idx = openTabs.firstIndex(where: { $0.id == existingSource.id }) {
                openTabs[idx].pendingJumpLine = targetLine
                openTabs[idx].pendingJumpColumn = 1
                openTabs[idx].pendingJumpLength = nil
            }
            syncFindStateAfterTabOrFocusChange()
            handlers(for: .primary)?.jumpToLocation?(targetLine, 1)
            handlers(for: .primary)?.focusEditor?()
        } else if let url = source.sourceURL, FileManager.default.fileExists(atPath: url.path) {
            secondaryTabID = previewTabID
            isSplitEditorActive = true
            openFile(url: url, atLine: targetLine, atColumn: 1, recordHistory: true, targetPane: .primary)
        }
    }

    func scrollFocusedEditorToLineStart() {
        handlers(for: focusedEditorPane)?.scrollToLineStart?()
    }

    func markdownPreviewSourceURL(for previewTabID: UUID) -> URL? {
        markdownPreviewSources[previewTabID]?.sourceURL
    }

    func hasOpenMarkdownPreview(for sourceTab: EditorTab) -> Bool {
        let key = EditorTab.markdownPreviewKeyPrefix + markdownSourceKey(for: sourceTab)
        return openTabs.contains { $0.virtualKey == key }
    }

    func canOpenMarkdownSource(forPreviewTabID previewTabID: UUID) -> Bool {
        guard let source = markdownPreviewSources[previewTabID] else { return false }
        if let url = source.sourceURL, FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        return openTabs.contains { !$0.isMarkdownPreview && markdownSourceKey(for: $0) == source.sourceKey }
    }

    func syncMarkdownPreviewIfOpen(forSourceURL url: URL, content: String) {
        let key = EditorTab.markdownPreviewKeyPrefix + url.standardized.path
        guard let previewIdx = openTabs.firstIndex(where: { $0.virtualKey == key }) else { return }
        if !DocumentPolicy.identical(openTabs[previewIdx].content, content) {
            var updated = openTabs[previewIdx]
            updated.replaceBufferAndMarkSaved(content)
            updated.externalReloadRevision += 1
            openTabs[previewIdx] = updated
        }
    }

    @discardableResult
    func openMarkdownPreview(for sourceTab: EditorTab, fullOnly: Bool = false) -> UUID? {
        guard sourceTab.language == .markdown, !sourceTab.isMarkdownPreview else { return nil }
        let sourceKey = markdownSourceKey(for: sourceTab)
        let virtualKey = EditorTab.markdownPreviewKeyPrefix + sourceKey
        let previewTitle = L10n("editor.markdown.previewTabTitleFormat", sourceTab.title)

        let previewID: UUID
        if let existingIdx = openTabs.firstIndex(where: { $0.virtualKey == virtualKey }) {
            if !DocumentPolicy.identical(openTabs[existingIdx].content, sourceTab.content) {
                openTabs[existingIdx].replaceBufferAndMarkSaved(sourceTab.content)
                openTabs[existingIdx].externalReloadRevision += 1
            }
            previewID = openTabs[existingIdx].id
        } else {
            let tab = EditorTab(
                id: UUID(),
                url: nil,
                virtualKey: virtualKey,
                title: previewTitle,
                content: sourceTab.content,
                savedContent: sourceTab.content,
                language: .markdown
            )
            if let sourceIdx = openTabs.firstIndex(where: { $0.id == sourceTab.id }) {
                openTabs.insert(tab, at: max(sourceIdx + 1, pinnedCount))
            } else {
                openTabs.append(tab)
            }
            previewID = tab.id
        }

        markdownPreviewSources[previewID] = MarkdownPreviewSource(
            sourceKey: sourceKey,
            sourceURL: sourceTab.url?.standardized,
            sourceTitle: sourceTab.title
        )

        if fullOnly {
            autoSaveTabIfLeavingOnFocusChange(from: focusedTabID, to: previewID)
            isSplitEditorActive = false
            secondaryTabID = nil
            activeTabID = previewID
            focusedEditorPane = .primary
        } else {
            let sourcePane: EditorPane
            if isSplitEditorActive && secondaryTabID == sourceTab.id && activeTabID != sourceTab.id {
                sourcePane = .secondary
                activeTabID = previewID
            } else {
                sourcePane = .primary
                secondaryTabID = previewID
            }
            autoSaveTabIfLeavingOnFocusChange(from: focusedTabID, to: sourceTab.id)
            isSplitEditorActive = true
            focusedEditorPane = sourcePane
        }
        syncFindStateAfterTabOrFocusChange()
        refreshActiveDocumentSymbols()
        return previewID
    }

    func focusPreviewOnly(tabID: UUID) {
        guard openTabs.contains(where: { $0.id == tabID }) else { return }
        autoSaveTabIfLeavingOnFocusChange(from: focusedTabID, to: tabID)
        isSplitEditorActive = false
        secondaryTabID = nil
        activeTabID = tabID
        focusedEditorPane = .primary
        syncFindStateAfterTabOrFocusChange()
        refreshActiveDocumentSymbols()
    }

    func openMarkdownSourceBeside(previewTabID: UUID) {
        guard let source = markdownPreviewSources[previewTabID] else { return }
        let leavingTabID = focusedTabID
        if let existingSource = openTabs.first(where: { !$0.isMarkdownPreview && markdownSourceKey(for: $0) == source.sourceKey }) {
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: existingSource.id)
            activeTabID = existingSource.id
            secondaryTabID = previewTabID
            isSplitEditorActive = true
            focusedEditorPane = .primary
            syncFindStateAfterTabOrFocusChange()
            refreshActiveDocumentSymbols()
            handlers(for: .primary)?.focusEditor?()
        } else if let url = source.sourceURL, FileManager.default.fileExists(atPath: url.path) {
            secondaryTabID = previewTabID
            isSplitEditorActive = true
            openFile(url: url, targetPane: .primary)
        }
    }

    func toggleMarkdownPreview() {
        guard let tab = focusedTab, tab.language == .markdown else { return }
        if tab.isMarkdownPreview {
            openMarkdownSourceBeside(previewTabID: tab.id)
            return
        }
        let virtualKey = EditorTab.markdownPreviewKeyPrefix + markdownSourceKey(for: tab)
        if isSplitEditorActive,
           let previewTab = openTabs.first(where: { $0.virtualKey == virtualKey }),
           (activeTabID == previewTab.id || secondaryTabID == previewTab.id) {
            closeTab(id: previewTab.id)
            return
        }
        openMarkdownPreview(for: tab, fullOnly: false)
    }

    func toggleFullMarkdownPreview() {
        guard let tab = focusedTab, tab.language == .markdown else { return }
        if tab.isMarkdownPreview {
            if isSplitEditorActive {
                focusPreviewOnly(tabID: tab.id)
            } else {
                openMarkdownSourceBeside(previewTabID: tab.id)
            }
            return
        }
        openMarkdownPreview(for: tab, fullOnly: true)
    }

    func openInSecondaryPane(tabID: UUID) {
        guard openTabs.contains(where: { $0.id == tabID }) else { return }
        autoSaveTabIfLeavingOnFocusChange(from: focusedTabID, to: tabID)
        isSplitEditorActive = true
        secondaryTabID = tabID
        focusedEditorPane = .secondary
        if let tab = openTabs.first(where: { $0.id == tabID }) {
            connectTabToLSP(tab)
        }
        syncFindStateAfterTabOrFocusChange()
        refreshActiveDocumentSymbols()
        handlers(for: .secondary)?.focusEditor?()
        persistCurrentProjectSession()
    }

    func focusPane(_ pane: EditorPane) {
        guard isSplitEditorActive || pane == .primary else { return }
        if focusedEditorPane != pane {
            let leavingTabID = focusedTabID
            let enteringTabID: UUID? = (pane == .secondary && isSplitEditorActive) ? (secondaryTabID ?? activeTabID) : activeTabID
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: enteringTabID)
            focusedEditorPane = pane
            syncFindStateAfterTabOrFocusChange()
            if let tab = focusedTab {
                if let state = tabViewStates[tab.id] {
                    editorStatus.cursorLine = state.cursorLine
                    editorStatus.cursorColumn = state.cursorColumn
                } else {
                    editorStatus.cursorLine = 1
                    editorStatus.cursorColumn = 1
                }
                refreshTasksForCurrentContext()
            }
            refreshActiveDocumentSymbols()
        }
        trackFocusedFile()
        handlers(for: pane)?.focusEditor?()
    }

    // MARK: - Session Persistence

    func persistCurrentProjectSession() {
        trackFocusedFile()
        guard hasWorkspaceOpen else { return }
        var records: [PersistedTabRecord] = openTabs.compactMap { tab in
            guard tab.virtualKey == nil, let url = tab.url else { return nil }
            let state = tabViewStates[tab.id]
            return PersistedTabRecord(
                path: url.standardized.path,
                cursorLine: state?.cursorLine ?? 1,
                cursorColumn: state?.cursorColumn ?? 1,
                scrollOffsetY: state?.scrollOffsetY.map(Double.init),
                pinned: tab.isPinned ? true : nil
            )
        }
        let visiblePaths = Set(records.map(\.path))
        for item in pendingRestore where !visiblePaths.contains(item.record.path) {
            records.insert(item.record, at: min(item.index, records.count))
        }
        let expandedPaths = Array(Self.collectExpandedPaths(from: rootItems)).sorted()
        let pendingPrimary = pendingRestore.first { $0.pane == .primary }?.record.path
        let pendingSecondary = pendingRestore.first { $0.pane == .secondary }?.record.path
        let session = PersistedProjectSession(
            projectPath: rootURL.standardized.path,
            openTabs: records,
            activeFilePath: activeTab?.url?.standardized.path ?? pendingPrimary,
            secondaryFilePath: secondaryTab?.url?.standardized.path ?? pendingSecondary,
            isSplitEditorActive: isSplitEditorActive || pendingSecondary != nil,
            isSidebarVisible: isSidebarVisible,
            isTerminalVisible: isTerminalVisible,
            sidebarModeRaw: sidebarMode.rawValue,
            bottomPanelTabRaw: bottomPanelTab.rawValue,
            updatedAt: Date().timeIntervalSince1970,
            sidebarWidth: onQuerySidebarWidth?(),
            bottomPanelHeight: onQueryBottomPanelHeight?(),
            expandedFolderPaths: expandedPaths,
            lastRunTaskID: taskRunner.defaultRunTaskID ?? taskRunner.lastRunTask?.id,
            lastTestTaskID: taskRunner.defaultTestTaskID,
            terminalLayout: onExportTerminalLayout?(),
            toolPanelDockRaw: toolPanelDockPosition.rawValue,
            toolPanelSideWidth: onQueryToolPanelSideWidth?(),
            isTerminalHostedInEditor: isTerminalHostedInEditor
        )
        SessionPersistence.saveSession(session, userDefaults: userDefaults)
    }

    var openTasks: [URL: Task<Void, Never>] = [:]
    var previewOpenURLs: Set<URL> = []
    var lastOpenRequest: URL?

    private func cancelPendingOpens() {
        for task in openTasks.values { task.cancel() }
        openTasks.removeAll()
        previewOpenURLs.removeAll()
        lastOpenRequest = nil
    }

    static func shouldLoadInBackground(_ url: URL) -> Bool {
        (FileDiskSnapshot.capture(at: url.resolvingSymlinksInPath())?.fileSize ?? 0) >= 1_048_576
    }

    private(set) var restoreTask: Task<Void, Never>?
    private var pendingRestore: [PendingTabRestore] = []

    func applySavedLayout(_ persisted: PersistedProjectSession) {
        if let sw = persisted.sidebarWidth, sw >= 160 && sw <= 600 {
            onApplySidebarWidth?(sw)
        }
        if let bh = persisted.bottomPanelHeight, bh >= 100 && bh <= 700 {
            onApplyBottomPanelHeight?(bh)
        }
        if let sideW = persisted.toolPanelSideWidth, sideW >= 200 && sideW <= 760 {
            onApplyToolPanelSideWidth?(sideW)
        }
        if let dockRaw = persisted.toolPanelDockRaw,
           let dock = ToolPanelDockPosition(rawValue: dockRaw) {
            toolPanelDockPosition = dock
            onApplyToolPanelDock?(ThemeManager.shared.windowLayoutStyle == .compact ? dock : .bottom)
        }
        if persisted.isTerminalHostedInEditor == true,
           ThemeManager.shared.windowLayoutStyle == .compact {
            moveTerminalToEditorTab()
        }
        if let termLayout = persisted.terminalLayout { onRestoreTerminalLayout?(termLayout) }
    }

    private nonisolated static func readRestorePayload(_ item: PendingTabRestore) -> RestoredDocument? {
        let url = URL(fileURLWithPath: item.record.path).standardized
        return try? readDocument(url, pinned: item.record.pinned == true)
    }

    nonisolated static func readDocument(_ url: URL, pinned: Bool = false) throws -> RestoredDocument? {
        let target = url.resolvingSymlinksInPath()
        guard isWithinEditableFileSizeLimit(target), let before = FileDiskSnapshot.capture(at: target) else {
            throw CocoaError(.fileReadUnknown)
        }
        let data = try Data(contentsOf: target)
        guard data.count <= maxEditableFileSizeBytes, before == FileDiskSnapshot.capture(at: target) else {
            throw CocoaError(.fileReadUnknown)
        }
        guard let decoded = decodeTextFileWithEncoding(data) else { return nil }
        return RestoredDocument(url: url, text: decoded.text, encoding: decoded.encoding,
                                snapshot: before, hash: sha256Digest(of: data),
                                hadUTF8BOM: data.starts(with: SafeTextFileIO.utf8BOM),
                                reduced: data.count > largeFileModeThresholdBytes || DocumentPolicy.requiresReducedMode(decoded.text),
                                pinned: pinned)
    }

    func restoredTab(_ payload: RestoredDocument) -> EditorTab {
        var tab = EditorTab(id: UUID(), url: payload.url, title: payload.url.lastPathComponent,
                            content: payload.text, savedContent: payload.text,
                            language: CodeLanguage.detect(from: payload.url, content: payload.text),
                            encoding: payload.encoding, lineEnding: .lineFeed, indentStyle: .spaces(4),
                            savedDiskSnapshot: payload.snapshot, savedDiskContentHash: payload.hash,
                            isLargeFileMode: payload.reduced)
        configureEditor(&tab)
        tab.hadUTF8BOM = payload.hadUTF8BOM
        tab.isPinned = payload.pinned
        return tab
    }

    private func resumePendingRestore() {
        guard !pendingRestore.isEmpty else { return }
        let root = rootURL
        let queue = pendingRestore.sorted { $0.pane != nil && $1.pane == nil }
        restoreTask = Task { [weak self] in
            for item in queue {
                guard !Task.isCancelled else { return }
                let payload = await Task.detached(priority: .utility) { Self.readRestorePayload(item) }.value
                guard !Task.isCancelled, let self, self.rootURL == root, !self.isTornDown else { return }
                self.pendingRestore.removeAll { $0.index == item.index }
                guard let payload, FileDiskSnapshot.capture(at: payload.url.resolvingSymlinksInPath()) == payload.snapshot,
                      !self.openTabs.contains(where: { $0.url == payload.url && $0.virtualKey == nil }) else { continue }
                var tab = self.restoredTab(payload)
                tab.pendingJumpLine = item.record.cursorLine > 1 || item.record.cursorColumn > 1 ? max(1, item.record.cursorLine) : nil
                tab.pendingJumpColumn = max(1, item.record.cursorColumn)
                self.tabViewStates[tab.id] = item.viewState
                let index = tab.isPinned ? min(item.index, self.pinnedCount)
                    : max(self.pinnedCount, min(item.index, self.openTabs.count))
                self.openTabs.insert(tab, at: index)
                if item.pane == .secondary, self.secondaryTabID == nil {
                    self.secondaryTabID = tab.id
                    self.isSplitEditorActive = true
                    self.connectTabToLSP(tab)
                }
                if self.activeTabID == nil, !self.pendingRestore.contains(where: { $0.pane == .primary }) {
                    self.selectTab(id: tab.id, in: .primary)
                }
            }
            guard !Task.isCancelled, let self, self.rootURL == root, !self.isTornDown else { return }
            if self.activeTabID == nil, let tab = self.openTabs.first { self.selectTab(id: tab.id, in: .primary) }
            if self.openTabs.isEmpty && self.openTasks.isEmpty { self.openInitialFiles() }
        }
    }

    @discardableResult
    func restorePersistedSessionIfAvailable(for projectURL: URL) -> Bool {
        guard let persisted = SessionPersistence.loadSession(for: projectURL, userDefaults: userDefaults) else {
            return false
        }

        if let mode = SidebarMode(rawValue: persisted.sidebarModeRaw) {
            sidebarMode = mode
        }
        if let bTab = BottomPanelTab(rawValue: persisted.bottomPanelTabRaw) {
            bottomPanelTab = bTab
        }
        isSidebarVisible = persisted.isSidebarVisible
        isTerminalVisible = persisted.isTerminalVisible
        applySavedLayout(persisted)
        if let expanded = persisted.expandedFolderPaths, !expanded.isEmpty {
            Self.restoreExpandedPaths(Set(expanded), in: rootItems)
        }
        if let lastRun = persisted.lastRunTaskID {
            taskRunner.defaultRunTaskID = lastRun
            taskRunner.selectedTaskID = lastRun
        }
        if let lastTest = persisted.lastTestTaskID {
            taskRunner.defaultTestTaskID = lastTest
        }
        restoreTask?.cancel()
        pendingRestore = []
        var restoredTabs: [EditorTab] = []
        var restoredViewStates: [UUID: TabViewState] = [:]
        var seenPaths = Set<String>()
        for (index, rec) in persisted.openTabs.enumerated() {
            guard seenPaths.insert(rec.path).inserted else { continue }
            var item = PendingTabRestore(index: index, record: rec)
            if rec.path == persisted.activeFilePath { item.pane = .primary }
            else if persisted.isSplitEditorActive && rec.path == persisted.secondaryFilePath { item.pane = .secondary }
            if (isProductionDefaults && item.pane == nil) || Self.shouldLoadInBackground(URL(fileURLWithPath: rec.path)) {
                pendingRestore.append(item)
                continue
            }
            guard let payload = Self.readRestorePayload(item) else { continue }
            var tab = restoredTab(payload)
            tab.pendingJumpLine = item.record.cursorLine > 1 ? item.record.cursorLine : nil
            tab.pendingJumpColumn = item.record.cursorColumn > 1 ? item.record.cursorColumn : nil
            restoredTabs.append(tab)
            restoredViewStates[tab.id] = item.viewState
        }
        resumePendingRestore()
        guard !restoredTabs.isEmpty || !pendingRestore.isEmpty else { return false }

        openTabs = restoredTabs
        tabViewStates = restoredViewStates

        if let activePath = persisted.activeFilePath,
           let matched = restoredTabs.first(where: { $0.url?.standardized.path == activePath }) {
            activeTabID = matched.id
        } else {
            activeTabID = pendingRestore.contains { $0.pane == .primary } ? nil : restoredTabs.first?.id
        }

        if persisted.isSplitEditorActive,
           let secPath = persisted.secondaryFilePath,
           let matchedSec = restoredTabs.first(where: { $0.url?.standardized.path == secPath }) {
            isSplitEditorActive = true
            secondaryTabID = matchedSec.id
        } else {
            isSplitEditorActive = false
            secondaryTabID = nil
        }

        focusedEditorPane = .primary
        connectActiveTabToLSP()
        refreshTasksForCurrentContext()
        refreshActiveDocumentSymbols()
        return true
    }

    // MARK: - Project & Folder Switching

    func openFilesPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { openExternalURLs(panel.urls) }
    }

    func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n("dialog.openFolder.prompt")
        panel.message = L10n("dialog.openFolder.message")
        if panel.runModal() == .OK, let url = panel.url {
            switchProject(to: url)
        }
    }

    func addFolderToWindowPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n("dialog.addFolder.prompt")
        panel.message = L10n("dialog.addFolder.message")
        if panel.runModal() == .OK, let url = panel.url {
            let normalized = url.standardized
            if !windowProjects.contains(where: { $0.standardized.path == normalized.path }) {
                windowProjects.append(normalized)
            }
            recordRecentProject(normalized)
            switchProject(to: normalized)
        }
    }

    nonisolated static func isWithinEditableFileSizeLimit(_ url: URL) -> Bool {
        let target = url.resolvingSymlinksInPath()
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return false }
        return size <= maxEditableFileSizeBytes
    }

    func promptUnsavedDecision(title: String, message: String) -> UnsavedPromptDecision {
        if let handler = unsavedChangesPromptHandler {
            return handler(title, message)
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L10n("common.save"))
        alert.addButton(withTitle: L10n("common.dontSave"))
        alert.addButton(withTitle: L10n("common.cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .dontSave
        default: return .cancel
        }
    }

    func switchProject(to url: URL) {
        let target = url.standardized
        guard Self.isExistingDirectory(target) else {
            statusMessage = L10n("status.folderNotFoundFormat", target.lastPathComponent)
            return
        }

        let wasOpen = hasWorkspaceOpen
        let previousRoot = rootURL
        let currentKey = previousRoot.standardized.path
        if !wasOpen || currentKey != target.path {
            if ThemeManager.shared.autoSaveMode == .onFocusChange {
                autoSaveAllDirtyTabs()
            }
            // V-P0-03: Guard dirty buffers opened in empty/single-file mode before switching to a folder.
            if !wasOpen && openTabs.contains(where: \.isDirty) {
                let dirtyTabs = openTabs.filter(\.isDirty)
                let title = dirtyTabs.count == 1
                    ? L10n("alert.saveChanges.titleFormat", dirtyTabs[0].title)
                    : L10n("alert.unsavedFiles.titleFormat", dirtyTabs.count)
                let decision = promptUnsavedDecision(title: title, message: L10n("alert.saveChanges.message"))
                switch decision {
                case .save:
                    for tab in dirtyTabs {
                        if !saveTab(id: tab.id) {
                            return
                        }
                    }
                case .dontSave:
                    for tab in dirtyTabs { recovery.clear(tab.id) }
                case .cancel:
                    return
                }
            }

            if isTerminalHostedInEditor || terminalEditorTabID != nil {
                moveTerminalBackToPanel(showPanel: false)
            }
            if wasOpen {
                saveProjectSessionSnapshot(forKey: currentKey)
                persistCurrentProjectSession()
            }
            if isProductionDefaults {
                for tab in openTabs {
                    if let tabURL = tab.url {
                        LSPManager.shared.notifyDocumentClosed(
                            url: tabURL,
                            language: tab.language,
                            workspaceRoot: previousRoot,
                            ownerID: tab.id
                        )
                    }
                }
                if wasOpen {
                    LSPManager.shared.unregisterWorkspaceOwner(previousRoot, ownerID: workspaceID)
                }
            }
            diagnosticsByFile.removeAll()
            latestDiagnosticSessionByFile.removeAll()
            referenceResults.removeAll()
            referenceTargetTitle = ""
            referenceResultSource = .lsp
            activeDocumentSymbols = []
            currentBreadcrumbSymbol = nil
            navigationHistory.clear()
            taskRunner.resetProject()
            cancelAllAutoSaves()

            cancelPendingOpens()
            searchState.replaceTask?.cancel()
            restoreTask?.cancel()
            pendingRestore.removeAll()
            cancelModeChecks()
            symbolsTask?.cancel()
            symbolsEditDebounceTask?.cancel()
            symbolRequestGeneration &+= 1
            // Cancel stale search & index work immediately before changing rootURL.
            searchTask?.cancel()
            searchTask = nil
            searchGeneration &+= 1
            searchQuery = ""
            searchResults = []
            searchState.isSearching = false
            searchState.searchRegexError = nil
            searchState.isResultTruncated = false
            searchState.lastCompletedSearch = nil
            searchState.status = .idle
            searchState.searchScope = .workspace
            searchState.selectedMatchID = nil
            searchState.lastReplaceReport = nil
            searchState.activeReplacePlan = nil
            searchState.isReplacePreviewVisible = false
            pendingRefactorPlan = nil
            historyTab = nil
            fileIndexTask?.cancel()
            fileIndexTask = nil
            allWorkspaceFiles = []
            findState.invalidateMatches()

            // Reset Git state and isolate commit draft before changing rootURL so no stale repoTopLevel can leak.
            resetGitState(for: target, savingDraftFor: wasOpen ? previousRoot : nil)

            // Invalidate old file watcher callbacks before switching rootURL.
            fileWatcher?.stop()
            fileWatcher = nil
            fileWatcherGeneration &+= 1

            explorerSelection = []
            explorerInlineEdit = nil
            explorerPendingPermanentDelete = nil
            dismissTrashUndoNotice()
            cutChangeCount = nil
            tabHistory.removeAll()
            cyclingTabs.removeAll()
            tabSwitcher = nil
            previewTabIDByPane.removeAll()
            configCache = EditorConfigCache()
            projectSettingsCache.invalidate()
            rootURL = target
            hasWorkspaceOpen = true
            reloadFileTags(resetFilter: true)
            reloadBookmarks()
            aiChatStore.switchProject(to: target.path)
            if isProductionDefaults {
                LSPManager.shared.registerWorkspaceOwner(target, ownerID: workspaceID)
            }
            if let snapshot = projectSessions[target.path] {
                openTabs = snapshot.openTabs
                activeTabID = snapshot.activeTabID
                secondaryTabID = snapshot.secondaryTabID
                isSplitEditorActive = snapshot.isSplitEditorActive
                focusedEditorPane = .primary
                tabViewStates = snapshot.tabViewStates
                pendingRestore = snapshot.pendingRestore
                let restoredVirtualKeys = Set(snapshot.openTabs.compactMap(\.virtualKey))
                gitWorkflow.diffSessionsByKey = snapshot.diffSessionsByKey.filter { restoredVirtualKeys.contains($0.key) }
                searchState.pinnedSessionsByKey = snapshot.pinnedSearchSessionsByKey.filter { restoredVirtualKeys.contains($0.key) }
                resumePendingRestore()
                if let layout = SessionPersistence.loadSession(for: target, userDefaults: userDefaults) {
                    applySavedLayout(layout)
                }
                recheckOpenTabsDiskState()
                refreshEditingRules()
            } else {
                openTabs.removeAll()
                activeTabID = nil
                secondaryTabID = nil
                isSplitEditorActive = false
                focusedEditorPane = .primary
                tabViewStates.removeAll()
                _ = restorePersistedSessionIfAvailable(for: target)
            }
        }

        loadSearchHistoryForCurrentProject()
        if !windowProjects.contains(where: { $0.standardized.path == target.path }) {
            windowProjects.append(target)
        }
        recordRecentProject(target)

        reloadWorkspace(resetExpansion: true)
        startFileWatcher(for: target)

        if openTabs.isEmpty && pendingRestore.isEmpty {
            openInitialFiles()
        } else {
            connectActiveTabToLSP()
            refreshActiveDocumentSymbols()
        }
        syncFindStateAfterTabOrFocusChange()
        refreshTasksForCurrentContext()
        statusMessage = L10n("status.switchedToFormat", target.lastPathComponent)
        dismissOverlay()
    }

    private func saveProjectSessionSnapshot(forKey key: String) {
        let activeVirtualKeys = Set(openTabs.filter { !$0.isTerminalToolTab }.compactMap(\.virtualKey))
        let preservedDiffSessions = gitWorkflow.diffSessionsByKey.filter { activeVirtualKeys.contains($0.key) }
        let preservedPinnedSearch = searchState.pinnedSessionsByKey.filter { activeVirtualKeys.contains($0.key) }
        projectSessions[key] = ProjectSessionSnapshot(
            openTabs: openTabs.filter { !$0.isTerminalToolTab },
            activeTabID: activeTabID,
            secondaryTabID: secondaryTabID,
            isSplitEditorActive: isSplitEditorActive,
            tabViewStates: tabViewStates,
            pendingRestore: pendingRestore,
            diffSessionsByKey: preservedDiffSessions,
            pinnedSearchSessionsByKey: preservedPinnedSearch
        )
        projectSessionOrder.removeAll { $0 == key }
        projectSessionOrder.append(key)

        // Evict oldest clean snapshots beyond LRU limit so RAM does not grow unboundedly.
        while projectSessionOrder.count > Self.maxCachedProjectSessions {
            if let evictIndex = projectSessionOrder.firstIndex(where: { candidate in
                candidate != key && !(projectSessions[candidate]?.openTabs.contains(where: \.isDirty) ?? false)
            }) {
                let evictedKey = projectSessionOrder.remove(at: evictIndex)
                if let evicted = projectSessions.removeValue(forKey: evictedKey) {
                    captureClosingHistory(evicted.openTabs)
                    closedFiles[evictedKey] = nil
                    for tab in evicted.openTabs { markdownPreviewSources[tab.id] = nil }
                }
            } else {
                break
            }
        }
    }

    private func loadRecentProjects(currentURL: URL?) {
        var merged: [URL] = []
        var seenPaths = Set<String>()

        func appendIfValidDir(_ url: URL) {
            let std = url.standardized
            guard !seenPaths.contains(std.path), Self.isExistingDirectory(std) else { return }
            seenPaths.insert(std.path)
            merged.append(std)
        }

        if let currentURL {
            appendIfValidDir(currentURL)
        }

        let savedPaths = userDefaults.stringArray(forKey: Self.recentProjectsDefaultsKey) ?? []
        for path in savedPaths {
            appendIfValidDir(URL(fileURLWithPath: path))
        }

        recentProjects = merged
        persistRecentProjects()
    }

    func recordRecentProject(_ url: URL) {
        let std = url.standardized
        recentProjects.removeAll { $0.standardized.path == std.path }
        recentProjects.insert(std, at: 0)
        if recentProjects.count > 40 {
            recentProjects = Array(recentProjects.prefix(40))
        }
        persistRecentProjects()
    }

    private func persistRecentProjects() {
        let paths = recentProjects.map { $0.standardized.path }
        userDefaults.set(paths, forKey: Self.recentProjectsDefaultsKey)
    }

    func reloadWorkspace(
        ensuringExpanded additionalExpandedURLs: [URL] = [],
        replacingExpandedPrefix: (old: URL, new: URL)? = nil,
        resetExpansion: Bool = false,
        refreshGit: Bool = true
    ) {
        var expandedPaths: Set<String> = resetExpansion ? [] : Self.collectExpandedPaths(from: rootItems)

        if let remap = replacingExpandedPrefix {
            let oldPath = remap.old.standardized.path
            let newPath = remap.new.standardized.path
            var remapped = Set<String>()
            for path in expandedPaths {
                if path == oldPath {
                    remapped.insert(newPath)
                } else if path.hasPrefix(oldPath + "/") {
                    remapped.insert(newPath + String(path.dropFirst(oldPath.count)))
                } else {
                    remapped.insert(path)
                }
            }
            expandedPaths = remapped
        }

        let rootPath = rootURL.standardized.path
        for url in additionalExpandedURLs {
            var current = url.standardized
            while current.path.count >= rootPath.count {
                expandedPaths.insert(current.path)
                if current.path == rootPath { break }
                let parent = current.deletingLastPathComponent().standardized
                if parent.path == current.path { break }
                current = parent
            }
        }

        let rootItem = FileItem(url: rootURL, isDirectory: true, filter: effectiveExplorerFilter)
        rootItem.loadChildrenIfNeeded()
        let newItems = rootItem.children ?? []

        if !hasLoadedWorkspaceTree || resetExpansion {
            hasLoadedWorkspaceTree = true
            for item in newItems where item.name == "Sources" && item.isDirectory {
                expandedPaths.insert(item.url.standardized.path)
            }
        }

        Self.restoreExpandedPaths(expandedPaths, in: newItems)
        rootItems = newItems

        if refreshGit {
            refreshGitMetadata()
        }
        rebuildFileIndex()
        refreshTasksForCurrentContext()
    }

    private static func collectExpandedPaths(from items: [FileItem]) -> Set<String> {
        var result = Set<String>()
        for item in items where item.isDirectory && item.isExpanded {
            result.insert(item.url.standardized.path)
            if let children = item.children {
                result.formUnion(collectExpandedPaths(from: children))
            }
        }
        return result
    }

    private static func restoreExpandedPaths(_ paths: Set<String>, in items: [FileItem]) {
        for item in items where item.isDirectory {
            if paths.contains(item.url.standardized.path) {
                item.isExpanded = true
                item.loadChildrenIfNeeded()
                if let children = item.children {
                    restoreExpandedPaths(paths, in: children)
                }
            }
        }
    }

    private func openInitialFiles() {
        let candidates = [
            rootURL.appendingPathComponent("README.md"),
            rootURL.appendingPathComponent("Package.swift"),
            rootURL.appendingPathComponent("Cargo.toml"),
            rootURL.appendingPathComponent("package.json")
        ]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            openFile(url: candidate, recordHistory: false)
            return
        }
    }

    func rebuildFileIndex() {
        fileIndexTask?.cancel()
        let root = rootURL
        let filter = effectiveExplorerFilter
        fileIndexTask = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            let indexed = Self.scanAllFiles(under: root, limit: 8000, filter: filter)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, self.rootURL == root else { return }
                self.allWorkspaceFiles = indexed
            }
        }
    }

    nonisolated static func scanAllFiles(under root: URL, limit: Int, filter: ExplorerFilter = .init()) -> [URL] {
        // 1. Fastest path: ripgrep `--files` (respects .gitignore & skips ignored dirs natively in C/Rust)
        if let rgPath = LSPManager.findExecutableInCommonPaths("rg") {
            let rgRes = ProcessRunner.run(
                executablePath: rgPath,
                arguments: [
                    "--files", "--null",
                    "--hidden",
                    "--glob", "!.git",
                    "--glob", "!node_modules",
                    "--glob", "!.build",
                    "--glob", "!target",
                    "--glob", "!DerivedData",
                    "--glob", "!.DS_Store"
                ],
                currentDirectoryURL: root,
                maxStdoutBytes: 8 * 1024 * 1024,
                timeoutSeconds: 6
            )
            guard !Task.isCancelled else { return [] }
            if rgRes.exitCode == 0 && !rgRes.timedOut {
                var urls: [URL] = []
                urls.reserveCapacity(min(limit, 1024))
                for rawLine in rgRes.stdout.split(separator: "\0", omittingEmptySubsequences: true) {
                    if Task.isCancelled || urls.count >= limit { break }
                    let rel = String(rawLine)
                    if filter.allows(rel) { urls.append(root.appendingPathComponent(rel).standardized) }
                }
                if !urls.isEmpty {
                    return urls.sorted { $0.path < $1.path }
                }
            }
        }

        guard !Task.isCancelled else { return [] }
        // 2. Second fast path: `git ls-files -co --exclude-standard -z` inside a Git repo (handles non-ASCII paths).
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            let gitRes = GitService.runGit(
                ["--no-optional-locks", "ls-files", "-co", "--exclude-standard", "-z"],
                in: root,
                maxStdoutBytes: 8 * 1024 * 1024,
                timeoutSeconds: 6
            )
            if gitRes.exitCode == 0 && !gitRes.timedOut {
                let fm = FileManager.default
                var urls: [URL] = []
                urls.reserveCapacity(min(limit, 1024))
                for rawEntry in gitRes.stdout.split(separator: "\0", omittingEmptySubsequences: true) {
                    if Task.isCancelled || urls.count >= limit { break }
                    let rel = String(rawEntry)
                    let url = root.appendingPathComponent(rel).standardized
                    if filter.allows(rel), fm.fileExists(atPath: url.path) {
                        urls.append(url)
                    }
                }
                if !urls.isEmpty {
                    return urls.sorted { $0.path < $1.path }
                }
            }
        }

        // 3. Fallback: FileManager.enumerator checking isRegularFile (skipping FIFOs/sockets)
        var results: [URL] = []
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else {
            return []
        }

        for case let fileURL as URL in enumerator {
            if Task.isCancelled || results.count >= limit { break }
            let name = fileURL.lastPathComponent
            if FileItem.ignoredNames.contains(name) || !filter.allows(String(fileURL.path.dropFirst(root.path.count + 1))) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                results.append(fileURL)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    // MARK: - Sidebar & Tab Lifecycle

    func toggleDockPanel(_ mode: SidebarMode) {
        if let onSelectSidebarModeAction {
            onSelectSidebarModeAction(mode)
        } else {
            if isSidebarVisible && sidebarMode == mode {
                isSidebarVisible = false
            } else {
                sidebarMode = mode
                isSidebarVisible = true
                if mode == .git {
                    refreshGitMetadata()
                }
            }
        }
        if mode == .search && isSidebarVisible {
            searchFocusNonce &+= 1
        }
    }

    func reloadUnmodifiedOpenTabs() {
        recheckOpenTabsDiskState(onlyPaths: nil, dirtyOnly: false)
    }

    func connectActiveTabToLSP() {
        if let tab = activeTab {
            connectTabToLSP(tab)
        }
        if isSplitEditorActive, let sec = secondaryTab, sec.id != activeTab?.id {
            connectTabToLSP(sec)
        }
    }

    private func cancelModeChecks() {
        for task in modeChecks.values { task.cancel() }
        modeChecks.removeAll()
    }

    private func scheduleModeCheck(_ tab: EditorTab) {
        let id = tab.id, version = tab.contentVersion, text = tab.content
        modeChecks.removeValue(forKey: id)?.cancel()
        let bytes = text.utf8.count
        if bytes < DocumentPolicy.longLine || bytes > DocumentPolicy.byteLimit {
            if tab.isLargeFileMode != (bytes > DocumentPolicy.byteLimit) {
                setReducedMode(bytes > DocumentPolicy.byteLimit, id: id, version: version)
            }
            return
        }
        modeChecks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let reduced = await Task.detached(priority: .utility) {
                DocumentPolicy.requiresReducedMode(text)
            }.value
            guard !Task.isCancelled else { return }
            self?.modeChecks[id] = nil
            self?.setReducedMode(reduced, id: id, version: version)
        }
    }

    func cancelModeCheck(for id: UUID) {
        modeChecks.removeValue(forKey: id)?.cancel()
    }

    private func setReducedMode(_ reduced: Bool, id: UUID, version: UInt64) {
        guard let i = openTabs.firstIndex(where: { $0.id == id }),
              openTabs[i].contentVersion == version, openTabs[i].isLargeFileMode != reduced else { return }
        openTabs[i].isLargeFileMode = reduced
        let tab = openTabs[i]
        if isProductionDefaults, let url = tab.url {
            if reduced {
                LSPManager.shared.notifyDocumentClosed(url: url, language: tab.language, workspaceRoot: rootURL, ownerID: id)
            } else { connectTabToLSP(tab) }
        }
        if focusedTabID == id { refreshActiveDocumentSymbols() }
    }

    func connectTabToLSP(_ tab: EditorTab) {
        guard isProductionDefaults, !tab.isLargeFileMode, let url = tab.url else { return }
        let root = rootURL
        let lang = tab.language
        let tabID = tab.id
        Task { [weak self] in
            guard let self, !self.isTornDown, self.rootURL == root,
                  let live = self.openTabs.first(where: { $0.id == tabID }),
                  live.url == url, live.language == lang, !live.isLargeFileMode else { return }
            let content = live.content
            await LSPManager.shared.ensureSessionAndOpenDocument(
                url: url,
                language: lang,
                content: content,
                workspaceRoot: root,
                ownerID: tabID
            )
        }
    }

    @discardableResult
    func closeTab(id: UUID) -> TabCloseResult {
        guard let index = openTabs.firstIndex(where: { $0.id == id }) else { return .notFound }
        let tab = openTabs[index]
        if tab.isTerminalToolTab {
            // Closing the terminal editor tab relocates it back to the panel without killing the shell.
            moveTerminalBackToPanel(showPanel: true)
            return .closed
        }
        if tab.isDirty {
            let decision = promptUnsavedDecision(
                title: L10n("alert.saveChanges.titleFormat", tab.title),
                message: L10n("alert.saveChanges.message")
            )
            switch decision {
            case .save:
                if !saveTab(id: tab.id) { return .saveFailed }
            case .dontSave:
                break
            case .cancel:
                return .cancelled
            }
        }

        // Re-locate index in case saving or prompting altered openTabs.
        guard let currentIndex = openTabs.firstIndex(where: { $0.id == id }) else { return .notFound }
        let closedTab = openTabs[currentIndex]
        captureClosingHistory([closedTab])
        recovery.clear(id)
        modeChecks.removeValue(forKey: id)?.cancel()
        if let key = closedTab.virtualKey {
            gitWorkflow.cancelAndInvalidateDiffLoad(forKey: key)
            gitWorkflow.diffSessionsByKey[key] = nil
            searchState.pinnedSessionsByKey[key] = nil
        } else {
            markExternalConflictDiffStaleIfNeeded(forTabID: closedTab.id, reason: L10n("editor.externalConflict.staleTabClosed"))
        }
        rememberClosed(closedTab, at: currentIndex)

        if let tabURL = closedTab.url, isProductionDefaults {
            LSPManager.shared.notifyDocumentClosed(
                url: tabURL,
                language: closedTab.language,
                workspaceRoot: rootURL,
                ownerID: closedTab.id
            )
        }
        tabViewStates.removeValue(forKey: id)
        markdownPreviewSources.removeValue(forKey: id)
        cancelAutoSave(for: id)
        openTabs.remove(at: currentIndex)
        onTabClosed?(id)

        if activeTabID == id {
            if openTabs.isEmpty {
                activeTabID = nil
            } else {
                let nextIdx = min(currentIndex, openTabs.count - 1)
                activeTabID = openTabs[nextIdx].id
            }
        }
        if secondaryTabID == id {
            if let fallback = openTabs.first(where: { $0.id != activeTabID }) ?? openTabs.first {
                secondaryTabID = fallback.id
            } else {
                secondaryTabID = nil
                isSplitEditorActive = false
                focusedEditorPane = .primary
            }
        }
        if openTabs.isEmpty {
            isSplitEditorActive = false
            focusedEditorPane = .primary
        } else if isSplitEditorActive && openTabs.count <= 1 {
            isSplitEditorActive = false
            secondaryTabID = nil
            focusedEditorPane = .primary
        } else if isSplitEditorActive && activeTabID == secondaryTabID,
                  let other = openTabs.first(where: { $0.id != activeTabID }) {
            secondaryTabID = other.id
        }
        if let newFocused = focusedTab {
            connectTabToLSP(newFocused)
        }
        syncFindStateAfterTabOrFocusChange()
        refreshTasksForCurrentContext()
        refreshActiveDocumentSymbols()
        persistCurrentProjectSession()
        return .closed
    }

    @discardableResult
    func closeOtherTabs(keeping id: UUID) -> TabCloseResult {
        closeMatchingTabs { $0.id != id }
    }

    @discardableResult
    func closeTabsToRight(of id: UUID) -> TabCloseResult {
        closeTabs(onLeft: false, of: id)
    }

    func selectTab(id: UUID, in pane: EditorPane? = nil, autoSaveLeaving: Bool = true) {
        let targetPane = pane ?? (isSplitEditorActive ? focusedEditorPane : .primary)
        let leavingTabID = focusedTabID
        if autoSaveLeaving { autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: id) }
        if targetPane == .secondary && isSplitEditorActive {
            if secondaryTabID != id {
                recordCurrentNavigationLocation()
            }
            secondaryTabID = id
            focusedEditorPane = .secondary
        } else {
            if activeTabID != id {
                recordCurrentNavigationLocation()
            }
            activeTabID = id
            focusedEditorPane = .primary
        }

        if let state = tabViewStates[id] {
            editorStatus.cursorLine = state.cursorLine
            editorStatus.cursorColumn = state.cursorColumn
        } else {
            editorStatus.cursorLine = 1
            editorStatus.cursorColumn = 1
        }
        refreshTasksForCurrentContext()
        if let tab = focusedTab {
            connectTabToLSP(tab)
        }
        refreshActiveDocumentSymbols()
        syncFindStateAfterTabOrFocusChange()
        handlers(for: targetPane)?.focusEditor?()
        persistCurrentProjectSession()
    }

    func selectTabAtIndex(_ zeroBasedIndex: Int) {
        guard openTabs.indices.contains(zeroBasedIndex) else { return }
        selectTab(id: openTabs[zeroBasedIndex].id)
    }

    func selectAdjacentTab(delta: Int) {
        guard openTabs.count > 1, let currentID = focusedTabID,
              let idx = openTabs.firstIndex(where: { $0.id == currentID }) else { return }
        let nextIdx = (idx + delta + openTabs.count) % openTabs.count
        selectTab(id: openTabs[nextIdx].id)
    }

    func closeActiveTab() {
        if let targetID = focusedTabID {
            closeTab(id: targetID)
        }
    }

    func clearPendingJump(for tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        if openTabs[idx].pendingJumpLine != nil
            || openTabs[idx].pendingJumpColumn != nil
            || openTabs[idx].pendingJumpLength != nil {
            openTabs[idx].pendingJumpLine = nil
            openTabs[idx].pendingJumpColumn = nil
            openTabs[idx].pendingJumpLength = nil
        }
    }

    func scrollOffsetY(for tabID: UUID) -> CGFloat? {
        tabViewStates[tabID]?.scrollOffsetY
    }

    func selectedRange(for tabID: UUID) -> NSRange {
        tabViewStates[tabID]?.selectedRange ?? NSRange(location: 0, length: 0)
    }

    func updateActiveTabContent(_ newContent: String) {
        guard let targetID = focusedTabID else { return }
        updateTabContent(tabID: targetID, newContent: newContent, sourcePane: focusedEditorPane)
    }

    /// Mutates buffer text in place via `TextBufferBox` so typing only publishes `@Published openTabs`
    /// when `isDirty` actually flips (0 SwiftUI full-window redraws per subsequent keystroke).
    func updateTabContent(
        tabID: UUID,
        newContent: String,
        sourcePane: EditorPane,
        incrementalChange: LSPContentChangeEvent? = nil
    ) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }

        var tab = openTabs[idx]
        guard !DocumentPolicy.identical(tab.content, newContent) else { return }
        let previousVersion = tab.contentVersion
        let changed = tab.updateBufferContent(newContent, deferModeCheck: true, history: fileHistory)
        guard previousVersion != tab.contentVersion else { return }
        var promoted = false
        if tab.isPreview && tab.virtualKey == nil {
            tab.isPreview = false
            clearPreviewTabTracking(tabID: tab.id)
            promoted = true
        }
        if changed || promoted { openTabs[idx] = tab }
        else { recovery.record(tab, in: self) }
        scheduleModeCheck(tab)
        tab = openTabs[idx]

        if tab.language == .markdown && !tab.isMarkdownPreview {
            let virtualKey = EditorTab.markdownPreviewKeyPrefix + markdownSourceKey(for: tab)
            if let previewTab = openTabs.first(where: { $0.virtualKey == virtualKey }) {
                previewTab.content = newContent
                markdownContentDidChange.send(previewTab.id)
            }
        }

        // Mirror edits immediately to the sibling pane if both panes show the same file.
        if isSplitEditorActive {
            let otherPane: EditorPane = (sourcePane == .primary) ? .secondary : .primary
            let otherTabID = (otherPane == .primary) ? activeTabID : secondaryTabID
            if otherTabID == tabID {
                handlers(for: otherPane)?.syncBufferExternally?(tabID, newContent)
            }
        }

        if let url = tab.url, isProductionDefaults, !tab.isLargeFileMode {
            LSPManager.shared.recordOwnerBufferContent(url: url, ownerID: tabID, content: newContent)
            LSPManager.shared.notifyDocumentChanged(
                url: url,
                language: tab.language,
                content: newContent,
                workspaceRoot: rootURL,
                incrementalChange: incrementalChange
            )
        }
        if findState.isFindBarVisible && tabID == focusedTabID {
            recomputeFindMatches()
        }
        if tabID == focusedTabID && tab.virtualKey == nil && !tab.isLargeFileMode {
            scheduleSymbolRefreshAfterEdit(tabID: tabID, version: tab.contentVersion)
        }
        scheduleAutoSave(for: tabID)
    }

    func updateTabCursor(tabID: UUID, line: Int, column: Int, range: NSRange, pane: EditorPane, selectedLines: Int = 0) {
        var state = tabViewStates[tabID] ?? TabViewState()
        state.cursorLine = line
        state.cursorColumn = column
        state.selectedRange = range
        tabViewStates[tabID] = state

        if pane == focusedEditorPane || !isSplitEditorActive {
            if editorStatus.selectedUnits != range.length { editorStatus.selectedUnits = range.length }
            if editorStatus.selectedLines != selectedLines { editorStatus.selectedLines = selectedLines }
            if editorStatus.cursorLine != line {
                editorStatus.cursorLine = line
                updateBreadcrumbSymbol(forLine: line)
            }
            if editorStatus.cursorColumn != column {
                editorStatus.cursorColumn = column
            }
        }
    }

    func updateActiveTabCursor(line: Int, column: Int, range: NSRange) {
        guard let targetID = focusedTabID else { return }
        updateTabCursor(tabID: targetID, line: line, column: column, range: range, pane: focusedEditorPane)
    }

    func updateTabScroll(tabID: UUID, y: CGFloat) {
        var state = tabViewStates[tabID] ?? TabViewState()
        state.scrollOffsetY = y
        tabViewStates[tabID] = state
    }

    func updateRenderLatency(_ ms: Double) {
        editorStatus.lastRenderLatencyMs = ms
    }

    func relativePath(for url: URL?) -> String {
        guard let url else { return L10n("common.unsavedBuffer") }
        let rootPath = rootURL.path
        if url.path.hasPrefix(rootPath + "/") {
            return String(url.path.dropFirst(rootPath.count + 1))
        }
        return url.path
    }

    // MARK: - Diagnostics, References, Symbols & Formatting

    func diagnostics(for tab: EditorTab?) -> [LSPDiagnostic] {
        guard let url = tab?.url else { return [] }
        return diagnosticsByFile[url.standardized.path] ?? []
    }

    var diagnosticsForActiveTab: [LSPDiagnostic] {
        diagnostics(for: focusedTab)
    }

    var allDiagnosticEntries: [WorkspaceDiagnosticEntry] {
        var entries: [WorkspaceDiagnosticEntry] = []
        for (path, list) in diagnosticsByFile {
            let url = URL(fileURLWithPath: path)
            let rel = relativePath(for: url)
            for diag in list {
                entries.append(WorkspaceDiagnosticEntry(fileURL: url, relativePath: rel, diagnostic: diag))
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.diagnostic.severity.rawValue != rhs.diagnostic.severity.rawValue {
                return lhs.diagnostic.severity.rawValue < rhs.diagnostic.severity.rawValue
            }
            if lhs.relativePath != rhs.relativePath {
                return lhs.relativePath < rhs.relativePath
            }
            return lhs.diagnostic.range.start.line < rhs.diagnostic.range.start.line
        }
    }

    var totalErrorCount: Int {
        diagnosticsByFile.values.reduce(0) { acc, list in
            acc + list.filter { $0.severity == .error }.count
        }
    }

    var totalWarningCount: Int {
        diagnosticsByFile.values.reduce(0) { acc, list in
            acc + list.filter { $0.severity == .warning }.count
        }
    }

    /// Jumps to the next or previous diagnostic in the active file (or across the workspace if none in active file)
    /// and shows an inline diagnostic popover at the destination.
    @discardableResult
    func jumpToDiagnostic(next: Bool) -> WorkspaceDiagnosticEntry? {
        if let tab = focusedTab, let url = tab.url {
            let fileDiags = diagnostics(for: tab).sorted { lhs, rhs in
                if lhs.range.start.line != rhs.range.start.line {
                    return lhs.range.start.line < rhs.range.start.line
                }
                return lhs.range.start.character < rhs.range.start.character
            }
            if !fileDiags.isEmpty {
                let curLine = max(0, editorStatus.cursorLine - 1)
                let curCol = max(0, editorStatus.cursorColumn - 1)
                let target: LSPDiagnostic
                if next {
                    target = fileDiags.first {
                        $0.range.start.line > curLine
                            || ($0.range.start.line == curLine && $0.range.start.character > curCol)
                    } ?? fileDiags[0]
                } else {
                    target = fileDiags.last {
                        $0.range.start.line < curLine
                            || ($0.range.start.line == curLine && $0.range.start.character < curCol)
                    } ?? fileDiags[fileDiags.count - 1]
                }
                let entry = WorkspaceDiagnosticEntry(fileURL: url, relativePath: relativePath(for: url), diagnostic: target)
                openFile(
                    url: url,
                    atLine: target.range.start.line + 1,
                    atColumn: target.range.start.character + 1,
                    recordHistory: true
                )
                activePaneHandlers?.showDiagnosticPopover?(target)
                return entry
            }
        }

        let all = allDiagnosticEntries
        guard !all.isEmpty else {
            statusMessage = L10n("lsp.diagnostics.none")
            return nil
        }

        let currentPath = focusedTab?.url?.standardized.path
        let curLine = max(0, editorStatus.cursorLine - 1)
        let targetEntry: WorkspaceDiagnosticEntry
        if let currentPath {
            if next {
                targetEntry = all.first {
                    $0.fileURL.standardized.path > currentPath
                        || ($0.fileURL.standardized.path == currentPath && $0.diagnostic.range.start.line > curLine)
                } ?? all[0]
            } else {
                targetEntry = all.last {
                    $0.fileURL.standardized.path < currentPath
                        || ($0.fileURL.standardized.path == currentPath && $0.diagnostic.range.start.line < curLine)
                } ?? all[all.count - 1]
            }
        } else {
            targetEntry = next ? all[0] : all[all.count - 1]
        }

        openFile(
            url: targetEntry.fileURL,
            atLine: targetEntry.diagnostic.range.start.line + 1,
            atColumn: targetEntry.diagnostic.range.start.character + 1,
            recordHistory: true
        )
        let targetDiag = targetEntry.diagnostic
        DispatchQueue.main.async { [weak self] in
            self?.activePaneHandlers?.showDiagnosticPopover?(targetDiag)
        }
        return targetEntry
    }

    /// Applies an LSP `WorkspaceEdit` through full preflight validation, UTF-16 safety checks,
    /// workspace/symlink boundary checks, and safe per-file atomic execution.
    @discardableResult
    func applyWorkspaceEdit(_ edit: LSPWorkspaceEdit, description: String? = nil) -> Int {
        guard !edit.isEmpty else { return 0 }
        let title = description ?? L10n("lsp.refactor.title")
        switch preflightWorkspaceEdit(edit, title: title) {
        case .success(let plan):
            let report = executeRefactorPlan(plan)
            return report.modifiedFiles.count
        case .failure(let error):
            statusMessage = error.localizedDescription
            return 0
        }
    }

    /// Unified navigation entrypoint supporting Definition, Declaration, Type Definition,
    /// Implementation, and Peek Definition. Single result jumps directly (unless peeking);
    /// multiple results present a filterable preview picker without polluting history.
    func navigate(
        kind: LSPNavigationKind,
        isPeek: Bool,
        from tab: EditorTab,
        line: Int,
        character: Int,
        originatingPane: EditorPane
    ) {
        guard let fileURL = tab.url else { return }
        let content = tab.content
        let language = tab.language
        let root = rootURL
        let originLine = line + 1
        let originCol = character + 1
        activeNavigationOrigin = (originatingPane, originLine, originCol)

        var openBuffersByPath: [String: String] = [:]
        for openTab in openTabs {
            if let openURL = openTab.url {
                openBuffersByPath[openURL.standardized.path] = openTab.content
            }
        }
        let bufferSnapshot = openBuffersByPath

        Task { [weak self] in
            let scoped = await LSPManager.shared.requestNavigation(
                kind: kind,
                url: fileURL,
                language: language,
                content: content,
                line: line,
                character: character,
                workspaceRoot: root
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                let shouldFallbackToLocal: Bool
                var lspLocations: [LSPLocation] = []
                if let scoped {
                    switch scoped.outcome {
                    case .success(let locations) where !locations.isEmpty:
                        lspLocations = locations
                        shouldFallbackToLocal = false
                    case .failure(.cancelled):
                        return
                    case .empty, .failure, .success:
                        shouldFallbackToLocal = (kind == .definition || kind == .declaration || kind == .typeDefinition || kind == .implementation)
                    }
                } else {
                    shouldFallbackToLocal = true
                }

                if !shouldFallbackToLocal {
                    if lspLocations.count == 1 && !isPeek,
                       let first = lspLocations.first,
                       let targetURL = LSPTextUtilities.fileURL(fromURI: first.uri) {
                        self.openFile(
                            url: targetURL,
                            atLine: first.range.start.line + 1,
                            atColumn: first.range.start.character + 1,
                            recordHistory: true,
                            targetPane: originatingPane
                        )
                        return
                    }
                    let items = Self.buildNavigationPreviewItems(
                        from: lspLocations,
                        workspaceRoot: root,
                        openBuffersByPath: bufferSnapshot
                    )
                    guard !items.isEmpty else {
                        self.statusMessage = L10n("lsp.definition.notFound")
                        return
                    }
                    let titleKey: String
                    switch kind {
                    case .definition: titleKey = isPeek ? "lsp.navigation.peekDefinition" : "menu.edit.goToDefinition"
                    case .declaration: titleKey = "menu.go.declaration"
                    case .typeDefinition: titleKey = "menu.go.typeDefinition"
                    case .implementation: titleKey = "menu.go.implementation"
                    }
                    self.activeLocationPicker = MultiLocationPickerState(
                        title: L10n(titleKey),
                        kind: kind,
                        items: items,
                        originatingPane: originatingPane,
                        originatingURL: fileURL,
                        originatingLine: originLine,
                        originatingColumn: originCol,
                        isPeekMode: isPeek,
                        source: .lsp
                    )
                    return
                }

                guard let symbol = LightweightNavigationService.identifierAt(
                    line: line,
                    character: character,
                    in: content,
                    language: language
                ) else {
                    self.statusMessage = scoped == nil ? L10n("lsp.error.noServer") : L10n("lsp.definition.notFound")
                    return
                }

                Task.detached(priority: .userInitiated) {
                    let hits = LightweightNavigationService.findDefinitions(
                        symbol: symbol,
                        inFileURL: fileURL,
                        content: content,
                        cursorLine: line,
                        language: language,
                        workspaceRoot: root,
                        openBuffersByPath: bufferSnapshot
                    )
                    let fallbackLocations = hits.map { hit in
                        LSPLocation(
                            uri: LSPTextUtilities.uriString(for: hit.fileURL),
                            range: LSPRange(
                                start: LSPPosition(line: max(0, hit.line - 1), character: max(0, hit.column - 1)),
                                end: LSPPosition(line: max(0, hit.line - 1), character: max(0, hit.column - 1) + symbol.utf16.count)
                            )
                        )
                    }
                    let items = Self.buildNavigationPreviewItems(
                        from: fallbackLocations,
                        workspaceRoot: root,
                        openBuffersByPath: bufferSnapshot
                    )
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        guard !items.isEmpty else {
                            self.statusMessage = L10n("lsp.definition.notFound")
                            return
                        }
                        if items.count == 1 && !isPeek, let only = items.first {
                            self.openFile(
                                url: only.fileURL,
                                atLine: only.line,
                                atColumn: only.column,
                                recordHistory: true,
                                targetPane: originatingPane
                            )
                            self.statusMessage = L10n("navigation.localFallback.definitionFormat")
                            return
                        }
                        let titleKey: String
                        switch kind {
                        case .definition: titleKey = isPeek ? "lsp.navigation.peekDefinition" : "menu.edit.goToDefinition"
                        case .declaration: titleKey = "menu.go.declaration"
                        case .typeDefinition: titleKey = "menu.go.typeDefinition"
                        case .implementation: titleKey = "menu.go.implementation"
                        }
                        self.activeLocationPicker = MultiLocationPickerState(
                            title: L10n(titleKey),
                            kind: kind,
                            items: items,
                            originatingPane: originatingPane,
                            originatingURL: fileURL,
                            originatingLine: originLine,
                            originatingColumn: originCol,
                            isPeekMode: isPeek,
                            source: .localFastSearch
                        )
                    }
                }
            }
        }
    }

    nonisolated static func buildNavigationPreviewItems(
        from locations: [LSPLocation],
        workspaceRoot: URL,
        openBuffersByPath: [String: String] = [:]
    ) -> [NavigationPreviewItem] {
        var fileLinesCache: [String: [String]] = [:]
        var items: [NavigationPreviewItem] = []
        var seen = Set<String>()
        let rootPath = workspaceRoot.standardized.path

        for loc in locations {
            guard let url = LSPTextUtilities.fileURL(fromURI: loc.uri) else { continue }
            let path = url.path
            let lineIdx = max(0, loc.range.start.line)
            let colIdx = max(0, loc.range.start.character)
            let dedupe = "\(path):\(lineIdx):\(colIdx)"
            guard seen.insert(dedupe).inserted else { continue }

            let lines: [String]
            if let cached = fileLinesCache[path] {
                lines = cached
            } else if let mem = openBuffersByPath[path] {
                let split = mem.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
                fileLinesCache[path] = split
                lines = split
            } else if let data = try? Data(contentsOf: url),
                      let text = Self.decodeTextFile(data) {
                let split = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
                fileLinesCache[path] = split
                lines = split
            } else {
                lines = []
            }

            let startIdx = max(0, lineIdx - 4)
            let endIdx = min(lines.count, lineIdx + 9)
            let contextLines = startIdx < endIdx ? Array(lines[startIdx..<endIdx]) : []
            let previewLine = lineIdx < lines.count ? lines[lineIdx].trimmingCharacters(in: .whitespaces) : ""
            let relPath = path.hasPrefix(rootPath + "/")
                ? String(path.dropFirst(rootPath.count + 1))
                : url.lastPathComponent

            items.append(NavigationPreviewItem(
                fileURL: url,
                relativePath: relPath,
                line: lineIdx + 1,
                column: colIdx + 1,
                previewLine: previewLine,
                contextLines: contextLines,
                contextStartLine: startIdx + 1
            ))
        }
        return items
    }

    func formatSelectionOrDocument() {
        guard let tab = focusedTab, tab.virtualKey == nil, let url = tab.url else {
            formatActiveDocument()
            return
        }
        let sel = activePaneHandlers?.selectedRange?() ?? NSRange(location: 0, length: 0)
        guard sel.length > 0 else {
            formatActiveDocument()
            return
        }
        let originalContent = tab.content
        let ns = originalContent as NSString
        let startPos = LSPTextUtilities.lspPosition(forUTF16Offset: sel.location, in: ns)
        let endPos = LSPTextUtilities.lspPosition(forUTF16Offset: sel.location + sel.length, in: ns)
        let lspRange = LSPRange(start: startPos, end: endPos)
        let tabID = tab.id
        let language = tab.language
        let root = rootURL

        Task { [weak self] in
            let outcome = await LSPManager.shared.requestRangeFormattingOutcome(
                url: url,
                language: language,
                content: originalContent,
                range: lspRange,
                workspaceRoot: root,
                tabSize: tab.indentStyle.tabWidth,
                insertSpaces: tab.indentStyle.insertSpaces
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .success(let edits):
                    guard let current = self.openTabs.first(where: { $0.id == tabID }),
                          DocumentPolicy.identical(current.content, originalContent) else {
                        self.statusMessage = L10n("lsp.format.staleRejected")
                        return
                    }
                    let formatted = LSPPayloadParser.applyTextEdits(edits, to: originalContent)
                    if !DocumentPolicy.identical(formatted, originalContent) {
                        self.applyFormattedText(formatted, toTabID: tabID)
                        self.statusMessage = L10n("status.formattedFormat", current.title)
                    } else {
                        self.statusMessage = L10n("status.alreadyFormatted")
                    }
                case .empty:
                    self.statusMessage = L10n("status.alreadyFormatted")
                case .failure(.unsupported):
                    // Never silently rewrite the entire document when range formatting is unsupported!
                    self.statusMessage = L10n("lsp.format.selectionUnsupported")
                case .failure(.timedOut):
                    self.statusMessage = L10n("lsp.error.timeout")
                case .failure(.cancelled):
                    break
                case .failure(.serverExited):
                    self.statusMessage = L10n("lsp.error.serverExited")
                case .failure(.serverError(let detail)):
                    self.statusMessage = detail
                }
            }
        }
    }

    private func scheduleSymbolRefreshAfterEdit(tabID: UUID, version: UInt64) {
        symbolsEditDebounceTask?.cancel()
        symbolsEditDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard !Task.isCancelled, let self,
                  self.focusedTabID == tabID,
                  self.focusedTab?.contentVersion == version else { return }
            self.refreshActiveDocumentSymbols()
        }
    }

    func openSymbolOutline(forPane pane: EditorPane) {
        if isSplitEditorActive && focusedEditorPane != pane {
            focusPane(pane)
        }
        activeOverlay = .symbolOutline
        refreshActiveDocumentSymbols()
    }

    func jumpToOutlineSymbol(_ symbol: LSPDocumentSymbol) {
        guard let tab = focusedTab, tab.virtualKey == nil else { return }
        recordCurrentNavigationLocation()
        let line = max(1, symbol.selectionRange.start.line + 1)
        let column = max(1, symbol.selectionRange.start.character + 1)
        currentBreadcrumbSymbol = symbol
        editorStatus.cursorLine = line
        editorStatus.cursorColumn = column
        var state = tabViewStates[tab.id] ?? TabViewState()
        state.cursorLine = line
        state.cursorColumn = column
        tabViewStates[tab.id] = state
        onJumpToLocationRequested?(line, column)
        onFocusEditorRequested?()
    }

    func breadcrumbChildren(of directoryURL: URL, activeFileURL: URL?) -> [BreadcrumbDirectoryEntry] {
        BreadcrumbDirectoryEntry.listChildren(
            of: directoryURL,
            workspaceRoot: rootURL,
            filter: effectiveExplorerFilter,
            activeFileURL: activeFileURL
        )
    }

    func refreshActiveDocumentSymbols() {
        symbolsTask?.cancel()
        symbolsEditDebounceTask?.cancel()
        symbolRequestGeneration &+= 1
        let expectedGeneration = symbolRequestGeneration

        guard let tab = focusedTab, tab.virtualKey == nil, !tab.isLargeFileMode else {
            activeDocumentSymbols = []
            currentBreadcrumbSymbol = nil
            return
        }

        let content = tab.content
        let language = tab.language
        let localSymbols = SymbolOutlineService.extractLocalSymbols(from: content, language: language)
        activeDocumentSymbols = localSymbols
        updateBreadcrumbSymbol(forLine: editorStatus.cursorLine)

        guard let url = tab.url else { return }
        let provider = documentSymbolsProvider
        guard provider != nil || isProductionDefaults else { return }

        let root = rootURL
        let expectedPane = focusedEditorPane
        let expectedTabID = tab.id
        let version = tab.contentVersion

        symbolsTask = Task { [weak self] in
            let lspSymbols: [LSPDocumentSymbol]
            if let provider {
                lspSymbols = await provider(url, language, content, root)
            } else {
                lspSymbols = await LSPManager.shared.requestDocumentSymbols(
                    url: url,
                    language: language,
                    content: content,
                    workspaceRoot: root
                )
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled,
                      let self,
                      self.symbolRequestGeneration == expectedGeneration,
                      self.rootURL == root,
                      self.focusedEditorPane == expectedPane,
                      self.focusedTabID == expectedTabID,
                      self.focusedTab?.contentVersion == version else { return }
                if !lspSymbols.isEmpty {
                    self.activeDocumentSymbols = lspSymbols
                    self.updateBreadcrumbSymbol(forLine: self.editorStatus.cursorLine)
                }
            }
        }
    }

    func updateBreadcrumbSymbol(forLine line: Int) {
        currentBreadcrumbSymbol = SymbolOutlineService.activeSymbol(atLine: line, in: activeDocumentSymbols)
    }

    func findReferences(
        for tab: EditorTab,
        line: Int,
        character: Int,
        symbolName: String
    ) {
        guard let fileURL = tab.url else {
            statusMessage = L10n("lsp.references.notFound")
            return
        }

        referenceTargetTitle = symbolName.isEmpty ? fileURL.lastPathComponent : symbolName
        referenceResults = []
        referenceResultSource = .lsp
        isLoadingReferences = true
        showBottomPanel(.references)

        let content = tab.content
        let language = tab.language
        let root = rootURL
        var openBuffersByPath: [String: String] = [:]
        for openTab in openTabs {
            if let openURL = openTab.url {
                openBuffersByPath[openURL.standardized.path] = openTab.content
            }
        }
        let bufferSnapshot = openBuffersByPath

        Task { [weak self] in
            let locations = await LSPManager.shared.requestReferences(
                url: fileURL,
                language: language,
                content: content,
                line: line,
                character: character,
                workspaceRoot: root
            )
            let resolvedSymbol = symbolName.isEmpty
                ? (LightweightNavigationService.identifierAt(line: line, character: character, in: content, language: language) ?? "")
                : symbolName

            let resolved: (entries: [WorkspaceReferenceEntry], source: NavigationResultSource) = await Task.detached(priority: .userInitiated) {
                if !locations.isEmpty {
                    let entries = Self.buildReferenceEntries(
                        from: locations,
                        workspaceRoot: root,
                        openBuffersByPath: bufferSnapshot
                    )
                    if !entries.isEmpty {
                        return (entries, .lsp)
                    }
                }
                guard !resolvedSymbol.isEmpty else {
                    return ([], .lsp)
                }
                let hits = LightweightNavigationService.findReferences(
                    symbol: resolvedSymbol,
                    inFileURL: fileURL,
                    content: content,
                    cursorLine: line,
                    language: language,
                    workspaceRoot: root,
                    openBuffersByPath: bufferSnapshot
                )
                let fallbackEntries = hits.map { hit in
                    WorkspaceReferenceEntry(
                        fileURL: hit.fileURL,
                        relativePath: hit.relativePath,
                        line: hit.line,
                        column: hit.column,
                        preview: hit.preview
                    )
                }
                return (fallbackEntries, fallbackEntries.isEmpty ? .lsp : .localFastSearch)
            }.value

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isLoadingReferences = false
                self.referenceResults = resolved.entries
                self.referenceResultSource = resolved.source
                if resolved.entries.isEmpty {
                    self.statusMessage = L10n("lsp.references.notFound")
                } else if resolved.source == .localFastSearch {
                    self.statusMessage = L10n("navigation.localFallback.referencesFormat", resolved.entries.count)
                } else {
                    self.statusMessage = L10n("lsp.references.foundCountFormat", resolved.entries.count)
                }
            }
        }
    }

    nonisolated static func buildReferenceEntries(
        from locations: [LSPLocation],
        workspaceRoot: URL,
        openBuffersByPath: [String: String] = [:]
    ) -> [WorkspaceReferenceEntry] {
        var fileLinesCache: [String: [String]] = [:]
        var entries: [WorkspaceReferenceEntry] = []
        var seen = Set<String>()
        let rootPath = workspaceRoot.standardized.path

        for loc in locations {
            guard let url = LSPTextUtilities.fileURL(fromURI: loc.uri) else { continue }
            let path = url.path
            let lineIdx = max(0, loc.range.start.line)
            let colIdx = max(0, loc.range.start.character)
            let dedupeKey = "\(path):\(lineIdx):\(colIdx)"
            guard seen.insert(dedupeKey).inserted else { continue }

            let lines: [String]
            if let cached = fileLinesCache[path] {
                lines = cached
            } else if let inMemory = openBuffersByPath[path] {
                let split = inMemory.components(separatedBy: "\n")
                fileLinesCache[path] = split
                lines = split
            } else if let data = try? Data(contentsOf: url),
                      let text = Self.decodeTextFile(data) {
                let split = text.components(separatedBy: "\n")
                fileLinesCache[path] = split
                lines = split
            } else {
                lines = []
            }

            let preview = lineIdx < lines.count
                ? lines[lineIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let relPath = path.hasPrefix(rootPath + "/")
                ? String(path.dropFirst(rootPath.count + 1))
                : url.lastPathComponent

            entries.append(WorkspaceReferenceEntry(
                fileURL: url,
                relativePath: relPath,
                line: lineIdx + 1,
                column: colIdx + 1,
                preview: preview
            ))
        }
        return entries
    }

    func formatActiveDocument(target: EditorTab? = nil, onFinished: (() -> Void)? = nil) {
        guard let tab = target ?? focusedTab, tab.virtualKey == nil else {
            onFinished?()
            return
        }
        let tabID = tab.id
        let originalContent = tab.content
        let version = tab.contentVersion
        let language = tab.language
        let root = rootURL

        guard let url = tab.url else {
            if let fallback = SymbolOutlineService.fallbackFormatDocument(content: originalContent, language: language),
               fallback != originalContent {
                applyFormattedText(fallback, toTabID: tabID)
                statusMessage = L10n("status.formattedFormat", tab.title)
            } else {
                statusMessage = L10n("lsp.format.unavailable")
            }
            onFinished?()
            return
        }

        Task { [weak self] in
            var formattedText: String? = nil
            if let edits = await LSPManager.shared.requestFormatting(
                url: url,
                language: language,
                content: originalContent,
                workspaceRoot: root,
                tabSize: tab.indentStyle.tabWidth,
                insertSpaces: tab.indentStyle.insertSpaces
            ), !edits.isEmpty {
                formattedText = LSPPayloadParser.applyTextEdits(edits, to: originalContent)
            } else {
                formattedText = SymbolOutlineService.fallbackFormatDocument(content: originalContent, language: language)
            }

            await MainActor.run { [weak self] in
                guard let self, !self.isTornDown, self.rootURL == root,
                      let current = self.openTabs.first(where: { $0.id == tabID }),
                      current.url == url, current.contentVersion == version else {
                    onFinished?()
                    return
                }
                if let formattedText, formattedText != originalContent {
                    // Only apply if buffer wasn't edited concurrently while awaiting LSP.
                    if DocumentPolicy.identical(current.content, originalContent) {
                        self.applyFormattedText(formattedText, toTabID: tabID)
                        self.statusMessage = L10n("status.formattedFormat", current.title)
                    }
                } else if formattedText == originalContent {
                    self.statusMessage = L10n("status.alreadyFormatted")
                } else {
                    self.statusMessage = L10n("lsp.format.unavailable")
                }
                onFinished?()
            }
        }
    }

    private func applyFormattedText(_ newText: String, toTabID tabID: UUID) {
        if tabID == focusedTabID, let replaceAll = onReplaceAllTextInActiveEditor {
            replaceAll(newText)
        } else if let idx = openTabs.firstIndex(where: { $0.id == tabID }) {
            _ = openTabs[idx].updateBufferContent(newText)
            openTabs[idx].externalReloadRevision += 1
        }
    }

    func showBottomPanel(_ tab: BottomPanelTab) {
        if tab == .terminal && isTerminalHostedInEditor {
            focusTerminalEditorTab()
            return
        }
        bottomPanelTab = tab
        onShowBottomPanelAction?(tab)
    }

    // MARK: - Tool Panel Docking, Maximize & Terminal Relocation (Batch 4)

    var effectiveToolPanelDockPosition: ToolPanelDockPosition {
        ThemeManager.shared.windowLayoutStyle == .compact ? toolPanelDockPosition : .bottom
    }

    var terminalEditorTabID: UUID? {
        openTabs.first(where: \.isTerminalToolTab)?.id
    }

    func setToolPanelDockPosition(_ dock: ToolPanelDockPosition) {
        guard toolPanelDockPosition != dock else {
            onApplyToolPanelDock?(effectiveToolPanelDockPosition)
            return
        }
        toolPanelDockPosition = dock
        if isToolPanelMaximized {
            isToolPanelMaximized = false
            onApplyToolPanelMaximized?(false)
        }
        onApplyToolPanelDock?(effectiveToolPanelDockPosition)
        persistCurrentProjectSession()
    }

    func toggleToolPanelDockPosition() {
        setToolPanelDockPosition(toolPanelDockPosition == .bottom ? .right : .bottom)
    }

    func setToolPanelMaximized(_ maximized: Bool) {
        let allowed = ThemeManager.shared.windowLayoutStyle == .compact
        let target = allowed ? maximized : false
        guard isToolPanelMaximized != target else {
            onApplyToolPanelMaximized?(target)
            return
        }
        if target && !isTerminalVisible {
            isTerminalVisible = true
        }
        isToolPanelMaximized = target
        onApplyToolPanelMaximized?(target)
    }

    func toggleToolPanelMaximized() {
        setToolPanelMaximized(!isToolPanelMaximized)
    }

    /// Moves the live terminal into the editor tab bar without restarting or creating any replacement shell.
    func moveTerminalToEditorTab(in pane: EditorPane? = nil) {
        guard !isTransitioningTerminalHost else { return }
        if isTerminalHostedInEditor {
            focusTerminalEditorTab()
            return
        }

        isTransitioningTerminalHost = true
        terminalManagerRef?.isRelocating = true
        defer {
            terminalManagerRef?.isRelocating = false
            isTransitioningTerminalHost = false
        }

        if isToolPanelMaximized {
            isToolPanelMaximized = false
            onApplyToolPanelMaximized?(false)
        }

        let targetPane = pane ?? (isSplitEditorActive ? focusedEditorPane : .primary)
        let tabID: UUID
        if let existingIdx = openTabs.firstIndex(where: \.isTerminalToolTab) {
            tabID = openTabs[existingIdx].id
        } else {
            let newTab = EditorTab(
                id: UUID(),
                url: nil,
                virtualKey: EditorTab.terminalToolKey,
                title: L10n("terminal.tab.title"),
                content: "",
                savedContent: "",
                language: .shell,
                isPreview: false
            )
            openTabs.append(newTab)
            tabID = newTab.id
        }

        isTerminalHostedInEditor = true
        if targetPane == .secondary && isSplitEditorActive {
            secondaryTabID = tabID
            focusedEditorPane = .secondary
        } else {
            activeTabID = tabID
            focusedEditorPane = .primary
        }

        // Collapse panel when it was only displaying the terminal so the editor immediately gains space.
        if bottomPanelTab == .terminal && isTerminalVisible {
            isTerminalVisible = false
        }
        terminalManagerRef?.focusedSession?.restoreTerminalFocusNonce &+= 1
        persistCurrentProjectSession()
    }

    /// Focuses the terminal editor tab if it is currently hosted inside the editor area.
    func focusTerminalEditorTab() {
        guard let tabID = terminalEditorTabID else { return }
        if isSplitEditorActive && secondaryTabID == tabID {
            focusedEditorPane = .secondary
        } else {
            activeTabID = tabID
            focusedEditorPane = .primary
        }
        terminalManagerRef?.focusedSession?.restoreTerminalFocusNonce &+= 1
    }

    /// Safely returns the live terminal from the editor tab bar back to the tool panel, preserving the exact PTY session.
    func moveTerminalBackToPanel(showPanel: Bool = true) {
        guard !isTransitioningTerminalHost else { return }
        let existingTabID = terminalEditorTabID
        guard isTerminalHostedInEditor || existingTabID != nil else {
            if showPanel {
                bottomPanelTab = .terminal
                isTerminalVisible = true
            }
            return
        }

        isTransitioningTerminalHost = true
        terminalManagerRef?.isRelocating = true
        defer {
            terminalManagerRef?.isRelocating = false
            isTransitioningTerminalHost = false
        }

        isTerminalHostedInEditor = false
        if let tabID = existingTabID {
            let removedIdx = openTabs.firstIndex(where: { $0.id == tabID })
            openTabs.removeAll { $0.id == tabID }
            tabHistory.removeAll { $0 == tabID }
            cyclingTabs.removeAll { $0 == tabID }
            clearPreviewTabTracking(tabID: tabID)
            tabViewStates.removeValue(forKey: tabID)

            if activeTabID == tabID {
                if let removedIdx, !openTabs.isEmpty {
                    activeTabID = openTabs[min(removedIdx, openTabs.count - 1)].id
                } else {
                    activeTabID = openTabs.first?.id
                }
            }
            if secondaryTabID == tabID {
                if let fallback = openTabs.first(where: { $0.id != activeTabID }) ?? openTabs.first {
                    secondaryTabID = fallback.id
                } else {
                    secondaryTabID = nil
                    isSplitEditorActive = false
                    focusedEditorPane = .primary
                }
            }
            if openTabs.isEmpty {
                isSplitEditorActive = false
                focusedEditorPane = .primary
            } else if isSplitEditorActive && openTabs.count <= 1 {
                isSplitEditorActive = false
                secondaryTabID = nil
                focusedEditorPane = .primary
            }
        }

        if showPanel {
            bottomPanelTab = .terminal
            isTerminalVisible = true
            terminalManagerRef?.focusedSession?.restoreTerminalFocusNonce &+= 1
        }
        persistCurrentProjectSession()
    }

    /// Safely settles any compact-only tool state before switching to classic or floating islands layout.
    func settleTerminalForLayoutChange(to newStyle: WindowLayoutStyle) {
        guard newStyle != .compact else {
            onApplyToolPanelDock?(toolPanelDockPosition)
            onApplyToolPanelMaximized?(isToolPanelMaximized)
            return
        }
        if isTerminalHostedInEditor || terminalEditorTabID != nil {
            moveTerminalBackToPanel(showPanel: true)
        }
        if isToolPanelMaximized {
            isToolPanelMaximized = false
            onApplyToolPanelMaximized?(false)
        }
        onApplyToolPanelDock?(.bottom)
    }

    func refreshTasksForCurrentContext() {
        taskRunner.onTaskDiagnosticDetected = { [weak self] loc, message, severity in
            guard let self else { return }
            let key = loc.url.standardized.path
            let line0 = max(0, loc.line - 1)
            let col0 = max(0, (loc.column ?? 1) - 1)
            let diag = LSPDiagnostic(
                range: LSPRange(
                    start: LSPPosition(line: line0, character: col0),
                    end: LSPPosition(line: line0, character: col0 + 1)
                ),
                severity: severity,
                code: nil,
                source: "Task",
                message: message
            )
            var list = self.diagnosticsByFile[key] ?? []
            if !list.contains(where: { $0.source == "Task" && $0.range.start.line == line0 && $0.message == message }) {
                list.append(diag)
                self.diagnosticsByFile[key] = list
                self.onDiagnosticsUpdated?()
            }
        }
        taskRunner.onClearTaskDiagnostics = { [weak self] in
            guard let self else { return }
            var changed = false
            for (k, list) in self.diagnosticsByFile {
                let kept = list.filter { $0.source != "Task" }
                if kept.count != list.count {
                    changed = true
                    if kept.isEmpty {
                        self.diagnosticsByFile.removeValue(forKey: k)
                    } else {
                        self.diagnosticsByFile[k] = kept
                    }
                }
            }
            if changed { self.onDiagnosticsUpdated?() }
        }
        taskRunner.refreshTasks(
            in: rootURL,
            activeFileURL: focusedTab?.url,
            hasWorkspaceOpen: hasWorkspaceOpen,
            userDefaults: userDefaults
        )
    }

    func confirmCustomTaskTrustIfNeeded(_ task: ProjectTask) -> Bool {
        guard task.isCustom else { return true }
        if ProjectTaskTrustStore.isTrusted(task: task, in: rootURL, userDefaults: userDefaults) {
            return true
        }
        let alert = NSAlert()
        alert.messageText = L10n("runner.untrusted.titleFormat", task.name)
        let details = [task.command, (task.cwd ?? rootURL).path, task.env.keys.sorted().joined(separator: ", ")]
        alert.informativeText = L10n("runner.untrusted.messageFormat", details.joined(separator: "\n"))
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("common.cancel"))
        alert.addButton(withTitle: L10n("runner.untrusted.trustAndRun"))
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        ProjectTaskTrustStore.markTrusted(task: task, in: rootURL, userDefaults: userDefaults)
        return true
    }

    func runTask(_ task: ProjectTask) {
        guard hasWorkspaceOpen else { return }
        guard confirmCustomTaskTrustIfNeeded(task) else { return }
        if focusedTab?.isDirty == true {
            guard saveActiveTab() else {
                statusMessage = L10n("runner.saveRequiredFailed")
                return
            }
        }
        showBottomPanel(.run)
        taskRunner.run(task: task, in: rootURL)
    }

    func rerunLastTask() {
        guard hasWorkspaceOpen else { return }
        guard let task = taskRunner.lastRunTask ?? taskRunner.selectedTask else {
            statusMessage = L10n("runner.noRunTask")
            return
        }
        runTask(task)
    }

    func runTaskInTerminal(_ task: ProjectTask) {
        guard hasWorkspaceOpen else { return }
        guard confirmCustomTaskTrustIfNeeded(task) else { return }
        showBottomPanel(.terminal)
        let dir = (task.cwd ?? rootURL).standardized
        let command = task.usesShell ? task.command :
            ([task.executable ?? task.command] + task.arguments).map(ProjectTaskDetector.shellQuoted).joined(separator: " ")
        onRunCommandInTerminal?(command, dir)
    }

    func runDefaultRunTask() { runDefaultTask(.run) }
    func runDefaultTestTask() { runDefaultTask(.test) }

    private func runDefaultTask(_ kind: ProjectTaskKind) {
        guard hasWorkspaceOpen else { return }
        refreshTasksForCurrentContext()
        guard let task = taskRunner.defaultTask(for: kind) else {
            statusMessage = L10n(kind == .test ? "runner.noTestTask" : "runner.noRunTask")
            return
        }
        runTask(task)
    }

    func stopRunningTask() {
        taskRunner.stop()
    }

    // MARK: - User Scripts (Zero-Runtime)

    @discardableResult
    func runUserScript(_ script: UserScriptItem) -> Task<UserScriptExecutionResult?, Never> {
        let targetTab = focusedTab
        let targetTabID = targetTab?.id
        let originalContent = targetTab?.content ?? ""
        let originalNS = originalContent as NSString
        let rawSel = onGetSelectedRangeInActiveEditor?()
            ?? targetTabID.flatMap { tabViewStates[$0]?.selectedRange }
            ?? NSRange(location: 0, length: 0)
        let safeLoc = max(0, min(rawSel.location, originalNS.length))
        let safeLen = max(0, min(rawSel.length, originalNS.length - safeLoc))
        let clampedSelection = NSRange(location: safeLoc, length: safeLen)

        let inputText: String
        if clampedSelection.length > 0 {
            inputText = originalNS.substring(with: clampedSelection)
        } else {
            inputText = originalContent
        }

        let filePath = targetTab?.url?.standardized.path
        let workspaceRoot = rootURL
        let cursorLine = max(1, editorStatus.cursorLine)

        statusMessage = L10n("scripts.status.runningFormat", script.name)

        return Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                UserScriptRunner.execute(
                    script: script,
                    inputText: inputText,
                    filePath: filePath,
                    workspaceRoot: workspaceRoot,
                    cursorLine: cursorLine
                )
            }.value

            guard let self else { return result }

            if result.timedOut {
                let errMsg = result.stderr.isEmpty ? L10n("scripts.status.timedOut") : result.stderr
                self.taskRunner.showExternalOutput(
                    title: script.name,
                    stdout: result.stdout,
                    stderr: errMsg,
                    exitCode: result.exitCode,
                    workspaceRoot: workspaceRoot
                )
                self.showBottomPanel(.run)
                self.statusMessage = L10n("scripts.status.failedFormat", script.name, Int(result.exitCode))
                return result
            }

            if result.exitCode != 0 {
                self.taskRunner.showExternalOutput(
                    title: script.name,
                    stdout: result.stdout,
                    stderr: result.stderr,
                    exitCode: result.exitCode,
                    workspaceRoot: workspaceRoot
                )
                self.showBottomPanel(.run)
                self.statusMessage = L10n("scripts.status.failedFormat", script.name, Int(result.exitCode))
                return result
            }

            switch script.outputMode {
            case .replaceSelection:
                if let tabID = targetTabID,
                   let currentTab = self.openTabs.first(where: { $0.id == tabID }),
                   currentTab.virtualKey == nil,
                   DocumentPolicy.identical(currentTab.content, originalContent) {
                    if tabID == self.focusedTabID {
                        if clampedSelection.length > 0, let replaceText = self.onReplaceTextInActiveEditor {
                            replaceText(clampedSelection, result.stdout)
                        } else if let replaceAll = self.onReplaceAllTextInActiveEditor {
                            replaceAll(result.stdout)
                        } else {
                            self.replaceTabContentFallback(tabID: tabID, range: clampedSelection, replacement: result.stdout)
                        }
                    } else {
                        self.replaceTabContentFallback(tabID: tabID, range: clampedSelection, replacement: result.stdout)
                    }
                    self.statusMessage = L10n("scripts.status.completedFormat", script.name)
                } else {
                    self.taskRunner.showExternalOutput(
                        title: script.name,
                        stdout: result.stdout,
                        stderr: result.stderr,
                        exitCode: result.exitCode,
                        workspaceRoot: workspaceRoot
                    )
                    self.showBottomPanel(.run)
                    self.statusMessage = L10n("scripts.status.completedFormat", script.name)
                }

            case .replaceAllText:
                if let tabID = targetTabID,
                   let currentTab = self.openTabs.first(where: { $0.id == tabID }),
                   currentTab.virtualKey == nil,
                   DocumentPolicy.identical(currentTab.content, originalContent) {
                    if tabID == self.focusedTabID, let replaceAll = self.onReplaceAllTextInActiveEditor {
                        replaceAll(result.stdout)
                    } else if let idx = self.openTabs.firstIndex(where: { $0.id == tabID }) {
                        _ = self.openTabs[idx].updateBufferContent(result.stdout)
                        self.openTabs[idx].externalReloadRevision += 1
                    }
                    self.statusMessage = L10n("scripts.status.completedFormat", script.name)
                } else {
                    self.taskRunner.showExternalOutput(
                        title: script.name,
                        stdout: result.stdout,
                        stderr: result.stderr,
                        exitCode: result.exitCode,
                        workspaceRoot: workspaceRoot
                    )
                    self.showBottomPanel(.run)
                    self.statusMessage = L10n("scripts.status.completedFormat", script.name)
                }

            case .appendToOutputPanel:
                self.taskRunner.showExternalOutput(
                    title: script.name,
                    stdout: result.stdout,
                    stderr: result.stderr,
                    exitCode: result.exitCode,
                    workspaceRoot: workspaceRoot
                )
                self.showBottomPanel(.run)
                self.statusMessage = L10n("scripts.status.completedFormat", script.name)

            case .discard:
                self.statusMessage = L10n("scripts.status.completedFormat", script.name)
            }

            return result
        }
    }

    private func replaceTabContentFallback(tabID: UUID, range: NSRange, replacement: String) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let updated: String
        if range.length > 0 {
            let ns = openTabs[idx].content as NSString
            let safeLoc = max(0, min(range.location, ns.length))
            let safeLen = max(0, min(range.length, ns.length - safeLoc))
            updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: replacement)
        } else {
            updated = replacement
        }
        _ = openTabs[idx].updateBufferContent(updated)
        openTabs[idx].externalReloadRevision += 1
    }
}
