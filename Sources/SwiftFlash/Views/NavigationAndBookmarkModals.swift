import AppKit
import SwiftUI

// MARK: - Control+Tab MRU Tab Switcher Overlay

struct TabSwitcherOverlayView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    let state: TabSwitcherState

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.28 : 0.14)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.cancelTabSwitcher()
                }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    Text(L10n("tabSwitcher.title"))
                        .font(themeManager.uiSwiftUIFont(size: 12, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    Spacer()
                    Text("⌃Tab")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color(nsColor: ZedTheme.background))
                        .cornerRadius(4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Divider().overlay(Color(nsColor: ZedTheme.border))

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(state.candidates.enumerated()), id: \.element.id) { idx, item in
                                let isSelected = idx == state.selectedIndex
                                let isCurrent = item.id == state.originalTabID
                                let rowIconName = item.isTerminalTool ? "terminal.fill" : (item.isMarkdownPreview ? "eye" : (item.isPinnedSearchResult ? "pin" : item.language.iconName))
                                let rowIconColor: NSColor = (item.isTerminalTool || item.isMarkdownPreview || item.isPinnedSearchResult) ? ZedTheme.function : item.language.iconColor
                                Button {
                                    workspace.commitTabSwitcher(overrideTabID: item.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: rowIconName)
                                            .font(.system(size: 12.5))
                                            .foregroundColor(Color(nsColor: rowIconColor))
                                            .frame(width: 16)

                                        if item.isPinned {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 9))
                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                        }

                                        Text(item.title)
                                            .font(themeManager.uiSwiftUIFont(size: 12.5, weight: isSelected ? .semibold : .regular))
                                            .italic(item.isPreview)
                                            .foregroundColor(Color(nsColor: isSelected ? ZedTheme.primaryText : ZedTheme.secondaryText))
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        if let disambiguator = item.disambiguatingPath, !disambiguator.isEmpty {
                                            Text(disambiguator)
                                                .font(themeManager.uiSwiftUIFont(size: 11))
                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                .lineLimit(1)
                                                .truncationMode(.head)
                                        }

                                        Spacer(minLength: 8)

                                        if isCurrent {
                                            Text(L10n("tabSwitcher.current"))
                                                .font(.system(size: 10))
                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                        }

                                        if item.isDirty {
                                            Circle()
                                                .fill(Color(nsColor: ZedTheme.typeName))
                                                .frame(width: 6.5, height: 6.5)
                                                .help(L10n("tabSwitcher.modified"))
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                                .id(idx)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 340)
                    .onAppear {
                        proxy.scrollTo(state.selectedIndex, anchor: .center)
                    }
                    .onChange(of: state.selectedIndex) { _, newIdx in
                        proxy.scrollTo(newIdx, anchor: .center)
                    }
                }

                Divider().overlay(Color(nsColor: ZedTheme.border).opacity(0.65))

                HStack {
                    Text(L10n("tabSwitcher.hint"))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .frame(maxWidth: 460)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(11)
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )
            .shadow(color: .black.opacity(ZedTheme.isDark ? 0.5 : 0.18), radius: 24, y: 10)
            .padding(.horizontal, 20)
            .padding(.top, 96)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

// MARK: - Searchable Navigation History Modal (Read-Only Snapshot)

struct NavigationHistoryModalView: View {
    private struct Row: Identifiable {
        let id: String
        let entry: NavigationHistoryEntry
        let fileName: String
        let relativePath: String
        let line: Int
        let existsOnDisk: Bool
        let language: CodeLanguage
    }

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var rows: [Row] = []
    @State private var countBox = SwitcherCountBox()
    @State private var eventMonitor: Any?
    @FocusState private var isInputFocused: Bool

    private var filteredRows: [Row] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        return rows.filter { row in
            switcherFuzzyMatches(query: trimmed, candidate: "\(row.fileName):\(row.line)")
                || switcherFuzzyMatches(query: trimmed, candidate: row.relativePath)
        }
    }

    private func loadSnapshot() {
        let fm = FileManager.default
        let entries = workspace.navigationHistory.snapshot()
        rows = entries.map { entry in
            let url = entry.location.url.standardized
            return Row(
                id: entry.id,
                entry: entry,
                fileName: url.lastPathComponent,
                relativePath: workspace.relativePath(for: url),
                line: entry.location.line,
                existsOnDisk: fm.fileExists(atPath: url.path),
                language: CodeLanguage.detect(from: url)
            )
        }
        selectedIndex = 0
        countBox.count = filteredRows.count
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let items = filteredRows
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.dismissOverlay()
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                    TextField(L10n("navHistory.searchPlaceholder"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .focused($isInputFocused)
                        .onSubmit {
                            jumpSelected(items: items)
                        }

                    Text(L10n("navHistory.title"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().overlay(Color(nsColor: ZedTheme.border))

                if items.isEmpty {
                    Text(rows.isEmpty ? L10n("navHistory.empty") : L10n("navHistory.noMatches"))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, row in
                                    let isSelected = idx == selectedIndex
                                    Button {
                                        openRow(row)
                                    } label: {
                                        HStack(spacing: 9) {
                                            Image(systemName: row.entry.direction == .back ? "arrow.uturn.backward" : "arrow.uturn.forward")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundColor(Color(nsColor: row.entry.direction == .back ? ZedTheme.function : ZedTheme.string))
                                                .frame(width: 14)

                                            Image(systemName: row.language.iconName)
                                                .font(.system(size: 12.5))
                                                .foregroundColor(Color(nsColor: row.existsOnDisk ? row.language.iconColor : ZedTheme.mutedText))
                                                .frame(width: 15)

                                            VStack(alignment: .leading, spacing: 1) {
                                                HStack(spacing: 6) {
                                                    Text(row.fileName)
                                                        .font(themeManager.uiSwiftUIFont(size: 12.5, weight: isSelected ? .semibold : .regular))
                                                        .foregroundColor(Color(nsColor: row.existsOnDisk ? ZedTheme.primaryText : ZedTheme.mutedText))
                                                        .strikethrough(!row.existsOnDisk)
                                                        .lineLimit(1)
                                                    if !row.existsOnDisk {
                                                        Text(L10n("navHistory.missingFile"))
                                                            .font(.system(size: 9.5, weight: .semibold))
                                                            .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                                            .padding(.horizontal, 4)
                                                            .padding(.vertical, 1)
                                                            .background(Color(nsColor: ZedTheme.attribute).opacity(0.14))
                                                            .cornerRadius(3)
                                                    }
                                                }
                                                Text(row.relativePath)
                                                    .font(.system(size: 11))
                                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }

                                            Spacer(minLength: 8)

                                            Text(":\(row.line)")
                                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 6))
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
            .frame(maxWidth: 600)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )
            .shadow(color: .black.opacity(ZedTheme.isDark ? 0.55 : 0.2), radius: 28, y: 12)
            .padding(.horizontal, 20)
            .padding(.top, 70)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            query = ""
            loadSnapshot()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isInputFocused = true
            }
            eventMonitor = ModalListKeyboardMonitor.install(
                countBox: countBox,
                hostWindow: { workspace.hostWindow },
                selectedIndex: { selectedIndex },
                setSelectedIndex: { selectedIndex = $0 },
                onDismiss: { workspace.dismissOverlay() }
            )
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            countBox.count = filteredRows.count
        }
        .onDisappear {
            ModalListKeyboardMonitor.remove(&eventMonitor)
        }
    }

    private func jumpSelected(items: [Row]) {
        guard !items.isEmpty else { return }
        let idx = min(max(0, selectedIndex), items.count - 1)
        openRow(items[idx])
    }

    private func openRow(_ row: Row) {
        workspace.dismissOverlay()
        DispatchQueue.main.async {
            workspace.jumpToNavigationHistoryEntry(row.entry)
        }
    }
}

// MARK: - Project Line Bookmarks Modal

struct BookmarksModalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var items: [ResolvedBookmarkItem] = []
    @State private var countBox = SwitcherCountBox()
    @State private var eventMonitor: Any?
    @FocusState private var isInputFocused: Bool

    private var filteredItems: [ResolvedBookmarkItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { item in
            switcherFuzzyMatches(query: trimmed, candidate: "\(item.fileName):\(item.bookmark.line)")
                || switcherFuzzyMatches(query: trimmed, candidate: item.bookmark.relativePath)
        }
    }

    private var invalidCount: Int {
        items.filter { !$0.isValid }.count
    }

    private func refreshItems() {
        items = workspace.resolvedBookmarks()
        let filteredCount = filteredItems.count
        countBox.count = filteredCount
        if filteredCount == 0 {
            selectedIndex = 0
        } else if selectedIndex >= filteredCount {
            selectedIndex = filteredCount - 1
        }
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let displayed = filteredItems
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.dismissOverlay()
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                    TextField(L10n("bookmarks.searchPlaceholder"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .focused($isInputFocused)
                        .onSubmit {
                            jumpSelected(items: displayed)
                        }

                    if invalidCount > 0 {
                        Button {
                            _ = workspace.removeInvalidBookmarks()
                            refreshItems()
                        } label: {
                            Text(L10n("bookmarks.clearInvalidCountFormat", invalidCount))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color(nsColor: ZedTheme.attribute).opacity(0.14))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().overlay(Color(nsColor: ZedTheme.border))

                if displayed.isEmpty {
                    Text(items.isEmpty ? L10n("bookmarks.empty") : L10n("bookmarks.noMatches"))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(displayed.enumerated()), id: \.element.id) { idx, item in
                                    let isSelected = idx == selectedIndex
                                    let lang = CodeLanguage.detect(from: item.url)
                                    HStack(spacing: 8) {
                                        Button {
                                            openItem(item)
                                        } label: {
                                            HStack(spacing: 9) {
                                                Image(systemName: item.isValid ? "bookmark.fill" : "bookmark.slash")
                                                    .font(.system(size: 12))
                                                    .foregroundColor(Color(nsColor: item.isValid ? ZedTheme.function : ZedTheme.attribute))
                                                    .frame(width: 14)

                                                Image(systemName: lang.iconName)
                                                    .font(.system(size: 12.5))
                                                    .foregroundColor(Color(nsColor: item.existsOnDisk ? lang.iconColor : ZedTheme.mutedText))
                                                    .frame(width: 15)

                                                VStack(alignment: .leading, spacing: 1) {
                                                    HStack(spacing: 6) {
                                                        Text(item.fileName)
                                                            .font(themeManager.uiSwiftUIFont(size: 12.5, weight: isSelected ? .semibold : .regular))
                                                            .foregroundColor(Color(nsColor: item.isValid ? ZedTheme.primaryText : ZedTheme.mutedText))
                                                            .strikethrough(!item.existsOnDisk)
                                                            .lineLimit(1)
                                                        if !item.existsOnDisk {
                                                            Text(L10n("navHistory.missingFile"))
                                                                .font(.system(size: 9.5, weight: .semibold))
                                                                .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                                                .padding(.horizontal, 4)
                                                                .padding(.vertical, 1)
                                                                .background(Color(nsColor: ZedTheme.attribute).opacity(0.14))
                                                                .cornerRadius(3)
                                                        } else if item.isOutOfRange {
                                                            Text(L10n("bookmarks.outOfRange"))
                                                                .font(.system(size: 9.5, weight: .semibold))
                                                                .foregroundColor(Color(nsColor: ZedTheme.typeName))
                                                                .padding(.horizontal, 4)
                                                                .padding(.vertical, 1)
                                                                .background(Color(nsColor: ZedTheme.typeName).opacity(0.14))
                                                                .cornerRadius(3)
                                                        }
                                                    }
                                                    Text(item.bookmark.relativePath)
                                                        .font(.system(size: 11))
                                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }

                                                Spacer(minLength: 8)

                                                Text(":\(item.bookmark.line)")
                                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            workspace.removeBookmark(item.bookmark)
                                            refreshItems()
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 11))
                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                .frame(width: 22, height: 22)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .help(L10n("bookmarks.removeHelp"))
                                    }
                                    .padding(.leading, 12)
                                    .padding(.trailing, 8)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                    )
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
            .frame(maxWidth: 600)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )
            .shadow(color: .black.opacity(ZedTheme.isDark ? 0.55 : 0.2), radius: 28, y: 12)
            .padding(.horizontal, 20)
            .padding(.top, 70)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            query = ""
            selectedIndex = 0
            refreshItems()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isInputFocused = true
            }
            eventMonitor = ModalListKeyboardMonitor.install(
                countBox: countBox,
                hostWindow: { workspace.hostWindow },
                selectedIndex: { selectedIndex },
                setSelectedIndex: { selectedIndex = $0 },
                onDismiss: { workspace.dismissOverlay() }
            )
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            countBox.count = filteredItems.count
        }
        .onChange(of: workspace.projectBookmarks) { _, _ in
            refreshItems()
        }
        .onDisappear {
            ModalListKeyboardMonitor.remove(&eventMonitor)
        }
    }

    private func jumpSelected(items: [ResolvedBookmarkItem]) {
        guard !items.isEmpty else { return }
        let idx = min(max(0, selectedIndex), items.count - 1)
        openItem(items[idx])
    }

    private func openItem(_ item: ResolvedBookmarkItem) {
        workspace.dismissOverlay()
        DispatchQueue.main.async {
            workspace.jumpToBookmark(item)
        }
    }
}
