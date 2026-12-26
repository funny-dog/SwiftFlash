import AppKit
import SwiftUI

struct SymbolOutlineModalView: View {
    private struct DisplayRow: Identifiable {
        let id: String
        let name: String
        let kind: LSPSymbolKind
        let secondaryLabel: String?
        let trailingLabel: String
        let depth: Int
        let fileURL: URL?
        let line: Int
        let column: Int
    }

    @ObservedObject var workspace: WorkspaceState
    var isWorkspaceMode: Bool = false
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var workspaceResults: [LSPWorkspaceSymbol] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var countBox = SwitcherCountBox()
    @State private var eventMonitor: Any?
    @State private var hasUserNavigatedSelection = false
    @FocusState private var isInputFocused: Bool

    private func preferredCurrentSymbolIndex(in items: [DisplayRow]) -> Int {
        guard !isWorkspaceMode,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let current = workspace.currentBreadcrumbSymbol else {
            return 0
        }
        if let exact = items.firstIndex(where: { $0.id == current.id }) {
            return exact
        }
        let targetLine = current.selectionRange.start.line + 1
        if let fallback = items.firstIndex(where: { $0.name == current.name && $0.line == targetLine }) {
            return fallback
        }
        return 0
    }

    private var displayRows: [DisplayRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if isWorkspaceMode {
            if !workspaceResults.isEmpty {
                return workspaceResults.prefix(200).map { sym in
                    let url = LSPTextUtilities.fileURL(fromURI: sym.location.uri)
                    let rel = workspace.relativePath(for: url)
                    let disambiguation: String
                    if let container = sym.containerName, !container.isEmpty {
                        disambiguation = "\(container) • \(rel)"
                    } else {
                        disambiguation = rel
                    }
                    return DisplayRow(
                        id: sym.id,
                        name: sym.name,
                        kind: sym.kind,
                        secondaryLabel: disambiguation,
                        trailingLabel: "\(url?.lastPathComponent ?? ""):\(sym.location.range.start.line + 1)",
                        depth: 0,
                        fileURL: url,
                        line: sym.location.range.start.line + 1,
                        column: sym.location.range.start.character + 1
                    )
                }
            }
            // Local fallback across open tabs when no workspace-symbol LSP is active
            var localRows: [DisplayRow] = []
            for tab in workspace.openTabs where tab.virtualKey == nil && !tab.isLargeFileMode {
                let syms = SymbolOutlineService.extractLocalSymbols(from: tab.content, language: tab.language)
                for sym in syms {
                    if !trimmed.isEmpty && !switcherFuzzyMatches(query: trimmed, candidate: sym.name) {
                        continue
                    }
                    localRows.append(DisplayRow(
                        id: "\(tab.id.uuidString)::\(sym.id)",
                        name: sym.name,
                        kind: sym.kind,
                        secondaryLabel: sym.containerName ?? tab.title,
                        trailingLabel: "\(tab.title):\(sym.selectionRange.start.line + 1)",
                        depth: 0,
                        fileURL: tab.url,
                        line: sym.selectionRange.start.line + 1,
                        column: sym.selectionRange.start.character + 1
                    ))
                    if localRows.count >= 120 { break }
                }
                if localRows.count >= 120 { break }
            }
            return localRows
        }

        let filtered: [LSPDocumentSymbol]
        if trimmed.isEmpty {
            filtered = workspace.activeDocumentSymbols
        } else {
            filtered = workspace.activeDocumentSymbols.filter { sym in
                switcherFuzzyMatches(query: trimmed, candidate: sym.name)
                    || (sym.containerName.map { switcherFuzzyMatches(query: trimmed, candidate: $0) } ?? false)
            }
        }
        return filtered.map { sym in
            DisplayRow(
                id: sym.id,
                name: sym.name,
                kind: sym.kind,
                secondaryLabel: sym.containerName ?? sym.detail,
                trailingLabel: ":\(sym.selectionRange.start.line + 1)",
                depth: sym.depth,
                fileURL: nil,
                line: sym.selectionRange.start.line + 1,
                column: sym.selectionRange.start.character + 1
            )
        }
    }

    var body: some View {
        let items = displayRows
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.dismissOverlay()
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: isWorkspaceMode ? "magnifyingglass.circle" : "list.bullet.indent")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                    TextField(
                        isWorkspaceMode ? L10n("symbols.workspacePlaceholder") : L10n("symbols.searchPlaceholder"),
                        text: $query
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .focused($isInputFocused)
                    .onSubmit {
                        jumpToSelected(items: items)
                    }

                    Text(isWorkspaceMode ? "⌘T" : "⌘⇧O")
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
                    Text(isWorkspaceMode ? L10n("symbols.workspaceEmpty") : L10n("symbols.empty"))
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
                                        jump(to: row)
                                    } label: {
                                        HStack(spacing: 8) {
                                            if row.depth > 0 {
                                                Spacer()
                                                    .frame(width: CGFloat(min(row.depth, 4)) * 12)
                                            }

                                            Image(systemName: row.kind.iconName)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(Color(nsColor: NSColor(hex: row.kind.badgeColorHex)))
                                                .frame(width: 18, height: 18)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 4)
                                                        .fill(Color(nsColor: NSColor(hex: row.kind.badgeColorHex)).opacity(0.14))
                                                )

                                            Text(row.name)
                                                .font(.system(size: 13, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                                .lineLimit(1)

                                            if let sec = row.secondaryLabel, !sec.isEmpty {
                                                Text(sec)
                                                    .font(.system(size: 11))
                                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                    .lineLimit(1)
                                            }

                                            Spacer()

                                            Text(row.trailingLabel)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.number))
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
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
                        .frame(maxHeight: 360)
                        .onAppear {
                            guard !items.isEmpty else { return }
                            let target = min(max(0, selectedIndex), items.count - 1)
                            DispatchQueue.main.async {
                                proxy.scrollTo(target, anchor: .center)
                            }
                        }
                        .onChange(of: selectedIndex) { _, newIdx in
                            proxy.scrollTo(newIdx, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 580)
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
            query = ""
            hasUserNavigatedSelection = false
            workspaceResults = []
            let initialItems = displayRows
            selectedIndex = preferredCurrentSymbolIndex(in: initialItems)
            countBox.count = initialItems.count
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isInputFocused = true
            }
            installKeyMonitor()
            if isWorkspaceMode {
                triggerWorkspaceSymbolQuery("")
            }
        }
        .onChange(of: query) { _, newValue in
            hasUserNavigatedSelection = false
            let items = displayRows
            selectedIndex = preferredCurrentSymbolIndex(in: items)
            if isWorkspaceMode {
                triggerWorkspaceSymbolQuery(newValue)
            }
            countBox.count = items.count
        }
        .onChange(of: workspace.activeDocumentSymbols) { _, _ in
            let items = displayRows
            countBox.count = items.count
            if !isWorkspaceMode && !hasUserNavigatedSelection {
                selectedIndex = preferredCurrentSymbolIndex(in: items)
            }
        }
        .onDisappear {
            searchTask?.cancel()
            removeKeyMonitor()
        }
    }

    private func triggerWorkspaceSymbolQuery(_ raw: String) {
        searchTask?.cancel()
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = workspace.rootURL
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let results = await LSPManager.shared.requestWorkspaceSymbols(query: q, workspaceRoot: root)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                workspaceResults = Array(results.prefix(200))
                selectedIndex = 0
                countBox.count = displayRows.count
            }
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        eventMonitor = ModalListKeyboardMonitor.install(
            countBox: countBox,
            hostWindow: { workspace.hostWindow },
            selectedIndex: { selectedIndex },
            setSelectedIndex: {
                hasUserNavigatedSelection = true
                selectedIndex = $0
            },
            onDismiss: { workspace.dismissOverlay() }
        )
    }

    private func removeKeyMonitor() {
        ModalListKeyboardMonitor.remove(&eventMonitor)
    }

    private func jumpToSelected(items: [DisplayRow]) {
        guard !items.isEmpty else { return }
        let idx = min(max(0, selectedIndex), items.count - 1)
        jump(to: items[idx])
    }

    private func jump(to row: DisplayRow) {
        workspace.recordCurrentNavigationLocation()
        workspace.dismissOverlay()
        if let url = row.fileURL {
            workspace.openFile(url: url, atLine: row.line, atColumn: row.column, recordHistory: true)
        } else {
            workspace.onJumpToLocationRequested?(row.line, row.column)
        }
    }
}
