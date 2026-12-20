import AppKit
import SwiftUI

struct GlobalSearchView: View {
    private struct FileSearchGroup: Identifiable {
        var id: String { url.standardized.path }
        let url: URL
        let relativePath: String
        let matches: [SearchMatch]
    }

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @FocusState private var isSearchFocused: Bool
    @State private var showFileFilters = false
    @State private var showHistoryPopover = false
    @State private var collapsedFilePaths: Set<String> = []
    @State private var keyMonitor: Any?

    private var groupedResults: [FileSearchGroup] {
        var order: [String] = []
        var map: [String: (url: URL, rel: String, matches: [SearchMatch])] = [:]
        for match in workspace.searchResults {
            let key = match.url.standardized.path
            if map[key] == nil {
                order.append(key)
                map[key] = (match.url, match.relativePath, [match])
            } else {
                map[key]?.matches.append(match)
            }
        }
        return order.compactMap { key in
            guard let item = map[key] else { return nil }
            return FileSearchGroup(url: item.url, relativePath: item.rel, matches: item.matches)
        }
    }

    private var visibleOrderedMatches: [SearchMatch] {
        groupedResults.flatMap { group in
            collapsedFilePaths.contains(group.id) ? [] : group.matches
        }
    }

    var body: some View {
        @Bindable var searchState = workspace.searchState
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                // Scope Row
                scopeRow(searchState: searchState)

                if let task = searchState.replaceTask {
                    HStack {
                        ProgressView(value: searchState.replaceProgress)
                            .accessibilityLabel(L10n("search.replacePreview.title"))
                        Button(L10n("common.cancel")) { task.cancel() }
                    }
                }

                // Search Query Row + Toggle Replace & History
                HStack(spacing: 5) {
                    Button {
                        searchState.isGlobalReplaceExpanded.toggle()
                    } label: {
                        Image(systemName: searchState.isGlobalReplaceExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .frame(width: 14, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(L10n("find.toggleReplaceHelp"))

                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12)))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                        TextField(L10n("search.placeholder"), text: $searchState.searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .focused($isSearchFocused)
                            .onSubmit {
                                if let selectedID = searchState.selectedMatchID,
                                   let match = workspace.searchResults.first(where: { $0.id == selectedID }) {
                                    workspace.openSearchMatch(match, inSideSplit: false)
                                } else {
                                    workspace.performGlobalSearch(debounceMs: 0)
                                }
                            }
                            .onChange(of: searchState.searchQuery) { _, _ in
                                workspace.performGlobalSearch()
                            }

                        if !searchState.searchQuery.isEmpty {
                            Button {
                                searchState.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            workspace.loadSearchHistoryForCurrentProject()
                            showHistoryPopover.toggle()
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11.5))
                                .foregroundColor(Color(nsColor: searchState.historyEntries.isEmpty ? ZedTheme.mutedText : ZedTheme.secondaryText))
                        }
                        .buttonStyle(.plain)
                        .help(L10n("search.history.help"))
                        .popover(isPresented: $showHistoryPopover, arrowEdge: .bottom) {
                            searchHistoryPopover
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background)
                    )
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(
                                Color(nsColor: searchState.searchRegexError != nil
                                      ? ZedTheme.attribute
                                      : (themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border)),
                                lineWidth: 1
                            )
                    )
                }

                // Replace Input Row
                if searchState.isGlobalReplaceExpanded {
                    HStack(spacing: 5) {
                        Spacer().frame(width: 14)

                        TextField(L10n("find.replacePlaceholder"), text: $searchState.globalReplaceQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(
                                Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background)
                            )
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border),
                                        lineWidth: 1
                                    )
                            )

                        Button {
                            workspace.startReplace(.preview)
                        } label: {
                            Image(systemName: "eye")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .frame(width: 24, height: 26)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background))
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(searchState.replaceTask != nil || searchState.isSearching || searchState.searchResults.isEmpty)
                        .opacity((searchState.isSearching || searchState.searchResults.isEmpty) ? 0.45 : 1)
                        .help(L10n("search.replacePreview.buttonHelp"))

                        Button {
                            workspace.startReplace(.all)
                        } label: {
                            Image(systemName: "arrow.2.squarepath")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.pillText))
                                .frame(width: 26, height: 26)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.pillBackground)))
                        }
                        .buttonStyle(.plain)
                        .disabled(searchState.replaceTask != nil || searchState.isSearching || searchState.searchResults.isEmpty)
                        .opacity((searchState.isSearching || searchState.searchResults.isEmpty) ? 0.45 : 1)
                        .help(L10n("search.replaceAll.help"))
                    }
                }

                // Option Toggles (Aa / Whole Word / Regex / File Globs)
                HStack(spacing: 4) {
                    optionPill("Aa", active: searchState.searchCaseSensitive, help: L10n("find.caseSensitiveHelp")) {
                        searchState.searchCaseSensitive.toggle()
                        workspace.performGlobalSearch(debounceMs: 0)
                    }
                    optionPill("W", active: searchState.searchWholeWord, help: L10n("search.wholeWordHelp")) {
                        searchState.searchWholeWord.toggle()
                        workspace.performGlobalSearch(debounceMs: 0)
                    }
                    optionPill(".*", active: searchState.searchUseRegex, help: L10n("find.regexHelp")) {
                        searchState.searchUseRegex.toggle()
                        workspace.performGlobalSearch(debounceMs: 0)
                    }

                    Spacer()

                    Button {
                        showFileFilters.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.system(size: 11, weight: .semibold))
                            Text(L10n("search.filesFilter"))
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(
                            Color(nsColor: (showFileFilters || !searchState.searchIncludeGlob.isEmpty || !searchState.searchExcludeGlob.isEmpty || !searchState.respectGitIgnore || searchState.includeHidden || searchState.includeExcluded)
                                  ? ZedTheme.function
                                  : ZedTheme.mutedText)
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background))
                        )
                    }
                    .buttonStyle(.plain)
                }

                if showFileFilters {
                    VStack(spacing: 4) {
                        filterField(
                            placeholder: L10n("search.includePlaceholder"),
                            text: $searchState.searchIncludeGlob
                        )
                        filterField(
                            placeholder: L10n("search.excludePlaceholder"),
                            text: $searchState.searchExcludeGlob
                        )
                        HStack(spacing: 6) {
                            filterToggleChip(
                                title: ".gitignore",
                                active: searchState.respectGitIgnore,
                                help: L10n("search.filter.gitignoreHelp")
                            ) {
                                searchState.respectGitIgnore.toggle()
                                workspace.performGlobalSearch(debounceMs: 0)
                            }
                            filterToggleChip(
                                title: L10n("search.filter.hidden"),
                                active: searchState.includeHidden,
                                help: L10n("search.filter.hiddenHelp")
                            ) {
                                searchState.includeHidden.toggle()
                                workspace.performGlobalSearch(debounceMs: 0)
                            }
                            filterToggleChip(
                                title: L10n("search.filter.excluded"),
                                active: searchState.includeExcluded,
                                help: L10n("search.filter.excludedHelp")
                            ) {
                                searchState.includeExcluded.toggle()
                                workspace.performGlobalSearch(debounceMs: 0)
                            }
                            Spacer()
                        }
                    }
                }

                // Status Summary Row + Actions (Prev/Next/Expand/Collapse/Cancel)
                statusSummaryRow(searchState: searchState)
            }
            .padding(10)

            Divider()
                .overlay(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border))

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groupedResults) { group in
                            let isCollapsed = collapsedFilePaths.contains(group.id)
                            fileGroupHeader(group: group, isCollapsed: isCollapsed)

                            if !isCollapsed {
                                ForEach(group.matches) { match in
                                    let isSelected = searchState.selectedMatchID == match.id
                                    SearchMatchRow(
                                        match: match,
                                        isSelected: isSelected,
                                        onTap: {
                                            workspace.openSearchMatch(match, inSideSplit: false)
                                        },
                                        onOpenToSide: {
                                            workspace.openSearchMatch(match, inSideSplit: true)
                                        },
                                        onCopyMatchText: {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(match.linePreview, forType: .string)
                                        },
                                        onCopyPath: {
                                            workspace.copyPathToPasteboard(match.url, relative: false)
                                        },
                                        onCopyRelativePath: {
                                            workspace.copyPathToPasteboard(match.url, relative: true)
                                        }
                                    )
                                    .id(match.id)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: searchState.selectedMatchID) { _, newID in
                    if let newID {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .onAppear {
            workspace.loadSearchHistoryForCurrentProject()
            requestFocus()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: workspace.rootURL) { _, _ in
            workspace.loadSearchHistoryForCurrentProject()
            collapsedFilePaths.removeAll()
        }
        .onChange(of: searchState.searchFocusNonce) { _, _ in
            requestFocus()
        }
        .sheet(isPresented: $searchState.isReplacePreviewVisible, onDismiss: { searchState.activeReplacePlan = nil }) {
            if let plan = searchState.activeReplacePlan {
                ReplacePreviewSheetView(workspace: workspace, initialPlan: plan)
            }
        }
    }

    private func scopeRow(searchState: GlobalSearchState) -> some View {
        HStack(spacing: 4) {
            scopeButton(L10n("search.scope.workspace"), active: searchState.searchScope == .workspace) {
                workspace.searchState.searchScope = .workspace
                workspace.performGlobalSearch(debounceMs: 0)
            }
            scopeButton(L10n("search.scope.openFiles"), active: searchState.searchScope == .openFiles) {
                workspace.searchState.searchScope = .openFiles
                workspace.performGlobalSearch(debounceMs: 0)
            }
            if case .folder(let folderURL) = searchState.searchScope {
                HStack(spacing: 3) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 9.5))
                    Text(folderURL.lastPathComponent)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Button {
                        workspace.searchState.searchScope = .workspace
                        workspace.performGlobalSearch(debounceMs: 0)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                .foregroundColor(Color(nsColor: ZedTheme.pillText))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
            }
            Spacer()
        }
    }

    private func scopeButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: active ? .semibold : .regular))
                .foregroundColor(Color(nsColor: active ? ZedTheme.pillText : ZedTheme.mutedText))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(active ? Color(nsColor: ZedTheme.pillBackground) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func statusSummaryRow(searchState: GlobalSearchState) -> some View {
        HStack(spacing: 5) {
            if let err = searchState.searchRegexError {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                    .lineLimit(1)
            } else if searchState.isSearching {
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 12, height: 12)
                Text(L10n("search.searching"))
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Button(L10n("common.cancel")) {
                    workspace.cancelGlobalSearch()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.attribute))
            } else if searchState.status == .cancelled {
                Text(L10n("search.status.cancelled"))
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            } else if case .failed(let msg) = searchState.status {
                Text(L10n("search.status.failedFormat", msg))
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                    .lineLimit(1)
            } else if !searchState.searchQuery.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    if searchState.searchResults.isEmpty {
                        Text(L10n("search.status.noResults"))
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    } else {
                        Text(L10n(
                            "search.matchesLinesFilesFormat",
                            searchState.totalOccurrenceCount,
                            searchState.searchResults.count,
                            groupedResults.count
                        ))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    if searchState.isResultTruncated {
                        Text(L10n("search.resultsTruncated"))
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    }
                }
            } else {
                Text(L10n("search.hint"))
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }

            Spacer()

            if !groupedResults.isEmpty {
                miniIconButton("chevron.up", help: L10n("search.prevResult")) {
                    workspace.selectPreviousSearchResult()
                }
                miniIconButton("chevron.down", help: L10n("search.nextResult")) {
                    workspace.selectNextSearchResult()
                }
                miniIconButton("arrow.up.and.down.square", help: L10n("search.expandAll")) {
                    collapsedFilePaths.removeAll()
                }
                miniIconButton("arrow.down.right.and.arrow.up.left", help: L10n("search.collapseAll")) {
                    collapsedFilePaths = Set(groupedResults.map(\.id))
                }
            }
        }
    }

    private func miniIconButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var searchHistoryPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n("search.history.title"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Spacer()
                if !workspace.searchState.historyEntries.isEmpty {
                    Button(L10n("search.history.clear")) {
                        workspace.clearSearchHistory()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                }
            }
            Divider()
            if workspace.searchState.historyEntries.isEmpty {
                Text(L10n("search.history.empty"))
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(workspace.searchState.historyEntries) { entry in
                            HStack(spacing: 6) {
                                Button {
                                    workspace.applySearchHistoryEntry(entry)
                                    showHistoryPopover = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.query)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                            .lineLimit(1)
                                        if !entry.replaceQuery.isEmpty {
                                            Text("→ \(entry.replaceQuery)")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.string))
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    workspace.deleteSearchHistoryEntry(id: entry.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 260)
    }

    private func fileGroupHeader(group: FileSearchGroup, isCollapsed: Bool) -> some View {
        let lang = CodeLanguage.detect(from: group.url)
        return HStack(spacing: 5) {
            Button {
                if isCollapsed {
                    collapsedFilePaths.remove(group.id)
                } else {
                    collapsedFilePaths.insert(group.id)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 0.85, minimum: 10), weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: 12)

                    Image(systemName: lang.iconName)
                        .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12)))
                        .foregroundColor(Color(nsColor: lang.iconColor))

                    Text(group.relativePath)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.head)

                    Spacer(minLength: 4)

                    Text("\(group.matches.count)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color(nsColor: ZedTheme.hoverBackground)))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if workspace.isGlobalReplaceExpanded {
                let isStale = workspace.searchState.isSearching
                    || workspace.searchState.lastCompletedSearch?.query != workspace.searchQuery
                    || workspace.searchState.lastCompletedSearch?.options != workspace.currentSearchOptions
                Button {
                    workspace.startReplace(.file(group.url))
                } label: {
                    Image(systemName: "arrow.2.squarepath")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(isStale || workspace.searchState.replaceTask != nil)
                .opacity(isStale ? 0.45 : 1)
                .help(L10n("search.replaceFileHelp"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color(nsColor: IslandGlassPalette.softPillFill)
                : Color(nsColor: ZedTheme.tabBarBackground).opacity(0.65)
        )
    }

    private func optionPill(_ label: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(Color(nsColor: active ? ZedTheme.pillText : ZedTheme.secondaryText))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: active ? ZedTheme.pillBackground : (themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: active ? ZedTheme.cursor.withAlphaComponent(0.7) : (themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border)), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func filterToggleChip(title: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: active ? .semibold : .regular, design: .monospaced))
                .foregroundColor(Color(nsColor: active ? ZedTheme.pillText : ZedTheme.mutedText))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(active ? Color(nsColor: ZedTheme.pillBackground) : Color(nsColor: ZedTheme.background))
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func filterField(placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.softPillFill : ZedTheme.background)
            )
            .cornerRadius(5)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color(nsColor: themeManager.windowLayoutStyle == .floatingIslands ? IslandGlassPalette.hairlineSeparator : ZedTheme.border), lineWidth: 1)
            )
            .onSubmit {
                workspace.performGlobalSearch(debounceMs: 0)
            }
            .onChange(of: text.wrappedValue) { _, _ in
                workspace.performGlobalSearch(debounceMs: 220)
            }
    }

    private func requestFocus() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            isSearchFocused = true
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isSearchFocused,
                  workspace.sidebarMode == .search,
                  workspace.isSidebarVisible,
                  event.window === workspace.hostWindow,
                  NSApp.modalWindow == nil,
                  workspace.activeOverlay == .none,
                  !SwitcherKeyboardSupport.hasActiveMarkedText() else {
                return event
            }
            let items = visibleOrderedMatches
            guard !items.isEmpty else { return event }
            if event.keyCode == 125 { // Down
                if let currentID = workspace.searchState.selectedMatchID,
                   let idx = items.firstIndex(where: { $0.id == currentID }) {
                    workspace.searchState.selectedMatchID = items[(idx + 1) % items.count].id
                } else {
                    workspace.searchState.selectedMatchID = items[0].id
                }
                return nil
            }
            if event.keyCode == 126 { // Up
                if let currentID = workspace.searchState.selectedMatchID,
                   let idx = items.firstIndex(where: { $0.id == currentID }) {
                    workspace.searchState.selectedMatchID = items[(idx - 1 + items.count) % items.count].id
                } else {
                    workspace.searchState.selectedMatchID = items[items.count - 1].id
                }
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

enum SearchMatchPreviewFormatter: Sendable {
    struct CroppedPreview: Equatable, Sendable {
        let text: String
        let matchRange: NSRange?
    }

    /// Trims long leading text when a match starts far into a line so narrow sidebars still show the hit.
    static func croppedPreview(
        line: String,
        matchRange: NSRange?,
        leadingThreshold: Int = 28,
        keptLeadingChars: Int = 20
    ) -> CroppedPreview {
        guard let matchRange, matchRange.location != NSNotFound, matchRange.length > 0 else {
            return CroppedPreview(text: line, matchRange: matchRange)
        }
        let ns = line as NSString
        guard matchRange.location > leadingThreshold, matchRange.location + matchRange.length <= ns.length else {
            return CroppedPreview(text: line, matchRange: matchRange)
        }
        let rawStart = max(0, matchRange.location - keptLeadingChars)
        let safeRange = ns.rangeOfComposedCharacterSequence(at: rawStart)
        let cutStart = safeRange.location
        guard cutStart > 0 else {
            return CroppedPreview(text: line, matchRange: matchRange)
        }
        let prefix = "…"
        let suffix = ns.substring(from: cutStart)
        let shifted = NSRange(location: (matchRange.location - cutStart) + (prefix as NSString).length, length: matchRange.length)
        return CroppedPreview(text: prefix + suffix, matchRange: shifted)
    }
}

private struct SearchMatchRow: View {
    let match: SearchMatch
    let isSelected: Bool
    let onTap: () -> Void
    let onOpenToSide: () -> Void
    let onCopyMatchText: () -> Void
    let onCopyPath: () -> Void
    let onCopyRelativePath: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var highlightedPreview: AttributedString {
        let cropped = SearchMatchPreviewFormatter.croppedPreview(
            line: match.linePreview,
            matchRange: match.previewMatchRange
        )
        var attr = AttributedString(cropped.text)
        attr.foregroundColor = Color(nsColor: ZedTheme.secondaryText)
        if let nsRange = cropped.matchRange,
           let range = Range(nsRange, in: cropped.text),
           let lower = AttributedString.Index(range.lowerBound, within: attr),
           let upper = AttributedString.Index(range.upperBound, within: attr) {
            attr[lower..<upper].backgroundColor = Color(nsColor: ZedTheme.typeName).opacity(0.30)
            attr[lower..<upper].foregroundColor = Color(nsColor: ZedTheme.primaryText)
        }
        return attr
    }

    private var contextHelp: String {
        var lines: [String] = []
        lines.append(contentsOf: match.contextBefore)
        lines.append("▸ \(match.linePreview)")
        lines.append(contentsOf: match.contextAfter)
        return lines.joined(separator: "\n")
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Text("\(match.lineNumber)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.number))
                    .frame(minWidth: 28, alignment: .trailing)

                Text(highlightedPreview)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if match.isMemoryContent {
                    Text(L10n("search.badge.memory"))
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.18)))
                }
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? Color(nsColor: ZedTheme.selectionBackground)
                    : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .help(contextHelp)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(L10n("explorer.context.open"), action: onTap)
            Button(L10n("tab.context.openToSide"), action: onOpenToSide)
            Divider()
            Button(L10n("search.context.copyMatch"), action: onCopyMatchText)
            Button(L10n("explorer.context.copyPath"), action: onCopyPath)
            Button(L10n("explorer.context.copyRelativePath"), action: onCopyRelativePath)
        }
    }
}
