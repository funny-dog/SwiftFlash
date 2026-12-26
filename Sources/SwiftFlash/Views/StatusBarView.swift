import SwiftUI

struct StatusBarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var lspManager = LSPManager.shared

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.editorStatus = workspace.editorStatus
    }

    @ObservedObject private var aiSettings = AIAssistantSettings.shared

    private var isExplorerActive: Bool {
        workspace.isSidebarVisible && workspace.sidebarMode == .explorer
    }

    private var isGitActive: Bool {
        workspace.isSidebarVisible && workspace.sidebarMode == .git
    }

    private var isSearchActive: Bool {
        workspace.isSidebarVisible && workspace.sidebarMode == .search
    }

    private var visibleStatusMessage: String? {
        let msg = editorStatus.statusMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty, msg != L10n("status.ready") else { return nil }
        return msg
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        if themeManager.windowLayoutStyle == .compact {
            CompactStatusBarView(workspace: workspace)
        } else {
            classicStatusBarBody
        }
    }

    private var classicStatusBarBody: some View {
        HStack(spacing: 10) {
            // Left: Dock Switcher Icons (Project Tree | Git | Search)
            HStack(spacing: 4) {
                StatusBarDockButton(isActive: isExplorerActive, helpText: L10n("statusbar.dock.explorerHelp")) {
                    workspace.toggleDockPanel(.explorer)
                } icon: {
                    ZedFileTreeDockIcon(
                        color: Color(nsColor: isExplorerActive ? ZedTheme.function : ZedTheme.secondaryText)
                    )
                }

                StatusBarDockButton(isActive: isGitActive, helpText: L10n("statusbar.dock.gitHelp")) {
                    workspace.toggleDockPanel(.git)
                } icon: {
                    ZStack(alignment: .topTrailing) {
                        ZedGitDockIcon(
                            color: Color(nsColor: isGitActive ? ZedTheme.function : ZedTheme.secondaryText)
                        )
                        if !workspace.gitChanges.isEmpty {
                            Circle()
                                .fill(Color(nsColor: ZedTheme.function))
                                .frame(width: 4.5, height: 4.5)
                                .offset(x: 2, y: -1)
                        }
                    }
                }

                StatusBarDockButton(isActive: isSearchActive, helpText: L10n("statusbar.dock.searchHelp")) {
                    workspace.toggleDockPanel(.search)
                } icon: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.15, minimum: 13), weight: .medium))
                        .foregroundColor(Color(nsColor: isSearchActive ? ZedTheme.function : ZedTheme.secondaryText))
                }
            }

            ChromeHairline(axis: .vertical)
                .frame(height: 11)

            // Diagnostics Counters
            ChromeGhostPillButton(helpText: L10n("statusbar.problemsHelp")) {
                workspace.showBottomPanel(.problems)
            } label: {
                let hasErrors = workspace.totalErrorCount > 0
                let hasWarnings = workspace.totalWarningCount > 0
                let metaFont = themeManager.uiMetaFontSize
                let metaIcon = ThemeManager.iconSize(forFontSize: metaFont, ratio: 1.12, minimum: 12)
                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: metaIcon))
                            .foregroundColor(Color(nsColor: hasErrors ? NSColor(hex: 0xE06C75) : ZedTheme.mutedText))
                        Text("\(workspace.totalErrorCount)")
                            .font(.system(size: metaFont, design: .monospaced))
                            .foregroundColor(Color(nsColor: hasErrors ? ZedTheme.primaryText : ZedTheme.mutedText))
                    }
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: metaIcon))
                            .foregroundColor(Color(nsColor: hasWarnings ? NSColor(hex: 0xE5C07B) : ZedTheme.mutedText))
                        Text("\(workspace.totalWarningCount)")
                            .font(.system(size: metaFont, design: .monospaced))
                            .foregroundColor(Color(nsColor: hasWarnings ? ZedTheme.primaryText : ZedTheme.mutedText))
                    }
                }
                .opacity((hasErrors || hasWarnings) ? 1.0 : 0.72)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
            }

            if let msg = visibleStatusMessage {
                Text(msg)
                    .font(themeManager.uiSwiftUIFont(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if themeManager.showPerformanceStats && editorStatus.lastRenderLatencyMs > 0 {
                Text(String(format: "%.2f ms", editorStatus.lastRenderLatencyMs))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            // Right: Active Editor Metadata (minimal & actionable)
            if let tab = workspace.focusedTab {
                if tab.isMarkdownPreview || tab.isPinnedSearchResult {
                    Text(L10n(tab.isPinnedSearchResult ? "search.pinned.readOnlyBadge" : "editor.markdown.previewReadOnly"))
                        .font(themeManager.uiSwiftUIFont(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 4)
                } else {
                ChromeGhostPillButton(helpText: L10n("menu.edit.goToLine")) {
                    workspace.presentGoToLine()
                } label: {
                    Text(editorStatus.selectedUnits > 0
                            ? L10n("statusbar.selection", editorStatus.selectedUnits, editorStatus.selectedLines)
                            : L10n("statusbar.cursorFormat", editorStatus.cursorLine, editorStatus.cursorColumn))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                }

                Menu {
                    Button(L10n("statusbar.indent.spacesFormat", 2)) {
                        workspace.setIndentStyle(.spaces(2), for: tab.id)
                    }
                    Button(L10n("statusbar.indent.spacesFormat", 4)) {
                        workspace.setIndentStyle(.spaces(4), for: tab.id)
                    }
                    Button(L10n("statusbar.indent.tabsFormat", 4)) {
                        workspace.setIndentStyle(.tabs(4), for: tab.id)
                    }
                } label: {
                    Text(tab.indentStyle.displayLabel)
                        .font(themeManager.uiSwiftUIFont(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n("statusbar.indent.help"))

                Menu {
                    Button("LF (\\n)") {
                        workspace.convertLineEnding(to: .lineFeed, for: tab.id)
                    }
                    Button("CRLF (\\r\\n)") {
                        workspace.convertLineEnding(to: .carriageReturnLineFeed, for: tab.id)
                    }
                } label: {
                    Text(tab.lineEnding.shortLabel)
                        .font(themeManager.uiSwiftUIFont(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n("statusbar.lineEnding.help"))

                Menu {
                    if tab.url != nil {
                        Menu(L10n("statusbar.encoding.reopen")) {
                            ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                Button(item.name) {
                                    workspace.reopenTab(id: tab.id, withEncoding: item.encoding)
                                }
                            }
                        }
                    }
                    Menu(L10n("statusbar.encoding.saveWith")) {
                        ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                            Button(item.name) {
                                workspace.saveTabWithEncoding(item.encoding, for: tab.id)
                            }
                        }
                    }
                } label: {
                    Text(tab.encoding.flashDisplayName)
                        .font(themeManager.uiSwiftUIFont(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n("statusbar.encoding.help"))

                if tab.isReadOnlyOnDisk {
                    Image(systemName: "lock.fill")
                        .help(L10n("statusbar.readOnly"))
                        .accessibilityLabel(Text(L10n("statusbar.readOnly")))
                }
                let effectiveWrap = workspace.effectiveWordWrap
                let wrapLocked = workspace.hasWorkspaceOpen && workspace.projectSettings.wordWrap != nil
                if !effectiveWrap && editorStatus.isHorizontallyScrolled {
                    ChromeGhostPillButton(helpText: L10n("editor.scrollToLineStart.help")) {
                        workspace.scrollFocusedEditorToLineStart()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.left.to.line")
                                .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.0, minimum: 11)))
                            Text(L10n("statusbar.scrollToLineStart"))
                                .font(themeManager.uiSwiftUIFont(size: 11))
                        }
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                    }
                }
                ChromeGhostPillButton(
                    isActive: effectiveWrap,
                    helpText: wrapLocked
                        ? L10n("statusbar.wrap.lockedHelp")
                        : L10n(effectiveWrap ? "statusbar.wrap.onHelp" : "statusbar.wrap.offHelp")
                ) {
                    if !wrapLocked {
                        themeManager.editing.wrap.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.word.spacing")
                            .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.0, minimum: 11)))
                        Text(L10n("statusbar.wrap.short"))
                            .font(themeManager.uiSwiftUIFont(size: 11, weight: effectiveWrap ? .medium : .regular))
                    }
                    .foregroundColor(Color(nsColor: effectiveWrap ? ZedTheme.function : (wrapLocked ? ZedTheme.mutedText : ZedTheme.secondaryText)))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                }
                if tab.isLargeFileMode {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.0, minimum: 11)))
                        Text(L10n("statusbar.largeFileMode"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(nsColor: ZedTheme.typeName).opacity(0.14))
                    )
                    .help(L10n("statusbar.largeFileMode.help"))
                }

                if let matchedLSP = lspManager.serverDefinition(for: tab.language, url: tab.url) {
                    languageWithLSPButton(language: tab.language, server: matchedLSP)
                } else {
                    Text(tab.language.rawValue)
                        .font(themeManager.uiSwiftUIFont(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: tab.language.iconColor).opacity(0.9))
                        .padding(.horizontal, 4)
                }
                }
            }

            if aiSettings.chatEnabled {
                ChromeHairline(axis: .vertical)
                    .frame(height: 11)

                StatusBarDockButton(isActive: workspace.isAISidebarVisible, helpText: L10n("statusbar.dock.aiHelp")) {
                    workspace.toggleAISidebar()
                } icon: {
                    Image(systemName: "sparkles")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: themeManager.uiMetaFontSize, ratio: 1.15, minimum: 13), weight: .medium))
                        .foregroundColor(Color(nsColor: workspace.isAISidebarVisible ? ZedTheme.function : ZedTheme.secondaryText))
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(Color(nsColor: ZedTheme.statusBarBackground))
        .overlay(alignment: .top) {
            ChromeHairline()
        }
    }

    @ViewBuilder
    private func languageWithLSPButton(language: CodeLanguage, server def: LSPServerDefinition) -> some View {
        let status = lspManager.status(for: def.id)
        let isRunning = lspManager.hasActiveServer(id: def.id, workspaceRoot: workspace.rootURL)

        let dotColor: NSColor = {
            if isRunning { return ZedTheme.string }
            switch status {
            case .detected, .installed: return ZedTheme.function
            case .installing: return ZedTheme.typeName
            case .failed: return ZedTheme.attribute
            case .notInstalled: return ZedTheme.mutedText
            }
        }()

        let labelText: String = {
            if case .installing(let progress) = status, let fraction = progress.fraction {
                return "\(language.rawValue) \(Int((fraction * 100).rounded()))%"
            }
            return language.rawValue
        }()

        ChromeGhostPillButton(helpText: "\(def.displayName) — \(L10n("statusbar.lsp.help"))") {
            workspace.openSettings(section: .languageServers)
        } label: {
            HStack(spacing: 4.5) {
                Circle()
                    .fill(Color(nsColor: dotColor))
                    .frame(width: 5.5, height: 5.5)
                Text(labelText)
                    .font(themeManager.uiSwiftUIFont(size: 11, weight: .medium))
                    .foregroundColor(Color(nsColor: language.iconColor).opacity(0.92))
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
        }
    }
}

// MARK: - Compact Layout Unified Bottom Status Bar

private struct CompactStatusBarView: View {
    private enum PopoverAnchor: Equatable {
        case directory(String)
        case ellipsis
    }

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var editorStatus: EditorStatusModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var lspManager = LSPManager.shared
    @State private var activeAnchor: PopoverAnchor? = nil

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self.editorStatus = workspace.editorStatus
    }

    private func popoverBinding(for anchor: PopoverAnchor) -> Binding<Bool> {
        Binding(
            get: { activeAnchor == anchor },
            set: { isPresented in
                if !isPresented && activeAnchor == anchor {
                    activeAnchor = nil
                }
            }
        )
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let metaFont = max(10.5, themeManager.uiMetaFontSize)
        let metaIcon = ThemeManager.iconSize(forFontSize: metaFont, ratio: 1.08, minimum: 11.5)
        let chevronSize = ThemeManager.iconSize(forFontSize: metaFont, ratio: 0.78, minimum: 9)

        GeometryReader { geo in
            let w = geo.size.width
            let showInlineMeta = w >= 660
            let showInlineWrap = w >= 760
            let showInlineDiagnostics = (workspace.totalErrorCount > 0 || workspace.totalWarningCount > 0) && w >= 520

            HStack(spacing: 8) {
                // LEFT: Clickable file path breadcrumbs (or terminal/virtual badge)
                leftPathArea(fontSize: metaFont, chevronSize: chevronSize, availableWidth: max(120, w * (showInlineMeta ? 0.46 : 0.56)))

                if showInlineDiagnostics {
                    Button {
                        workspace.showBottomPanel(.problems)
                    } label: {
                        HStack(spacing: 4) {
                            if workspace.totalErrorCount > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "xmark.circle")
                                        .font(.system(size: metaIcon))
                                    Text("\(workspace.totalErrorCount)")
                                        .font(.system(size: metaFont, design: .monospaced))
                                }
                                .foregroundColor(Color(nsColor: NSColor(hex: 0xE06C75)))
                            }
                            if workspace.totalWarningCount > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.system(size: metaIcon))
                                    Text("\(workspace.totalWarningCount)")
                                        .font(.system(size: metaFont, design: .monospaced))
                                }
                                .foregroundColor(Color(nsColor: NSColor(hex: 0xE5C07B)))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(L10n("statusbar.problemsHelp"))
                }

                Spacer(minLength: 6)

                // RIGHT: Branch | Cursor/Selection | Indent | Line Ending | Encoding | Language/LSP
                HStack(spacing: 8) {
                    if workspace.hasWorkspaceOpen && workspace.isGitRepository {
                        Button {
                            workspace.toggleOverlay(.branchSwitcher)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: metaIcon, weight: .medium))
                                Text(workspace.gitBranch)
                                    .font(themeManager.uiSwiftUIFont(size: metaFont, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 110, alignment: .leading)
                                if workspace.gitAheadCount > 0 {
                                    Text("↑\(workspace.gitAheadCount)")
                                        .font(.system(size: metaFont - 0.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                }
                                if workspace.gitBehindCount > 0 {
                                    Text("↓\(workspace.gitBehindCount)")
                                        .font(.system(size: metaFont - 0.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                }
                            }
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        }
                        .buttonStyle(.plain)
                        .help(L10n("header.branch.help"))
                    }

                    if let tab = workspace.focusedTab {
                        if tab.isTerminalToolTab {
                            Button {
                                workspace.moveTerminalBackToPanel(showPanel: true)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "rectangle.bottomthird.inset.filled")
                                        .font(.system(size: metaIcon))
                                    Text(L10n("terminal.tab.moveBackToPanel"))
                                        .font(themeManager.uiSwiftUIFont(size: metaFont))
                                }
                                .foregroundColor(Color(nsColor: ZedTheme.function))
                            }
                            .buttonStyle(.plain)
                            .help(L10n("terminal.tab.moveBackTooltip"))
                        } else if tab.isMarkdownPreview || tab.isPinnedSearchResult {
                            Text(L10n(tab.isPinnedSearchResult ? "search.pinned.readOnlyBadge" : "editor.markdown.previewReadOnly"))
                                .font(themeManager.uiSwiftUIFont(size: metaFont))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        } else {
                            Button {
                                workspace.presentGoToLine()
                            } label: {
                                Text(editorStatus.selectedUnits > 0
                                    ? L10n("statusbar.selection", editorStatus.selectedUnits, editorStatus.selectedLines)
                                    : L10n("statusbar.cursorFormat", editorStatus.cursorLine, editorStatus.cursorColumn))
                                    .font(.system(size: metaFont, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .help(L10n("menu.edit.goToLine"))

                            if showInlineMeta {
                                Menu {
                                    Button(L10n("statusbar.indent.spacesFormat", 2)) {
                                        workspace.setIndentStyle(.spaces(2), for: tab.id)
                                    }
                                    Button(L10n("statusbar.indent.spacesFormat", 4)) {
                                        workspace.setIndentStyle(.spaces(4), for: tab.id)
                                    }
                                    Button(L10n("statusbar.indent.tabsFormat", 4)) {
                                        workspace.setIndentStyle(.tabs(4), for: tab.id)
                                    }
                                } label: {
                                    Text(tab.indentStyle.displayLabel)
                                        .font(themeManager.uiSwiftUIFont(size: metaFont))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help(L10n("statusbar.indent.help"))

                                Menu {
                                    Button("LF (\\n)") {
                                        workspace.convertLineEnding(to: .lineFeed, for: tab.id)
                                    }
                                    Button("CRLF (\\r\\n)") {
                                        workspace.convertLineEnding(to: .carriageReturnLineFeed, for: tab.id)
                                    }
                                } label: {
                                    Text(tab.lineEnding.shortLabel)
                                        .font(themeManager.uiSwiftUIFont(size: metaFont))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help(L10n("statusbar.lineEnding.help"))

                                Menu {
                                    if tab.url != nil {
                                        Menu(L10n("statusbar.encoding.reopen")) {
                                            ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                                Button(item.name) {
                                                    workspace.reopenTab(id: tab.id, withEncoding: item.encoding)
                                                }
                                            }
                                        }
                                    }
                                    Menu(L10n("statusbar.encoding.saveWith")) {
                                        ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                            Button(item.name) {
                                                workspace.saveTabWithEncoding(item.encoding, for: tab.id)
                                            }
                                        }
                                    }
                                } label: {
                                    Text(tab.encoding.flashDisplayName)
                                        .font(themeManager.uiSwiftUIFont(size: metaFont))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help(L10n("statusbar.encoding.help"))
                            } else {
                                Menu {
                                    Menu(L10n("statusbar.indent.help")) {
                                        Button(L10n("statusbar.indent.spacesFormat", 2)) { workspace.setIndentStyle(.spaces(2), for: tab.id) }
                                        Button(L10n("statusbar.indent.spacesFormat", 4)) { workspace.setIndentStyle(.spaces(4), for: tab.id) }
                                        Button(L10n("statusbar.indent.tabsFormat", 4)) { workspace.setIndentStyle(.tabs(4), for: tab.id) }
                                    }
                                    Menu(L10n("statusbar.lineEnding.help")) {
                                        Button("LF (\\n)") { workspace.convertLineEnding(to: .lineFeed, for: tab.id) }
                                        Button("CRLF (\\r\\n)") { workspace.convertLineEnding(to: .carriageReturnLineFeed, for: tab.id) }
                                    }
                                    if tab.url != nil {
                                        Menu(L10n("statusbar.encoding.reopen")) {
                                            ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                                Button(item.name) { workspace.reopenTab(id: tab.id, withEncoding: item.encoding) }
                                            }
                                        }
                                    }
                                    Menu(L10n("statusbar.encoding.saveWith")) {
                                        ForEach(String.Encoding.supportedFlashEncodings, id: \.name) { item in
                                            Button(item.name) { workspace.saveTabWithEncoding(item.encoding, for: tab.id) }
                                        }
                                    }
                                } label: {
                                    Text("\(tab.lineEnding.shortLabel) · \(tab.encoding.flashDisplayName)")
                                        .font(themeManager.uiSwiftUIFont(size: metaFont))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help(L10n("floating.editorMetaHelp"))
                            }

                            if tab.isReadOnlyOnDisk {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: metaIcon - 1))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    .help(L10n("statusbar.readOnly"))
                            }

                            if showInlineWrap {
                                let effectiveWrap = workspace.effectiveWordWrap
                                let wrapLocked = workspace.hasWorkspaceOpen && workspace.projectSettings.wordWrap != nil
                                Button {
                                    if !wrapLocked {
                                        themeManager.editing.wrap.toggle()
                                    }
                                } label: {
                                    Image(systemName: "text.word.spacing")
                                        .font(.system(size: metaIcon))
                                        .foregroundColor(Color(nsColor: effectiveWrap ? ZedTheme.function : (wrapLocked ? ZedTheme.mutedText : ZedTheme.secondaryText)))
                                }
                                .buttonStyle(.plain)
                                .help(wrapLocked ? L10n("statusbar.wrap.lockedHelp") : L10n(effectiveWrap ? "statusbar.wrap.onHelp" : "statusbar.wrap.offHelp"))
                            }

                            if let matchedLSP = lspManager.serverDefinition(for: tab.language, url: tab.url) {
                                let isRunning = lspManager.hasActiveServer(id: matchedLSP.id, workspaceRoot: workspace.rootURL)
                                let status = lspManager.status(for: matchedLSP.id)
                                let dotColor: NSColor = {
                                    if isRunning { return ZedTheme.string }
                                    switch status {
                                    case .detected, .installed: return ZedTheme.function
                                    case .installing: return ZedTheme.typeName
                                    case .failed: return ZedTheme.attribute
                                    case .notInstalled: return ZedTheme.mutedText
                                    }
                                }()
                                Button {
                                    workspace.openSettings(section: .languageServers)
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color(nsColor: dotColor))
                                            .frame(width: 5, height: 5)
                                        Text(tab.language.rawValue)
                                            .font(themeManager.uiSwiftUIFont(size: metaFont, weight: .medium))
                                            .foregroundColor(Color(nsColor: tab.language.iconColor).opacity(0.92))
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("\(matchedLSP.displayName) — \(L10n("statusbar.lsp.help"))")
                            } else {
                                Text(tab.language.rawValue)
                                    .font(themeManager.uiSwiftUIFont(size: metaFont, weight: .medium))
                                    .foregroundColor(Color(nsColor: tab.language.iconColor).opacity(0.9))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(width: w, height: 26)
        }
        .frame(height: 26)
        .background(Color(nsColor: ZedTheme.statusBarBackground))
        .overlay(alignment: .top) {
            ChromeHairline(opacity: 0.5)
        }
        .onChange(of: workspace.focusedTabID) { _, _ in
            activeAnchor = nil
        }
    }

    @ViewBuilder
    private func leftPathArea(fontSize: CGFloat, chevronSize: CGFloat, availableWidth: CGFloat) -> some View {
        let pane = workspace.isSplitEditorActive ? workspace.focusedEditorPane : .primary
        if let tab = workspace.focusedTab {
            if tab.isTerminalToolTab {
                let cwd = workspace.terminalManagerRef?.focusedSession?.currentDirectory ?? workspace.rootURL
                Button {
                    workspace.revealInFinder(cwd)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal")
                            .font(.system(size: max(10.5, fontSize)))
                            .foregroundColor(Color(nsColor: ZedTheme.function))
                        Text(cwd.path)
                            .font(.system(size: fontSize, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .buttonStyle(.plain)
                .help(cwd.path)
            } else if let pathModel = BreadcrumbPathModel.build(
                for: tab,
                workspaceRoot: workspace.rootURL,
                hasWorkspaceOpen: workspace.hasWorkspaceOpen
            ) {
                let nsFont = themeManager.uiNSFont(size: fontSize)
                let layout = BreadcrumbLayoutCalculator.resolve(
                    model: pathModel,
                    availableWidth: availableWidth,
                    measureText: { text in (text as NSString).size(withAttributes: [.font: nsFont]).width },
                    segmentHorizontalPadding: 8,
                    chevronWidth: chevronSize + 6,
                    ellipsisWidth: 20
                )
                HStack(spacing: 2) {
                    if layout.hasCollapsedDirectories {
                        BreadcrumbPathButton(
                            title: "…",
                            isEmphasized: false,
                            isActivePopover: activeAnchor == .ellipsis,
                            fontSize: fontSize,
                            helpText: L10n("breadcrumb.ellipsisHelp")
                        ) {
                            activeAnchor = (activeAnchor == .ellipsis) ? nil : .ellipsis
                        }
                        .fixedSize()
                        .popover(isPresented: popoverBinding(for: .ellipsis), arrowEdge: .top) {
                            BreadcrumbEllipsisPopoverView(
                                workspace: workspace,
                                collapsedDirectories: layout.collapsedDirectories,
                                activeFileURL: tab.url,
                                targetPane: pane,
                                onDismiss: { activeAnchor = nil }
                            )
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: chevronSize, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
                    }

                    ForEach(Array(layout.visibleDirectories.enumerated()), id: \.element.id) { _, segment in
                        let anchor = PopoverAnchor.directory(segment.id)
                        BreadcrumbPathButton(
                            title: segment.name,
                            isEmphasized: false,
                            isActivePopover: activeAnchor == anchor,
                            fontSize: fontSize,
                            truncationMode: .tail,
                            helpText: L10n("breadcrumb.directoryHelp")
                        ) {
                            activeAnchor = (activeAnchor == anchor) ? nil : anchor
                        }
                        .popover(isPresented: popoverBinding(for: anchor), arrowEdge: .top) {
                            BreadcrumbDirectoryBrowserPopoverView(
                                workspace: workspace,
                                initialDirectoryURL: segment.url,
                                activeFileURL: tab.url,
                                targetPane: pane,
                                onDismiss: { activeAnchor = nil }
                            )
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: chevronSize, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
                    }

                    BreadcrumbPathButton(
                        title: layout.file.name,
                        isEmphasized: true,
                        isActivePopover: false,
                        fontSize: fontSize,
                        truncationMode: .middle,
                        helpText: L10n("breadcrumb.fileOutlineHelp")
                    ) {
                        activeAnchor = nil
                        workspace.openSymbolOutline(forPane: pane)
                    }
                }
            } else {
                Text(tab.title)
                    .font(themeManager.uiSwiftUIFont(size: fontSize))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(1)
            }
        } else if workspace.hasWorkspaceOpen {
            Text(workspace.rootURL.lastPathComponent)
                .font(themeManager.uiSwiftUIFont(size: fontSize))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                .lineLimit(1)
        }
    }
}

private struct StatusBarDockButton<Icon: View>: View {
    let isActive: Bool
    let helpText: String
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Button(action: action) {
            icon()
                .frame(width: 22, height: 19)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(
                            isActive
                                ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.9)
                                : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.55) : Color.clear)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

// MARK: - Zed Dock Vector Icons

private struct ZedFileTreeDockIcon: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let sx = w / 16.0
            let sy = h / 16.0

            var trunk = Path()
            trunk.move(to: CGPoint(x: 2.6 * sx, y: 2.8 * sy))
            trunk.addLine(to: CGPoint(x: 2.6 * sx, y: 13.0 * sy))

            trunk.move(to: CGPoint(x: 2.6 * sx, y: 4.5 * sy))
            trunk.addQuadCurve(
                to: CGPoint(x: 5.2 * sx, y: 5.1 * sy),
                control: CGPoint(x: 3.9 * sx, y: 5.1 * sy)
            )

            trunk.move(to: CGPoint(x: 2.6 * sx, y: 10.6 * sy))
            trunk.addQuadCurve(
                to: CGPoint(x: 5.2 * sx, y: 11.2 * sy),
                control: CGPoint(x: 3.9 * sx, y: 11.2 * sy)
            )

            context.stroke(
                trunk,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )

            let topPill = Path(
                roundedRect: CGRect(x: 6.4 * sx, y: 3.1 * sy, width: 7.1 * sx, height: 3.9 * sy),
                cornerRadius: 1.7
            )
            let bottomPill = Path(
                roundedRect: CGRect(x: 6.4 * sx, y: 9.0 * sy, width: 7.1 * sx, height: 3.9 * sy),
                cornerRadius: 1.7
            )
            context.fill(topPill, with: .color(color))
            context.fill(bottomPill, with: .color(color))
        }
        .frame(width: 14, height: 14)
    }
}

private struct ZedGitDockIcon: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let sx = w / 16.0
            let sy = h / 16.0

            let strokeStyle = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)

            var lines = Path()
            lines.move(to: CGPoint(x: 4.4 * sx, y: 2.7 * sy))
            lines.addLine(to: CGPoint(x: 4.4 * sx, y: 10.4 * sy))

            lines.move(to: CGPoint(x: 4.4 * sx, y: 9.4 * sy))
            lines.addQuadCurve(
                to: CGPoint(x: 9.6 * sx, y: 5.6 * sy),
                control: CGPoint(x: 5.1 * sx, y: 5.6 * sy)
            )
            context.stroke(lines, with: .color(color), style: strokeStyle)

            let bottomCircle = Path(
                ellipseIn: CGRect(x: 2.6 * sx, y: 10.4 * sy, width: 3.6 * sx, height: 3.6 * sy)
            )
            context.stroke(bottomCircle, with: .color(color), style: strokeStyle)

            let topRightCircle = Path(
                ellipseIn: CGRect(x: 9.6 * sx, y: 3.8 * sy, width: 3.6 * sx, height: 3.6 * sy)
            )
            context.stroke(topRightCircle, with: .color(color), style: strokeStyle)
        }
        .frame(width: 14, height: 14)
    }
}
