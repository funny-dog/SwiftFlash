import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct DraggedTerminalTab: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "dev.swiftflash.terminalTab")).visibility(.ownProcess)
    }
}

// MARK: - IntegratedTerminalView (Multi-Tab, 2-Pane Split, Inline Search)

struct IntegratedTerminalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject var manager: TerminalTabManager
    var isHostedInEditor: Bool = false
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var renamingTabID: UUID? = nil
    @State private var renameDraft: String = ""
    @State private var dropTargetTabID: UUID? = nil

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            terminalTabStrip

            if let primary = manager.activeTab {
                if manager.splitAxis != .single, let secondary = manager.secondarySession {
                    splitTerminalArea(primary: primary, secondary: secondary)
                } else {
                    terminalPaneView(session: primary, pane: .primary, showFocusBorder: false)
                }
            }
        }
        .onChange(of: workspace.rootURL) { _, newRoot in
            manager.syncWorkspaceDirectory(newRoot)
        }
    }

    // MARK: - Tab Bar

    private var terminalTabStrip: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(manager.tabs.enumerated()), id: \.element.id) { idx, tab in
                        terminalTabChip(idx: idx, tab: tab)
                    }
                }
            }

            Spacer(minLength: 4)

            // C5: Distinguish terminal cwd from project root
            if let focused = manager.focusedSession {
                let isDifferentFromRoot = focused.currentDirectory.standardized.path != workspace.rootURL.standardized.path
                Text(isDifferentFromRoot ? "cwd: \(focused.currentDirectory.lastPathComponent)" : focused.currentDirectory.lastPathComponent)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(nsColor: isDifferentFromRoot ? ZedTheme.typeName : ZedTheme.mutedText))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(focused.currentDirectory.path)
            }

            // Split & Quick Action Buttons
            if isHostedInEditor {
                terminalMiniButton("plus", help: L10n("terminal.newTab")) {
                    guard !workspace.isTransitioningTerminalHost && !manager.isRelocating else { return }
                    manager.createTab(in: workspace.rootURL)
                }
                .disabled(workspace.isTransitioningTerminalHost || manager.isRelocating)

                terminalMiniButton(
                    workspace.toolPanelDockPosition == .right
                        ? "rectangle.rightthird.inset.filled"
                        : "rectangle.bottomthird.inset.filled",
                    help: L10n("terminal.tab.moveBackTooltip")
                ) {
                    workspace.moveTerminalBackToPanel(showPanel: true)
                }
                .disabled(workspace.isTransitioningTerminalHost || manager.isRelocating)
            } else if themeManager.windowLayoutStyle == .compact {
                terminalMiniButton("arrow.up.right.square", help: L10n("terminal.tab.moveToEditorHelp")) {
                    workspace.moveTerminalToEditorTab()
                }
                .disabled(workspace.isTransitioningTerminalHost || manager.isRelocating)
            }

            terminalMiniButton("rectangle.split.2x1", help: L10n("terminal.split.right")) {
                manager.splitTerminal(axis: .horizontal, fallbackDirectory: workspace.rootURL)
            }
            terminalMiniButton("rectangle.split.1x2", help: L10n("terminal.split.down")) {
                manager.splitTerminal(axis: .vertical, fallbackDirectory: workspace.rootURL)
            }
            Menu {
                if isHostedInEditor {
                    Button(L10n("terminal.tab.moveBackToPanelKeepSession")) {
                        workspace.moveTerminalBackToPanel(showPanel: true)
                    }
                    Button(L10n("panel.dock.bottom")) {
                        workspace.setToolPanelDockPosition(.bottom)
                        workspace.moveTerminalBackToPanel(showPanel: true)
                    }
                    Button(L10n("panel.dock.right")) {
                        workspace.setToolPanelDockPosition(.right)
                        workspace.moveTerminalBackToPanel(showPanel: true)
                    }
                    Divider()
                } else if themeManager.windowLayoutStyle == .compact {
                    Button(L10n("terminal.tab.moveToEditor")) {
                        workspace.moveTerminalToEditorTab()
                    }
                    Divider()
                }
                if let focused = manager.focusedSession {
                    Button(L10n("terminal.action.find")) { focused.openSearch() }
                    Button(L10n("terminal.action.scrollToBottom")) { focused.scrollToBottom() }
                    Button(L10n("terminal.action.clearScreen")) { focused.clearScreen() }
                    Button(L10n("terminal.action.clearScrollback")) { focused.clearScrollback() }
                    Divider()
                    Button(L10n("terminal.action.newInSameDir")) {
                        guard !workspace.isTransitioningTerminalHost && !manager.isRelocating else { return }
                        manager.createTab(in: focused.currentDirectory)
                    }
                    Button(L10n("terminal.action.revealInFinder")) {
                        workspace.revealInFinder(focused.currentDirectory)
                    }
                    Divider()
                }
                Button(L10n("terminal.split.right")) {
                    manager.splitTerminal(axis: .horizontal, fallbackDirectory: workspace.rootURL)
                }
                Button(L10n("terminal.split.down")) {
                    manager.splitTerminal(axis: .vertical, fallbackDirectory: workspace.rootURL)
                }
                if manager.splitAxis != .single {
                    Button(L10n("terminal.split.close")) {
                        manager.closeSecondarySplit()
                    }
                }
                Divider()
                if let activeTab = manager.activeTab {
                    Button(L10n("terminal.tab.terminateSession"), role: .destructive) {
                        manager.closeTab(id: activeTab.id, fallbackDirectory: workspace.rootURL, confirmActiveTask: true)
                    }
                }
                Button(L10n("terminal.tab.terminateAllSessions"), role: .destructive) {
                    manager.closeAllTabs(fallbackDirectory: workspace.rootURL)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n("terminal.action.moreHelp"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color.clear
                : Color(nsColor: ZedTheme.sidebarBackground)
        )
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: themeManager.windowLayoutStyle == .floatingIslands ? 0.25 : 0.5)
        }
    }

    private func terminalTabChip(idx: Int, tab: PTYTerminalTabSession) -> some View {
        let isActive = tab.id == manager.activeTab?.id
        let dotColor: NSColor = tab.isAlive
            ? ZedTheme.string
            : ((tab.lastExitCode ?? 0) != 0 ? ZedTheme.attribute : ZedTheme.mutedText)
        return HStack(spacing: 5) {
            Circle()
                .fill(Color(nsColor: dotColor))
                .frame(width: 5.5, height: 5.5)

            if renamingTabID == tab.id {
                TextField("", text: $renameDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 88)
                    .onSubmit {
                        manager.renameTab(id: tab.id, to: renameDraft)
                        renamingTabID = nil
                    }
            } else {
                Text("\(idx + 1): \(tab.title)")
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular, design: .monospaced))
                    .foregroundColor(Color(nsColor: isActive ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
            }

            if !tab.isAlive && tab.hasStartedProcess {
                Button {
                    tab.restart()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                .buttonStyle(.plain)
                .help(L10n("terminal.restartHelp"))
            }

            Button {
                manager.closeTab(id: tab.id, fallbackDirectory: workspace.rootURL, confirmActiveTask: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isActive ? Color(nsColor: ZedTheme.activeTabBackground) : Color.clear)
        )
        .overlay(alignment: .leading) {
            if dropTargetTabID == tab.id {
                Color(nsColor: ZedTheme.cursor).frame(width: 2)
            }
        }
        .draggable(DraggedTerminalTab(id: tab.id))
        .dropDestination(for: DraggedTerminalTab.self) { items, _ in
            guard let source = items.first else { return false }
            manager.moveTab(id: source.id, to: tab.id)
            return true
        } isTargeted: { hovering in
            if hovering { dropTargetTabID = tab.id } else if dropTargetTabID == tab.id { dropTargetTabID = nil }
        }
        .onTapGesture(count: 2) {
            renameDraft = tab.title
            renamingTabID = tab.id
        }
        .onTapGesture {
            manager.activeTabID = tab.id
            manager.focusedPane = .primary
        }
        .contextMenu {
            Button(L10n("terminal.action.rename")) {
                renameDraft = tab.title
                renamingTabID = tab.id
            }
            Button(L10n("terminal.action.newInSameDir")) {
                manager.duplicateTabDirectory(id: tab.id, fallbackDirectory: workspace.rootURL)
            }
            Button(L10n("terminal.action.revealInFinder")) {
                workspace.revealInFinder(tab.currentDirectory)
            }
            Divider()
            Button(L10n("terminal.split.right")) {
                manager.activeTabID = tab.id
                manager.splitTerminal(axis: .horizontal, fallbackDirectory: tab.currentDirectory)
            }
            Button(L10n("terminal.split.down")) {
                manager.activeTabID = tab.id
                manager.splitTerminal(axis: .vertical, fallbackDirectory: tab.currentDirectory)
            }
            Divider()
            if !tab.isAlive && tab.hasStartedProcess {
                Button(L10n("terminal.restartHelp")) { tab.restart() }
            }
            Button(L10n("terminal.action.clearScrollback")) { tab.clearScrollback() }
            Divider()
            Button(L10n("tab.context.close")) {
                manager.closeTab(id: tab.id, fallbackDirectory: workspace.rootURL, confirmActiveTask: true)
            }
            Button(L10n("terminal.action.closeOthers")) {
                manager.closeOtherTabs(keeping: tab.id, fallbackDirectory: workspace.rootURL)
            }
            Button(L10n("terminal.action.closeAll"), role: .destructive) {
                manager.closeAllTabs(fallbackDirectory: workspace.rootURL)
            }
        }
    }

    // MARK: - Split Terminal Area (C2)

    @ViewBuilder
    private func splitTerminalArea(primary: PTYTerminalTabSession, secondary: PTYTerminalTabSession) -> some View {
        GeometryReader { geo in
            if manager.splitAxis == .horizontal {
                let firstW = max(120, min(geo.size.width - 120, geo.size.width * manager.splitRatio))
                HStack(spacing: 0) {
                    terminalPaneView(session: primary, pane: .primary, showFocusBorder: true)
                        .frame(width: firstW)
                    splitDivider(isHorizontal: true, totalExtent: geo.size.width)
                    terminalPaneView(session: secondary, pane: .secondary, showFocusBorder: true)
                        .frame(maxWidth: .infinity)
                }
            } else {
                let firstH = max(60, min(geo.size.height - 60, geo.size.height * manager.splitRatio))
                VStack(spacing: 0) {
                    terminalPaneView(session: primary, pane: .primary, showFocusBorder: true)
                        .frame(height: firstH)
                    splitDivider(isHorizontal: false, totalExtent: geo.size.height)
                    terminalPaneView(session: secondary, pane: .secondary, showFocusBorder: true)
                        .frame(maxHeight: .infinity)
                }
            }
        }
    }

    private func splitDivider(isHorizontal: Bool, totalExtent: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: ZedTheme.border))
            .frame(width: isHorizontal ? 3 : nil, height: isHorizontal ? nil : 3)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard totalExtent > 100 else { return }
                        let delta = isHorizontal ? value.translation.width : value.translation.height
                        let current = manager.splitRatio * totalExtent
                        let updated = (current + delta) / totalExtent
                        manager.splitRatio = max(0.2, min(0.8, updated))
                    }
            )
            .onHover { inside in
                if inside {
                    (isHorizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                } else {
                    NSCursor.pop()
                }
            }
    }

    private func terminalPaneView(
        session: PTYTerminalTabSession,
        pane: TerminalSplitPane,
        showFocusBorder: Bool
    ) -> some View {
        let isFocused = manager.focusedPane == pane
        return VStack(spacing: 0) {
            if session.isSearchVisible {
                TerminalSearchBarView(session: session)
            }
            if !session.isAlive && session.hasStartedProcess {
                HStack(spacing: 8) {
                    let code = session.lastExitCode ?? 0
                    Text(L10n("terminal.exitCodeFormat", Int(code)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: code == 0 ? ZedTheme.secondaryText : ZedTheme.attribute))
                    Spacer()
                    Button(L10n("terminal.restartHelp")) {
                        session.restart()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(nsColor: ZedTheme.tabBarBackground))
            }
            PTYTerminalRepresentable(
                session: session,
                workspaceRootURL: workspace.rootURL,
                onOpenFileLocation: { location in
                    workspace.openFile(
                        url: location.url,
                        atLine: location.line,
                        atColumn: location.column,
                        recordHistory: true
                    )
                },
                onBecameFocused: {
                    if manager.focusedPane != pane {
                        manager.focusedPane = pane
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                themeManager.windowLayoutStyle == .floatingIslands
                    ? Color.clear
                    : Color(nsColor: ZedTheme.sidebarBackground)
            )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 2)
                .stroke(
                    showFocusBorder && isFocused ? Color(nsColor: ZedTheme.cursor).opacity(0.85) : Color.clear,
                    lineWidth: 1.5
                )
        )
    }

    private func terminalMiniButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - C3: Terminal Inline Search Bar

private struct TerminalSearchBarView: View {
    @ObservedObject var session: PTYTerminalTabSession
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))

            TextField(L10n("terminal.search.placeholder"), text: $session.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .focused($isFocused)
                .onChange(of: session.searchQuery) { _, _ in
                    session.updateSearchMatches()
                }
                .onSubmit {
                    session.nextSearchMatch()
                }
                .onExitCommand {
                    session.closeSearch()
                }

            Button {
                session.searchCaseSensitive.toggle()
                session.updateSearchMatches()
            } label: {
                Text("Aa")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(nsColor: session.searchCaseSensitive ? ZedTheme.pillText : ZedTheme.mutedText))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 3).fill(session.searchCaseSensitive ? Color(nsColor: ZedTheme.pillBackground) : Color.clear))
            }
            .buttonStyle(.plain)
            .help(L10n("find.caseSensitiveHelp"))

            Text(session.searchMatches.isEmpty ? "0/0" : "\(session.activeSearchIndex + 1)/\(session.searchMatches.count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))

            Button { session.previousSearchMatch() } label: {
                Image(systemName: "chevron.up").font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(session.searchMatches.isEmpty)

            Button { session.nextSearchMatch() } label: {
                Image(systemName: "chevron.down").font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(session.searchMatches.isEmpty)

            Button { session.closeSearch() } label: {
                Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
        .overlay(alignment: .bottom) { ChromeHairline(opacity: 0.5) }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                isFocused = true
            }
        }
        .onChange(of: session.searchFocusNonce) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                isFocused = true
            }
        }
    }
}
