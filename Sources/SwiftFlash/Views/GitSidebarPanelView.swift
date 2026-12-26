import AppKit
import SwiftUI

// MARK: - Zed-Style Git Panel

struct ZedGitPanelView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isCommitExpanded = false
    @State private var newStashMessage = ""
    @State private var stashIncludeUntracked = true
    @State private var showPushDetailsPopover = false
    @State private var showGitErrorDetail = false
    @State private var creatingBranchForCommitHash: String? = nil
    @State private var commitBranchDraft: String = ""
    @State private var commitBranchSessionID = UUID()

    private var hasUnstagedOrUntracked: Bool {
        workspace.gitChanges.contains { $0.hasUnstagedChanges || $0.isUntracked }
    }

    private var isUnstageMode: Bool {
        !workspace.gitChanges.isEmpty && !hasUnstagedOrUntracked
    }

    private var stageButtonTitle: String {
        isUnstageMode ? L10n("git.action.unstageAll") : L10n("git.action.stageAll")
    }

    private var uiSize: CGFloat { themeManager.uiFontSize }
    private var compactSize: CGFloat { max(10, uiSize - 1) }
    private var metaSize: CGFloat { max(9.5, uiSize - 2) }
    private var badgeSize: CGFloat { max(9, uiSize - 2.5) }

    private var commitNSFont: NSFont {
        themeManager.editorFont(size: max(11.5, uiSize - 0.5))
    }

    private var commitFont: Font {
        Font(commitNSFont)
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            // 1. Top Tabs: Changes | History | Stash
            HStack(spacing: 0) {
                panelTabButton(.changes)
                tabDivider
                panelTabButton(.history)
                tabDivider
                panelTabButton(.stash)
            }
            .frame(height: 30)
            .overlay(alignment: .bottom) {
                if themeManager.windowLayoutStyle == .floatingIslands {
                    Rectangle()
                        .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                        .frame(height: 1)
                } else {
                    ChromeHairline()
                }
            }

            if !workspace.isGitRepository {
                notAGitRepoView
            } else {
                if workspace.gitPanelTab == .changes {
                    changesToolbar
                    changesListArea
                } else if workspace.gitPanelTab == .history {
                    historyToolbar
                    historyListArea
                } else {
                    stashSection
                }

                remoteFeedbackBanner
                branchAndFetchBar
                commitEditorSection
                lastCommitBar
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onAppear {
            workspace.refreshGitMetadata()
        }
    }

    private var tabDivider: some View {
        Group {
            if themeManager.windowLayoutStyle == .floatingIslands {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(width: 1)
            } else {
                ChromeHairline(axis: .vertical)
            }
        }
    }

    private func panelTabButton(_ tab: GitPanelTab) -> some View {
        let isActive = workspace.gitPanelTab == tab
        return Button {
            workspace.gitPanelTab = tab
            if tab == .history {
                workspace.refreshGitMetadata()
            } else if tab == .stash {
                workspace.refreshGitStashes()
            }
        } label: {
            Text(tab.localizedTitle)
                .font(themeManager.uiSwiftUIFont(size: max(10.5, uiSize - 0.5), weight: isActive ? .medium : .regular))
                .foregroundColor(
                    Color(nsColor: isActive ? ZedTheme.primaryText : ZedTheme.mutedText)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    themeManager.windowLayoutStyle == .floatingIslands
                        ? (isActive ? Color(nsColor: IslandGlassPalette.activeTabCapsuleFill) : Color.clear)
                        : Color(nsColor: isActive ? ZedTheme.activeTabBackground : ZedTheme.sidebarBackground)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var notAGitRepoView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 26))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            Text(L10n("git.notARepo.title"))
                .font(themeManager.uiSwiftUIFont(size: uiSize + 0.5, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            Button {
                workspace.initializeGitRepository()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                    Text(L10n("git.init.button"))
                }
                .font(themeManager.uiSwiftUIFont(size: max(10.5, uiSize - 0.5), weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.pillText))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: ZedTheme.pillBackground))
                )
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Changes Toolbar & List

    private var changesToolbar: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(GitChangeFilter.allCases, id: \.self) { filter in
                    Button {
                        workspace.gitChangeFilter = filter
                    } label: {
                        HStack {
                            Text(filter.localizedTitle)
                            if workspace.gitChangeFilter == filter {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(workspace.gitChangeFilter.localizedTitle)
                        .font(themeManager.uiSwiftUIFont(size: compactSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .layoutPriority(0)

            ChromeGhostIconButton(
                icon: "plusminus",
                iconSize: ThemeManager.iconSize(forFontSize: compactSize, ratio: 1.12, minimum: 13),
                isDisabled: workspace.gitChanges.isEmpty,
                helpText: L10n("git.action.viewDiffHelp")
            ) {
                workspace.openGitDiffInEditor()
            }

            Spacer(minLength: 2)

            Menu {
                Button(L10n("git.action.refreshStatus")) {
                    workspace.refreshGitMetadata()
                }
                Divider()
                Button(L10n("git.action.stageAllChanges")) {
                    workspace.stageAllGitChanges(trackedOnly: false)
                }
                Button(L10n("git.action.stageTrackedOnly")) {
                    workspace.stageAllGitChanges(trackedOnly: true)
                }
                Button(L10n("git.action.unstageAllChanges")) {
                    workspace.unstageAllGitChanges()
                }
                Divider()
                Button(L10n("git.action.discardAllUnstaged"), role: .destructive) {
                    workspace.discardAllUnstagedGitChanges()
                }
                .disabled(workspace.gitChanges.isEmpty)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: ThemeManager.iconSize(forFontSize: compactSize, ratio: 1.12, minimum: 13)))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n("git.action.optionsHelp"))

            splitPillButton(
                title: stageButtonTitle,
                primaryAction: {
                    if isUnstageMode {
                        workspace.unstageAllGitChanges()
                    } else {
                        workspace.stageAllGitChanges(trackedOnly: false)
                    }
                },
                menuContent: {
                    Button(L10n("git.action.stageAll")) {
                        workspace.stageAllGitChanges(trackedOnly: false)
                    }
                    Button(L10n("git.action.stageTracked")) {
                        workspace.stageAllGitChanges(trackedOnly: true)
                    }
                    Button(L10n("git.action.unstageAll")) {
                        workspace.unstageAllGitChanges()
                    }
                    Divider()
                    Button(L10n("git.action.discardAllUnstaged"), role: .destructive) {
                        workspace.discardAllUnstagedGitChanges()
                    }
                    .disabled(workspace.gitChanges.isEmpty)
                }
            )
            .layoutPriority(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var changesListArea: some View {
        let items = workspace.filteredGitChanges
        return Group {
            if items.isEmpty {
                VStack {
                    Spacer()
                    Text(
                        workspace.gitChanges.isEmpty
                            ? L10n("git.empty.noChanges")
                            : L10n("git.empty.filteredFormat", workspace.gitChangeFilter.localizedTitle.lowercased())
                    )
                    .font(themeManager.uiSwiftUIFont(size: uiSize))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    selectAllBar(items: items)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            let conflicts = items.filter(\.isConflicted)
                            let regular = items.filter { !$0.isConflicted }
                            if !conflicts.isEmpty && workspace.gitChangeFilter == .all {
                                HStack(spacing: 5) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 10))
                                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                    Text(L10n("git.section.conflictsFormat", conflicts.count))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color(nsColor: ZedTheme.attribute).opacity(0.10))

                                ForEach(conflicts) { item in
                                    GitChangedFileRowView(item: item, workspace: workspace)
                                }
                            }
                            ForEach(workspace.gitChangeFilter == .all ? regular : items) { item in
                                GitChangedFileRowView(item: item, workspace: workspace)
                            }
                        }
                        .padding(.vertical, 4)
                        .background(OverlayScrollConfigurator())
                    }
                    .scrollIndicators(.hidden)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func selectAllBar(items: [GitChangedFileItem]) -> some View {
        let fullyStagedCount = items.filter { $0.isStaged && !$0.hasUnstagedChanges }.count
        let allStaged = !items.isEmpty && fullyStagedCount == items.count
        let someStaged = items.contains { $0.isStaged }

        let checkboxIcon = allStaged
            ? "checkmark.square.fill"
            : (someStaged ? "minus.square.fill" : "square")
        let checkboxColor = allStaged
            ? ZedTheme.function
            : (someStaged ? ZedTheme.typeName : ZedTheme.mutedText)

        return HStack(spacing: 6) {
            Button {
                if workspace.gitChangeFilter == .all {
                    if allStaged {
                        workspace.unstageAllGitChanges()
                    } else {
                        workspace.stageAllGitChanges(trackedOnly: false)
                    }
                } else {
                    if allStaged {
                        workspace.unstageGitFiles(items)
                    } else {
                        workspace.stageGitFiles(items)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: checkboxIcon)
                        .font(.system(size: ThemeManager.iconSize(forFontSize: uiSize, ratio: 1.08, minimum: 13)))
                        .foregroundColor(Color(nsColor: checkboxColor))
                    Text(allStaged ? L10n("git.action.deselectAll") : L10n("git.action.selectAll"))
                        .font(themeManager.uiSwiftUIFont(size: compactSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(allStaged ? L10n("git.action.unstageAll") : L10n("git.action.stageAll"))

            Spacer(minLength: 4)

            Text("\(fullyStagedCount)/\(items.count)")
                .font(.system(size: metaSize, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: 0.4)
        }
    }

    // MARK: History Toolbar & List

    private var historyToolbar: some View {
        @Bindable var wf = workspace.gitWorkflow
        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(L10n("git.history.recentCommitsFormat", workspace.gitCommitHistory.count))
                    .font(themeManager.uiSwiftUIFont(size: compactSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

                Spacer()

                Button {
                    workspace.openGitHistory()
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                }
                .buttonStyle(.plain)
                .help(L10n("git.timeline.open"))
                .accessibilityLabel(L10n("git.timeline.open"))

                Button {
                    workspace.toggleHistoryCurrentFileFilter()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 10))
                        Text(L10n("git.history.currentFile"))
                            .font(.system(size: 9.5, weight: wf.historyFileFilterPath != nil ? .semibold : .regular))
                    }
                    .foregroundColor(Color(nsColor: wf.historyFileFilterPath != nil ? ZedTheme.pillText : ZedTheme.secondaryText))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(wf.historyFileFilterPath != nil ? Color(nsColor: ZedTheme.pillBackground) : Color.clear))
                }
                .buttonStyle(.plain)
                .help(L10n("git.history.currentFileHelp"))

                Button {
                    workspace.loadGitCommitHistory(reset: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: compactSize, ratio: 1.10, minimum: 13)))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .buttonStyle(.plain)
                .help(L10n("git.history.refreshHelp"))
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                TextField(L10n("git.history.searchPlaceholder"), text: $wf.historySearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .onSubmit {
                        workspace.loadGitCommitHistory(reset: true)
                    }
                if !wf.historySearchQuery.isEmpty {
                    Button {
                        wf.historySearchQuery = ""
                        workspace.loadGitCommitHistory(reset: true)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(Color(nsColor: ZedTheme.background).opacity(0.8))
            .cornerRadius(5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.6))
                .frame(height: 1)
        }
    }

    private var historyListArea: some View {
        Group {
            if workspace.gitCommitHistory.isEmpty {
                VStack {
                    Spacer()
                    Text(L10n("git.history.empty"))
                        .font(themeManager.uiSwiftUIFont(size: uiSize))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(workspace.gitCommitHistory) { commit in
                            VStack(alignment: .leading, spacing: 0) {
                                GitCommitHistoryRowView(
                                    commit: commit,
                                    isExpanded: workspace.gitWorkflow.expandedCommitHash == commit.hash,
                                    onTap: {
                                        workspace.openGitCommitDiffInEditor(
                                            commitHash: commit.hash,
                                            shortHash: commit.shortHash
                                        )
                                    },
                                    onToggleFiles: {
                                        workspace.toggleCommitFilesExpansion(for: commit.hash)
                                    },
                                    onCopyHash: {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(commit.hash, forType: .string)
                                    },
                                    onCopyMessage: {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(commit.subject, forType: .string)
                                    },
                                    onCreateBranchHere: {
                                        DispatchQueue.main.async {
                                            commitBranchDraft = ""
                                            commitBranchSessionID = UUID()
                                            creatingBranchForCommitHash = commit.hash
                                        }
                                    }
                                )
                                if creatingBranchForCommitHash == commit.hash {
                                    inlineCommitBranchBar(commitHash: commit.hash, shortHash: commit.shortHash)
                                }
                                if workspace.gitWorkflow.expandedCommitHash == commit.hash,
                                   let files = workspace.gitWorkflow.commitFilesByHash[commit.hash] {
                                    VStack(alignment: .leading, spacing: 1) {
                                        ForEach(files) { file in
                                            Button {
                                                workspace.openGitCommitDiffInEditor(
                                                    commitHash: commit.hash,
                                                    shortHash: commit.shortHash,
                                                    filePath: file.path
                                                )
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Text(file.status)
                                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                        .foregroundColor(Color(nsColor: file.status == "A" ? ZedTheme.string : (file.status == "D" ? ZedTheme.attribute : ZedTheme.function)))
                                                        .frame(width: 12)
                                                    Text(file.path)
                                                        .font(.system(size: 10.5, design: .monospaced))
                                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                                        .lineLimit(1)
                                                        .truncationMode(.head)
                                                    Spacer()
                                                }
                                                .padding(.leading, 24)
                                                .padding(.trailing, 10)
                                                .padding(.vertical, 2.5)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.bottom, 4)
                                }
                            }
                        }
                        if workspace.gitWorkflow.historyHasMore {
                            Button {
                                workspace.loadGitCommitHistory(reset: false)
                            } label: {
                                HStack {
                                    Spacer()
                                    if workspace.gitWorkflow.isLoadingHistory {
                                        ProgressView().scaleEffect(0.55)
                                    }
                                    Text(L10n("git.history.loadMore"))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                    Spacer()
                                }
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                    .background(OverlayScrollConfigurator())
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: B2 Stash Section

    private func inlineCommitBranchBar(commitHash: String, shortHash: String) -> some View {
        let labelHash = shortHash.isEmpty ? String(commitHash.prefix(7)) : shortHash
        return VStack(alignment: .leading, spacing: 5) {
            Text(L10n("git.branch.createFromFormat", labelHash))
                .font(themeManager.uiSwiftUIFont(size: metaSize, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .lineLimit(1)

            HStack(spacing: 5) {
                InlineEditableTextField(
                    sessionID: commitBranchSessionID,
                    text: $commitBranchDraft,
                    placeholder: "feature/my-branch",
                    font: themeManager.uiNSFont(size: compactSize),
                    textColor: ZedTheme.primaryText,
                    onSubmit: {
                        submitCommitBranch(commitHash: commitHash, checkout: true)
                    },
                    onCancel: {
                        creatingBranchForCommitHash = nil
                    },
                    onBlur: {}
                )
                .frame(height: 18)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: ZedTheme.background))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: ZedTheme.cursor), lineWidth: 1)
                )

                Button {
                    _ = submitCommitBranch(commitHash: commitHash, checkout: false)
                } label: {
                    Text(L10n("git.branch.createOnly"))
                        .font(themeManager.uiSwiftUIFont(size: metaSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.hoverBackground)))
                }
                .buttonStyle(.plain)

                Button {
                    creatingBranchForCommitHash = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: ZedTheme.activeLineBackground).opacity(0.65))
    }

    private func submitCommitBranch(commitHash: String, checkout: Bool) -> Bool {
        let name = commitBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            creatingBranchForCommitHash = nil
            return true
        }
        workspace.createGitBranch(named: name, startPoint: commitHash, checkout: checkout)
        creatingBranchForCommitHash = nil
        return true
    }

    private var stashSection: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    TextField(L10n("git.stash.messagePlaceholder"), text: $newStashMessage)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4.5)
                        .background(Color(nsColor: ZedTheme.background))
                        .cornerRadius(5)

                    Button {
                        workspace.createGitStash(message: newStashMessage, includeUntracked: stashIncludeUntracked)
                        newStashMessage = ""
                    } label: {
                        Text(L10n("git.stash.save"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.pillText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.pillBackground)))
                    }
                    .buttonStyle(.plain)
                    .disabled(workspace.isGitOperationInProgress)
                }

                HStack {
                    Toggle(isOn: $stashIncludeUntracked) {
                        Text(L10n("git.stash.includeUntracked"))
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                    Button {
                        workspace.refreshGitStashes()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .overlay(alignment: .bottom) { ChromeHairline(opacity: 0.5) }

            if workspace.gitWorkflow.stashes.isEmpty {
                VStack {
                    Spacer()
                    Text(L10n("git.stash.empty"))
                        .font(themeManager.uiSwiftUIFont(size: uiSize))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(workspace.gitWorkflow.stashes) { stash in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(stash.refName)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                    Spacer()
                                    Text(stash.relativeDate)
                                        .font(.system(size: 9.5))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                }
                                Text(stash.subject)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    stashMiniBtn(L10n("git.action.viewDiff")) {
                                        workspace.openGitStashDiff(stash)
                                    }
                                    stashMiniBtn(L10n("git.stash.apply")) {
                                        workspace.applyGitStash(stash, pop: false)
                                    }
                                    stashMiniBtn(L10n("git.stash.pop")) {
                                        workspace.applyGitStash(stash, pop: true)
                                    }
                                    Spacer()
                                    Button {
                                        workspace.dropGitStash(stash)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background).opacity(0.45)))
                            .padding(.horizontal, 6)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func stashMiniBtn(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.hoverBackground)))
        }
        .buttonStyle(.plain)
        .disabled(workspace.isGitOperationInProgress)
    }

    // MARK: Branch & Fetch Bar

    private var branchSyncBadge: String? {
        var parts: [String] = []
        if workspace.gitAheadCount > 0 {
            parts.append("↑\(workspace.gitAheadCount)")
        }
        if workspace.gitBehindCount > 0 {
            parts.append("↓\(workspace.gitBehindCount)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var primaryRemoteAction: (action: String, title: String, icon: String, variant: GitSplitPillVariant) {
        if workspace.gitAheadCount > 0 && workspace.gitBehindCount > 0 {
            return (
                action: "pull",
                title: "\(L10n("git.remote.pull")) (\(workspace.gitBehindCount))",
                icon: "arrow.down",
                variant: .accent
            )
        }
        if workspace.gitAheadCount > 0 {
            return (
                action: "push",
                title: "\(L10n("git.remote.push")) (\(workspace.gitAheadCount))",
                icon: "arrow.up",
                variant: .success
            )
        }
        if workspace.gitBehindCount > 0 {
            return (
                action: "pull",
                title: "\(L10n("git.remote.pull")) (\(workspace.gitBehindCount))",
                icon: "arrow.down",
                variant: .accent
            )
        }
        return (
            action: "fetch",
            title: L10n("git.remote.fetch"),
            icon: "arrow.clockwise",
            variant: .standard
        )
    }

    @ViewBuilder
    private var remoteFeedbackBanner: some View {
        let wf = workspace.gitWorkflow
        if let activeMsg = wf.activeRemoteOperationMessage {
            HStack(spacing: 6) {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 12, height: 12)
                Text(activeMsg)
                    .font(themeManager.uiSwiftUIFont(size: metaSize))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(2)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: ZedTheme.function).opacity(0.08))
            .overlay(alignment: .top) { ChromeHairline(opacity: 0.5) }
        } else if let err = wf.lastGitError {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                        .padding(.top, 1)
                    Text(err)
                        .font(themeManager.uiSwiftUIFont(size: metaSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Button {
                        wf.lastGitError = nil
                        wf.lastGitErrorDetail = nil
                        wf.lastGitErrorCategory = nil
                        showGitErrorDetail = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    if wf.lastGitErrorCategory == .nonFastForward {
                        Button(L10n("git.remote.fetch")) {
                            workspace.performGitRemoteAction("fetch")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: metaSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                        Button(L10n("git.remote.pull")) {
                            workspace.performGitRemoteAction("pull")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: metaSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    }

                    if let detail = wf.lastGitErrorDetail, !detail.isEmpty {
                        Button(L10n(showGitErrorDetail ? "git.feedback.hideDetails" : "git.feedback.showDetails")) {
                            showGitErrorDetail.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: metaSize))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

                        Button(L10n("git.feedback.copyDetails")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(detail, forType: .string)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: metaSize))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    }
                    Spacer()
                }

                if showGitErrorDetail, let detail = wf.lastGitErrorDetail, !detail.isEmpty {
                    ScrollView {
                        Text(detail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 90)
                    .padding(5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background).opacity(0.65)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: ZedTheme.attribute).opacity(0.11))
            .overlay(alignment: .top) {
                Rectangle().fill(Color(nsColor: ZedTheme.attribute).opacity(0.35)).frame(height: 1)
            }
        } else if let ok = wf.lastGitSuccess {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.string))
                Text(ok)
                    .font(themeManager.uiSwiftUIFont(size: metaSize))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    wf.lastGitSuccess = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: ZedTheme.string).opacity(0.09))
            .overlay(alignment: .top) {
                Rectangle().fill(Color(nsColor: ZedTheme.string).opacity(0.28)).frame(height: 1)
            }
        }
    }

    private var branchAndFetchBar: some View {
        let remotePrimary = primaryRemoteAction
        let pushTarget = workspace.gitPushTarget
        let targetDisplay = pushTarget?.displayTarget
        let pullMenuTitle = workspace.gitBehindCount > 0
            ? "\(L10n("git.remote.pull")) (\(workspace.gitBehindCount))"
            : L10n("git.remote.pull")
        let pushMenuTitle: String = {
            let base = workspace.gitAheadCount > 0
                ? "\(L10n("git.remote.push")) (\(workspace.gitAheadCount))"
                : L10n("git.remote.push")
            if let pushTarget, let targetDisplay {
                if pushTarget.willSetUpstream {
                    return L10n("git.push.menuSetUpstreamFormat", targetDisplay)
                }
                return "\(base) → \(targetDisplay)"
            }
            return base
        }()
        let pushButtonDisabled = remotePrimary.action == "push" && pushTarget != nil && !pushTarget!.canPushDirectly
        let primaryHelpText: String = {
            if remotePrimary.action == "push", let pushTarget {
                if let reasonKey = pushTarget.unavailableReasonKey {
                    return L10n(reasonKey)
                }
                if let targetDisplay {
                    if pushTarget.willSetUpstream {
                        return L10n("git.push.helpSetUpstreamFormat", workspace.gitAheadCount, targetDisplay)
                    }
                    return L10n("git.push.helpFormat", workspace.gitAheadCount, targetDisplay)
                }
            }
            return remotePrimary.title
        }()

        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Button {
                        workspace.toggleOverlay(.branchSwitcher)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: ThemeManager.iconSize(forFontSize: max(10.5, uiSize - 0.5), ratio: 1.08, minimum: 12)))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            Text(workspace.gitBranch)
                                .font(themeManager.uiSwiftUIFont(size: max(10.5, uiSize - 0.5), weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n("header.branch.help"))

                    if let branchSyncBadge {
                        Button {
                            showPushDetailsPopover.toggle()
                        } label: {
                            Text(branchSyncBadge)
                                .font(.system(size: badgeSize, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color(nsColor: workspace.gitAheadCount > 0 ? ZedTheme.string : ZedTheme.mutedText))
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help(L10n("git.push.detailsHelp"))
                    }
                }

                Button {
                    showPushDetailsPopover.toggle()
                } label: {
                    HStack(spacing: 3.5) {
                        if let pushTarget, let targetDisplay {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            Text(targetDisplay)
                                .font(.system(size: badgeSize, design: .monospaced))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if pushTarget.willSetUpstream {
                                Text(L10n("git.push.newUpstreamBadge"))
                                    .font(.system(size: max(8, badgeSize - 1), weight: .semibold, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.typeName))
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 0.5)
                                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(nsColor: ZedTheme.typeName).opacity(0.15)))
                            }
                        } else if let reasonKey = pushTarget?.unavailableReasonKey {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 9))
                                .foregroundColor(Color(nsColor: ZedTheme.typeName))
                            Text(L10n(reasonKey))
                                .font(.system(size: badgeSize))
                                .foregroundColor(Color(nsColor: ZedTheme.typeName))
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showPushDetailsPopover, arrowEdge: .top) {
                    pushTargetDetailsPopover
                }
                .help(pushTarget?.remoteURLDisplay ?? L10n("git.push.detailsHelp"))
            }

            Spacer(minLength: 4)

            splitPillButton(
                title: remotePrimary.title,
                leadingIcon: workspace.isGitOperationInProgress ? nil : remotePrimary.icon,
                isLoading: workspace.isGitOperationInProgress,
                variant: remotePrimary.variant,
                primaryAction: {
                    workspace.performGitRemoteAction(remotePrimary.action)
                },
                menuContent: {
                    Button(L10n("git.remote.fetchPrune")) {
                        workspace.performGitRemoteAction("fetch")
                    }
                    Button(pullMenuTitle) {
                        workspace.performGitRemoteAction("pull")
                    }
                    Button(pushMenuTitle) {
                        workspace.performGitRemoteAction("push")
                    }
                    .disabled(pushTarget != nil && !pushTarget!.canPushDirectly)
                    Divider()
                    Button(L10n("git.push.viewPendingCommits")) {
                        showPushDetailsPopover = true
                    }
                }
            )
            .opacity(pushButtonDisabled ? 0.65 : 1.0)
            .help(primaryHelpText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border))
                .frame(height: 1)
        }
    }

    private var pushTargetDetailsPopover: some View {
        let info = workspace.gitPushTarget
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n("git.push.detailsTitle"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Spacer()
                if let info, info.willSetUpstream {
                    Text("-u")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.16)))
                }
            }

            if let info {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(info.localBranch)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        Text(info.displayTarget ?? L10n(info.unavailableReasonKey ?? "git.push.noRemote"))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(nsColor: info.displayTarget != nil ? ZedTheme.function : ZedTheme.typeName))
                    }
                    if let url = info.remoteURLDisplay, !url.isEmpty {
                        Text(url)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if info.willSetUpstream {
                        Text(L10n("git.push.willSetUpstreamNote"))
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    } else if let reasonKey = info.unavailableReasonKey {
                        Text(L10n(reasonKey))
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    }
                }

                Divider()

                Text(L10n("git.push.pendingCommitsFormat", max(workspace.gitAheadCount, info.aheadCommits.count)))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

                if info.aheadCommits.isEmpty {
                    Text(L10n("git.push.noPendingCommits"))
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(info.aheadCommits) { commit in
                                Button {
                                    showPushDetailsPopover = false
                                    workspace.openGitCommitDiffInEditor(commitHash: commit.hash, shortHash: commit.shortHash)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(commit.shortHash)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.function))
                                        Text(commit.subject)
                                            .font(.system(size: 11))
                                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 4)
                                        Text(commit.relativeDate)
                                            .font(.system(size: 9.5))
                                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 3.5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                }
            } else {
                Text(L10n("git.push.noRemote"))
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
        }
        .padding(10)
        .frame(width: 290)
    }

    // MARK: Commit Editor & Action Bar

    private var commitEditorSection: some View {
        @Bindable var gitDraft = workspace.gitDraft
        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                CommitMessageEditorView(
                    text: Binding(
                        get: { gitDraft.commitMessage },
                        set: { workspace.updateCommitMessageDraft($0) }
                    ),
                    font: commitNSFont,
                    textColor: ZedTheme.primaryText,
                    cursorColor: ZedTheme.cursor,
                    onCommandReturn: {
                        workspace.commitGitChanges()
                    }
                )
                .padding(.leading, 4)
                .padding(.trailing, 28)
                .padding(.top, 2)
                .padding(.bottom, 2)

                if gitDraft.commitMessage.isEmpty {
                    Text(L10n("git.commit.placeholder"))
                        .font(commitFont)
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.leading, 13)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }

                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                isCommitExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: isCommitExpanded
                                  ? "arrow.down.right.and.arrow.up.left"
                                  : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 12.5))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(isCommitExpanded ? L10n("git.commit.collapseHelp") : L10n("git.commit.expandHelp"))
                    }
                    .padding(.top, 6)
                    .padding(.trailing, 10)
                }
            }
            .frame(height: isCommitExpanded ? 168 : 96)

            HStack(spacing: 8) {
                if gitDraft.isGeneratingCommitMessage {
                    ProgressView()
                        .scaleEffect(0.55)
                        .frame(width: 24, height: 22)
                        .help(L10n("git.commit.generateHelp"))
                } else {
                    ChromeGhostIconButton(
                        icon: "wand.and.stars",
                        iconSize: ThemeManager.iconSize(forFontSize: compactSize, ratio: 1.15, minimum: 13),
                        helpText: L10n("git.commit.generateHelp")
                    ) {
                        workspace.generateDraftCommitMessage()
                    }
                }

                Spacer()

                splitPillButton(
                    title: gitDraft.commitActionMode.localizedTitle,
                    isEmphasized: !gitDraft.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    menuHelpText: L10n("git.commit.optionsHelp"),
                    primaryAction: {
                        workspace.commitGitChanges()
                    },
                    menuContent: {
                        ForEach(GitCommitActionMode.allCases, id: \.self) { mode in
                            Button {
                                gitDraft.commitActionMode = mode
                            } label: {
                                HStack {
                                    Text(mode.localizedTitle)
                                    if gitDraft.commitActionMode == mode {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                )
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
            .padding(.top, 2)
        }
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color(nsColor: IslandGlassPalette.softPillFill)
                : Color(nsColor: ZedTheme.background)
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border))
                .frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border))
                .frame(height: 1)
        }
    }

    // MARK: Last Commit Footer

    private var lastCommitBar: some View {
        HStack(spacing: 8) {
            Button {
                if !workspace.lastCommitShortHash.isEmpty {
                    workspace.openGitCommitDiffInEditor(
                        commitHash: "HEAD",
                        shortHash: workspace.lastCommitShortHash
                    )
                }
            } label: {
                Text(workspace.lastCommitSubject.isEmpty ? L10n("git.history.empty") : workspace.lastCommitSubject)
                    .font(themeManager.uiSwiftUIFont(size: compactSize))
                    .foregroundColor(
                        Color(nsColor: workspace.lastCommitSubject.isEmpty ? ZedTheme.mutedText : ZedTheme.primaryText)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .buttonStyle(.plain)
            .disabled(workspace.lastCommitShortHash.isEmpty)
            .help(workspace.lastCommitShortHash.isEmpty ? "" : L10n("git.commit.viewLastHelpFormat", workspace.lastCommitShortHash))

            Spacer()

            Button {
                workspace.uncommitLastGitCommit()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 13))
                    .foregroundColor(
                        Color(nsColor: workspace.lastCommitShortHash.isEmpty ? ZedTheme.mutedText : ZedTheme.secondaryText)
                    )
            }
            .buttonStyle(.plain)
            .disabled(workspace.lastCommitShortHash.isEmpty)
            .help(L10n("git.commit.undoLastHelp"))

            Button {
                if !workspace.lastCommitShortHash.isEmpty {
                    workspace.openGitCommitDiffInEditor(
                        commitHash: "HEAD",
                        shortHash: workspace.lastCommitShortHash
                    )
                }
            } label: {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 13))
                    .foregroundColor(
                        Color(nsColor: workspace.lastCommitShortHash.isEmpty ? ZedTheme.mutedText : ZedTheme.secondaryText)
                    )
            }
            .buttonStyle(.plain)
            .disabled(workspace.lastCommitShortHash.isEmpty)
            .help(L10n("git.commit.showLastDiffHelp"))
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color.clear
                : Color(nsColor: ZedTheme.sidebarBackground)
        )
    }

    // MARK: Shared Split Pill Button

    private func splitPillButton<MenuItems: View>(
        title: String,
        leadingIcon: String? = nil,
        isLoading: Bool = false,
        isEmphasized: Bool = false,
        variant: GitSplitPillVariant? = nil,
        menuHelpText: String? = nil,
        primaryAction: @escaping () -> Void,
        @ViewBuilder menuContent: () -> MenuItems
    ) -> some View {
        GitSplitPillButton(
            title: title,
            leadingIcon: leadingIcon,
            fontSize: compactSize,
            isLoading: isLoading,
            variant: variant ?? (isEmphasized ? .accent : .standard),
            menuHelpText: menuHelpText,
            primaryAction: primaryAction,
            menuContent: menuContent()
        )
    }
}

private enum GitSplitPillVariant {
    case standard
    case accent
    case success
}

private struct GitSplitPillButton<MenuItems: View>: View {
    let title: String
    let leadingIcon: String?
    let fontSize: CGFloat
    let isLoading: Bool
    let variant: GitSplitPillVariant
    let menuHelpText: String?
    let primaryAction: () -> Void
    let menuContent: MenuItems

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isPrimaryHovered = false
    @State private var isMenuHovered = false

    private var foregroundColor: Color {
        switch variant {
        case .standard:
            return Color(nsColor: ZedTheme.primaryText)
        case .accent:
            return Color(nsColor: ZedTheme.pillText)
        case .success:
            return Color.white.opacity(ZedTheme.isDark ? 0.96 : 1.0)
        }
    }

    private var chevronColor: Color {
        switch variant {
        case .standard:
            return Color(nsColor: ZedTheme.secondaryText)
        case .accent:
            return Color(nsColor: ZedTheme.pillText)
        case .success:
            return Color.white.opacity(ZedTheme.isDark ? 0.88 : 0.94)
        }
    }

    private var dividerColor: Color {
        switch variant {
        case .standard, .accent:
            return Color(nsColor: ZedTheme.border)
        case .success:
            return Color.white.opacity(ZedTheme.isDark ? 0.22 : 0.26)
        }
    }

    private var borderColor: Color {
        switch variant {
        case .standard, .accent:
            return Color(nsColor: ZedTheme.border)
        case .success:
            return ZedTheme.isDark
                ? Color.white.opacity(0.14)
                : Color(red: 0.09, green: 0.41, blue: 0.19).opacity(0.75)
        }
    }

    private var hoverOverlayColor: Color {
        switch variant {
        case .standard:
            return Color(nsColor: ZedTheme.primaryText).opacity(ZedTheme.isDark ? 0.07 : 0.05)
        case .accent:
            return Color(nsColor: ZedTheme.pillText).opacity(ZedTheme.isDark ? 0.10 : 0.06)
        case .success:
            return ZedTheme.isDark
                ? Color.white.opacity(0.11)
                : Color.black.opacity(0.08)
        }
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        HStack(spacing: 0) {
            Button(action: primaryAction) {
                HStack(spacing: 4.5) {
                    if isLoading {
                        ProgressView()
                            .scaleEffect(0.45)
                            .frame(width: 11, height: 11)
                            .colorScheme(variant == .success ? .dark : (ZedTheme.isDark ? .dark : .light))
                    } else if let leadingIcon {
                        Image(systemName: leadingIcon)
                            .font(.system(size: 11.5, weight: variant == .success ? .semibold : .medium))
                    }
                    Text(title)
                        .font(themeManager.uiSwiftUIFont(size: fontSize, weight: variant == .success ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundColor(foregroundColor)
                .padding(.horizontal, variant == .success ? 8.5 : 7.5)
                .padding(.vertical, 4)
                .background(isPrimaryHovered && !isLoading ? hoverOverlayColor : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .fixedSize()
            .onHover { isPrimaryHovered = $0 }

            Rectangle()
                .fill(dividerColor)
                .frame(width: 1, height: variant == .success ? 15 : 17)

            Menu {
                menuContent
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(chevronColor)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 5.5)
                    .background(isMenuHovered && !isLoading ? hoverOverlayColor : Color.clear)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(isLoading)
            .fixedSize()
            .onHover { isMenuHovered = $0 }
            .help(menuHelpText ?? "")
        }
        .background(backgroundFill(shape: shape))
        .clipShape(shape)
        .overlay(
            shape.stroke(borderColor, lineWidth: 1)
        )
        .overlay(alignment: .top) {
            if variant == .success {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(ZedTheme.isDark ? 0.16 : 0.24), Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 1
                    )
                    .padding(0.5)
                    .allowsHitTesting(false)
            }
        }
        .shadow(
            color: variant == .success
                ? (ZedTheme.isDark
                    ? Color.black.opacity(0.28)
                    : Color(red: 0.10, green: 0.42, blue: 0.20).opacity(0.20))
                : Color.clear,
            radius: variant == .success ? 2 : 0,
            x: 0,
            y: variant == .success ? 1 : 0
        )
        .animation(.easeOut(duration: 0.12), value: isPrimaryHovered)
        .animation(.easeOut(duration: 0.12), value: isMenuHovered)
    }

    @ViewBuilder
    private func backgroundFill(shape: RoundedRectangle) -> some View {
        switch variant {
        case .standard:
            shape.fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.85))
        case .accent:
            shape.fill(Color(nsColor: ZedTheme.pillBackground).opacity(0.88))
        case .success:
            shape.fill(
                LinearGradient(
                    colors: ZedTheme.isDark
                        ? [
                            Color(red: 0.15, green: 0.56, blue: 0.24),
                            Color(red: 0.13, green: 0.49, blue: 0.20)
                        ]
                        : [
                            Color(red: 0.14, green: 0.55, blue: 0.25),
                            Color(red: 0.11, green: 0.49, blue: 0.21)
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

// MARK: - Git Changed File Row

private struct GitChangedFileRowView: View {
    let item: GitChangedFileItem
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var statusColor: NSColor {
        switch item.displayStatus {
        case "A", "?": return ZedTheme.string
        case "D", "!": return ZedTheme.attribute
        case "R": return ZedTheme.function
        default: return ZedTheme.typeName
        }
    }

    private var checkboxIcon: String {
        if item.isStaged && !item.hasUnstagedChanges {
            return "checkmark.square.fill"
        } else if item.isStaged && item.hasUnstagedChanges {
            return "minus.square.fill"
        }
        return "square"
    }

    private var checkboxColor: NSColor {
        if item.isStaged && !item.hasUnstagedChanges {
            return ZedTheme.function
        } else if item.isStaged && item.hasUnstagedChanges {
            return ZedTheme.typeName
        }
        return ZedTheme.mutedText
    }

    private var directoryPart: String? {
        let dir = (item.relativePath as NSString).deletingLastPathComponent
        return dir.isEmpty ? nil : dir
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        HStack(spacing: 6) {
            Button {
                workspace.toggleStageGitFile(item)
            } label: {
                Image(systemName: checkboxIcon)
                    .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiFontSize, ratio: 1.08, minimum: 13)))
                    .foregroundColor(Color(nsColor: checkboxColor))
            }
            .buttonStyle(.plain)
            .help(item.isStaged && !item.hasUnstagedChanges ? L10n("git.file.unstage") : L10n("git.file.stage"))

            HStack(spacing: 5) {
                Text(item.fileName)
                    .font(themeManager.uiSwiftUIFont(size: themeManager.uiFontSize))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)

                if let dir = directoryPart {
                    Text(dir)
                        .font(themeManager.uiSwiftUIFont(size: max(9.5, themeManager.uiFontSize - 2)))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 5) {
                    if item.displayStatus != "D" {
                        Button {
                            workspace.openFile(url: item.url)
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 12.5))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        }
                        .buttonStyle(.plain)
                        .help(L10n("git.file.open"))
                    }

                    Button {
                        workspace.discardGitFileChanges(item)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(nsColor: ZedTheme.attribute))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("git.file.discard"))
                }
            }

            Text(item.displayStatus)
                .font(.system(size: max(9.5, themeManager.uiFontSize - 2), weight: .bold, design: .monospaced))
                .foregroundColor(Color(nsColor: statusColor))
                .frame(minWidth: 14, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                .padding(.horizontal, 4)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            workspace.openGitDiffInEditor(for: item)
        }
        .contextMenu {
            Button(L10n("git.action.viewDiff")) {
                workspace.openGitDiffInEditor(for: item)
            }
            if item.displayStatus != "D" {
                Button(L10n("git.file.open")) {
                    workspace.openFile(url: item.url)
                }
            }
            Divider()
            if item.hasUnstagedChanges || item.isUntracked {
                Button(L10n("git.file.stage")) {
                    workspace.stageGitFile(item)
                }
            }
            if item.isStaged {
                Button(L10n("git.file.unstage")) {
                    workspace.unstageGitFile(item)
                }
            }
            Divider()
            Button(L10n("git.file.discardEllipsis"), role: .destructive) {
                workspace.discardGitFileChanges(item)
            }
        }
    }
}

// MARK: - Git Commit History Row

private struct GitCommitHistoryRowView: View {
    let commit: GitCommitLogItem
    let isExpanded: Bool
    let onTap: () -> Void
    let onToggleFiles: () -> Void
    let onCopyHash: () -> Void
    let onCopyMessage: () -> Void
    let onCreateBranchHere: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let uiSize = themeManager.uiFontSize
        let metaSize = max(9.5, uiSize - 2)
        let badgeSize = max(9, uiSize - 2.5)
        HStack(alignment: .top, spacing: 4) {
            Button(action: onToggleFiles) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 12, height: 16)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(commit.subject)
                        .font(themeManager.uiSwiftUIFont(size: uiSize, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        Text(commit.shortHash)
                            .font(.system(size: badgeSize, weight: .semibold, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.pillText))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(nsColor: ZedTheme.pillBackground))
                            )

                        Text(commit.author)
                            .font(themeManager.uiSwiftUIFont(size: metaSize))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .lineLimit(1)

                        Spacer()

                        Text(commit.relativeDate)
                            .font(themeManager.uiSwiftUIFont(size: metaSize))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                .padding(.horizontal, 4)
        )
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(L10n("git.action.viewDiff"), action: onTap)
            Button(L10n("git.history.toggleFiles"), action: onToggleFiles)
            Divider()
            Button(L10n("git.history.copyHash"), action: onCopyHash)
            Button(L10n("git.history.copyMessage"), action: onCopyMessage)
            Divider()
            Button(L10n("git.branch.createFromCommit"), action: onCreateBranchHere)
        }
    }
}

// MARK: - AppKit Scrollbar Suppression & Native Commit Editor

private struct OverlayScrollConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> EnclosingScrollConfigurerView {
        EnclosingScrollConfigurerView()
    }

    func updateNSView(_ nsView: EnclosingScrollConfigurerView, context: Context) {
        nsView.configureEnclosingScrollView()
    }

    final class EnclosingScrollConfigurerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureEnclosingScrollView()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            configureEnclosingScrollView()
        }

        func configureEnclosingScrollView() {
            DispatchQueue.main.async { [weak self] in
                guard let scrollView = self?.enclosingScrollView else { return }
                scrollView.hasVerticalScroller = false
                scrollView.hasHorizontalScroller = false
                scrollView.scrollerStyle = .overlay
                scrollView.autohidesScrollers = true
                scrollView.drawsBackground = false
            }
        }
    }
}

private final class CommitNSTextView: NSTextView {
    var onCommandReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command] && (event.keyCode == 36 || event.keyCode == 76) {
            onCommandReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

private struct CommitMessageEditorView: NSViewRepresentable {
    @Binding var text: String
    let font: NSFont
    let textColor: NSColor
    let cursorColor: NSColor
    let onCommandReturn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = CommitNSTextView()
        textView.delegate = context.coordinator
        textView.onCommandReturn = onCommandReturn
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 4
        textView.textContainerInset = NSSize(width: 5, height: 6)
        textView.font = font
        textView.textColor = textColor
        textView.insertionPointColor = cursorColor
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: textColor
        ]
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.onCommandReturn = onCommandReturn
        if !context.coordinator.isUpdatingFromAppKit && textView.string != text {
            textView.string = text
        }
        if textView.font != font {
            textView.font = font
        }
        if textView.textColor != textColor {
            textView.textColor = textColor
        }
        if textView.insertionPointColor != cursorColor {
            textView.insertionPointColor = cursorColor
        }
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: textColor
        ]
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSScrollView,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width ?? 240,
            height: proposal.height ?? 90
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommitMessageEditorView
        weak var textView: CommitNSTextView?
        var isUpdatingFromAppKit = false

        init(_ parent: CommitMessageEditorView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            isUpdatingFromAppKit = true
            parent.text = textView.string
            isUpdatingFromAppKit = false
        }
    }
}
