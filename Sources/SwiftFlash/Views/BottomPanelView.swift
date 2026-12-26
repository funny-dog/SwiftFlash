import AppKit
import SwiftUI

enum BottomPanelTab: String, CaseIterable, Sendable {
    case terminal
    case run
    case problems
    case references
}

struct BottomPanelView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject var terminalManager: TerminalTabManager
    @ObservedObject var taskRunner: TaskRunnerState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var showOutputSearch = false
    @State private var isUserScrolledUp = false
    @State private var problemScope: ProblemScopeFilter = .workspace
    @State private var problemSeverity: ProblemSeverityFilter = .all
    @State private var problemKeyword: String = ""
    @State private var selectedReferenceIndex: Int = 0

    private var consoleFont: Font {
        themeManager.editorSwiftUIFont(size: max(11, themeManager.editorFontSize - 1))
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        let isCompact = themeManager.windowLayoutStyle == .compact
        VStack(spacing: 0) {
            panelHeader

            switch workspace.bottomPanelTab {
            case .terminal:
                if workspace.isTerminalHostedInEditor {
                    terminalHostedInEditorPlaceholder
                } else {
                    IntegratedTerminalView(workspace: workspace, manager: terminalManager, isHostedInEditor: false)
                }
            case .run:
                runOutputBody
            case .problems:
                problemsBody
            case .references:
                referencesBody
            }
        }
        .background(isFloating ? Color.clear : Color(nsColor: ZedTheme.sidebarBackground))
        .environment(\.isCompactLayoutStyle, isCompact)
    }

    private var terminalHostedInEditorPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 20, weight: .regular))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            Text(L10n("terminal.tab.hostedInEditorMessage"))
                .font(themeManager.uiSwiftUIFont(size: 12))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            HStack(spacing: 10) {
                Button {
                    workspace.focusTerminalEditorTab()
                } label: {
                    Text(L10n("terminal.tab.focusInEditor"))
                        .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.65)))
                }
                .buttonStyle(.plain)

                Button {
                    workspace.moveTerminalBackToPanel(showPanel: true)
                } label: {
                    Text(L10n("terminal.tab.moveBackToPanelKeepSession"))
                        .font(themeManager.uiSwiftUIFont(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.activeTabBackground)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var panelHeader: some View {
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        let isCompact = themeManager.windowLayoutStyle == .compact
        let barIcon = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.12, minimum: 13)
        return GeometryReader { geo in
            let isNarrowPanel = geo.size.width < 460
            let showTabLabels = !isNarrowPanel
            HStack(spacing: isNarrowPanel ? 4 : 8) {
                tabPill(
                    tab: .terminal,
                    icon: "terminal.fill",
                    title: L10n("panel.tab.terminal"),
                    badgeCount: terminalManager.tabs.count > 1 ? terminalManager.tabs.count : 0,
                    badgeColor: ZedTheme.function,
                    iconOnly: !showTabLabels
                )

                tabPill(
                    tab: .run,
                    icon: taskRunner.isRunning ? "play.circle.fill" : "play.fill",
                    title: L10n("panel.tab.run"),
                    badgeCount: 0,
                    badgeColor: ZedTheme.function,
                    iconOnly: !showTabLabels
                )

                let errorCount = workspace.totalErrorCount
                let warningCount = workspace.totalWarningCount
                tabPill(
                    tab: .problems,
                    icon: "exclamationmark.triangle",
                    title: L10n("panel.tab.problems"),
                    badgeCount: errorCount + warningCount,
                    badgeColor: errorCount > 0 ? NSColor(hex: 0xE06C75) : NSColor(hex: 0xE5C07B),
                    iconOnly: !showTabLabels
                )

                tabPill(
                    tab: .references,
                    icon: "point.3.connected.trianglepath.dotted",
                    title: L10n("panel.tab.references"),
                    badgeCount: workspace.referenceResults.count,
                    badgeColor: ZedTheme.function,
                    iconOnly: !showTabLabels
                )

                Spacer(minLength: 4)

                if workspace.bottomPanelTab == .terminal && !workspace.isTerminalHostedInEditor {
                    if !isNarrowPanel, let activeTerm = terminalManager.activeTab {
                        Text(activeTerm.currentDirectory.lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.trailing, 4)
                    }

                    ChromeGhostIconButton(
                        icon: "plus",
                        iconSize: barIcon,
                        isDisabled: workspace.isTransitioningTerminalHost || terminalManager.isRelocating,
                        helpText: L10n("terminal.newTab")
                    ) {
                        terminalManager.createTab(in: workspace.rootURL)
                    }
                    if isCompact {
                        ChromeGhostIconButton(
                            icon: "arrow.up.right.square",
                            iconSize: barIcon,
                            isDisabled: workspace.isTransitioningTerminalHost,
                            helpText: L10n("terminal.tab.moveToEditorHelp")
                        ) {
                            workspace.moveTerminalToEditorTab()
                        }
                    }
                    if !isNarrowPanel {
                        ChromeGhostIconButton(icon: "arrow.clockwise", iconSize: barIcon, helpText: L10n("terminal.restartHelp")) {
                            terminalManager.activeTab?.restart(in: workspace.rootURL)
                        }
                        ChromeGhostIconButton(icon: "trash", iconSize: barIcon, helpText: L10n("terminal.clearHelp")) {
                            terminalManager.activeTab?.clearScreen()
                        }
                    }
                } else if workspace.bottomPanelTab == .run {
                    runToolbarControls
                } else if workspace.bottomPanelTab == .problems {
                    if !isNarrowPanel && (errorCount > 0 || warningCount > 0) {
                        Text(L10n("problems.summaryFormat", errorCount, warningCount))
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                } else if workspace.bottomPanelTab == .references {
                    if !isNarrowPanel && !workspace.referenceTargetTitle.isEmpty {
                        Text(workspace.referenceTargetTitle)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.function))
                            .lineLimit(1)
                    }
                    if !isNarrowPanel && !workspace.isLoadingReferences && workspace.referenceResultSource == .localFastSearch && !workspace.referenceResults.isEmpty {
                        Text(L10n("navigation.source.localFast"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.14)))
                    }
                    if workspace.isLoadingReferences {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 12, height: 12)
                    }
                }

                if isCompact {
                    ChromeGhostIconButton(
                        icon: workspace.toolPanelDockPosition == .bottom
                            ? "rectangle.rightthird.inset.filled"
                            : "rectangle.bottomthird.inset.filled",
                        iconSize: barIcon,
                        helpText: L10n("panel.dock.toggleHelp")
                    ) {
                        workspace.toggleToolPanelDockPosition()
                    }
                    ChromeGhostIconButton(
                        icon: workspace.isToolPanelMaximized
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        iconSize: barIcon - 1,
                        isActive: workspace.isToolPanelMaximized,
                        accentColor: workspace.isToolPanelMaximized ? ZedTheme.function : nil,
                        helpText: L10n(workspace.isToolPanelMaximized ? "panel.restoreHelp" : "panel.maximizeHelp")
                    ) {
                        workspace.toggleToolPanelMaximized()
                    }
                }

                ChromeGhostIconButton(icon: "xmark", iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12), helpText: L10n("terminal.hideHelp")) {
                    workspace.onToggleTerminalAction?()
                }
            }
            .padding(.horizontal, isFloating ? 12 : 8)
            .frame(width: geo.size.width, height: isFloating ? 32 : 28)
        }
        .frame(height: isFloating ? 32 : 28)
        .background(
            isFloating
                ? Color.clear
                : Color(nsColor: ZedTheme.tabBarBackground)
        )
        .overlay(alignment: .top) {
            if !isFloating {
                ChromeHairline(opacity: isCompact ? 0.5 : 1.0)
            }
        }
        .overlay(alignment: .bottom) {
            if isFloating {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline(opacity: 0.45)
            }
        }
    }

    private func tabPill(
        tab: BottomPanelTab,
        icon: String,
        title: String,
        badgeCount: Int,
        badgeColor: NSColor,
        iconOnly: Bool = false
    ) -> some View {
        BottomPanelTabPillButton(
            isActive: workspace.bottomPanelTab == tab,
            icon: icon,
            title: title,
            badgeCount: badgeCount,
            badgeColor: badgeColor,
            iconOnly: iconOnly
        ) {
            workspace.bottomPanelTab = tab
        }
    }

    private var runToolbarControls: some View {
        let iconSz = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.12, minimum: 13)
        return HStack(spacing: 6) {
            // Grouped task selector (run / build / test / custom)
            if !taskRunner.detectedTasks.isEmpty {
                Menu {
                    ForEach([ProjectTaskKind.run, .build, .test, .custom], id: \.self) { kind in
                        let groupTasks = taskRunner.detectedTasks.filter { $0.kind == kind }
                        if !groupTasks.isEmpty {
                            Section(L10n("runner.group.\(kind.rawValue)")) {
                                ForEach(groupTasks) { task in
                                    Button {
                                        taskRunner.selectedTaskID = task.id
                                        workspace.runTask(task)
                                    } label: {
                                        HStack {
                                            Text(task.name)
                                            if task.id == taskRunner.defaultRunTaskID || task.id == taskRunner.defaultTestTaskID {
                                                Text("★")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let selected = taskRunner.selectedTask {
                        Divider()
                        Button(L10n("runner.setDefaultRun")) {
                            taskRunner.setDefaultTask(selected, forKind: .run, in: workspace.rootURL, userDefaults: workspace.userDefaults)
                        }
                        Button(L10n("runner.setDefaultTest")) {
                            taskRunner.setDefaultTask(selected, forKind: .test, in: workspace.rootURL, userDefaults: workspace.userDefaults)
                        }
                        Divider()
                        Button(L10n("runner.runInTerminal")) {
                            workspace.runTaskInTerminal(selected)
                        }
                        Button(L10n("runner.copyCommand")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(selected.command, forType: .string)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(taskRunner.selectedTask?.name ?? L10n("panel.tab.run"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            if !taskRunner.configErrors.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    .help(taskRunner.configErrors.joined(separator: "\n"))
            }

            if taskRunner.isRunning {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 12, height: 12)
                if let start = taskRunner.activeTaskStartTime {
                    TimelineView(.periodic(from: start, by: 0.5)) { context in
                        let secs = max(0, context.date.timeIntervalSince(start))
                        Text(String(format: "%.1fs", secs))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                }
                quickChip(L10n("runner.stop"), color: ZedTheme.attribute) {
                    taskRunner.stop()
                }
            } else {
                if let code = taskRunner.lastExitCode {
                    Text("exit \(code)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: code == 0 ? ZedTheme.string : ZedTheme.attribute))
                }
                if taskRunner.lastRunTask != nil || taskRunner.selectedTask != nil {
                    quickChip(L10n("runner.rerun"), color: ZedTheme.string) {
                        workspace.rerunLastTask()
                    }
                }
            }

            ChromeGhostIconButton(icon: "magnifyingglass", iconSize: iconSz, helpText: L10n("runner.searchHelp")) {
                showOutputSearch.toggle()
            }
            ChromeGhostIconButton(
                icon: taskRunner.autoScrollEnabled ? "arrow.down.to.line.compact" : "pause",
                iconSize: iconSz,
                helpText: L10n("runner.autoScrollHelp")
            ) {
                taskRunner.autoScrollEnabled.toggle()
            }
            ChromeGhostIconButton(icon: "doc.on.doc", iconSize: iconSz, helpText: L10n("runner.copyAllHelp")) {
                let text = taskRunner.outputLines.map(\.text).joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            ChromeGhostIconButton(icon: "trash", iconSize: iconSz, helpText: L10n("runner.clearHelp")) {
                taskRunner.clear()
            }
        }
    }

    private var runOutputBody: some View {
        let query = taskRunner.outputSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayedLines: [TaskOutputLine] = query.isEmpty
            ? taskRunner.outputLines
            : taskRunner.outputLines.filter { $0.text.localizedCaseInsensitiveContains(query) }

        return VStack(spacing: 0) {
            if !taskRunner.activeTaskCwd.isEmpty || taskRunner.isOutputTruncated || !taskRunner.configErrors.isEmpty {
                HStack(spacing: 8) {
                    if !taskRunner.activeTaskCwd.isEmpty {
                        Text(taskRunner.activeTaskCwd)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if taskRunner.isOutputTruncated {
                        Text(L10n("runner.outputTruncated"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .background(Color(nsColor: ZedTheme.tabBarBackground).opacity(0.6))
            }

            if showOutputSearch {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    TextField(L10n("runner.searchPlaceholder"), text: $taskRunner.outputSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    if !taskRunner.outputSearchQuery.isEmpty {
                        Text("\(displayedLines.count)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        Button { taskRunner.outputSearchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 10.5))
                        }
                        .buttonStyle(.plain)
                    }
                    Button { showOutputSearch = false } label: {
                        Image(systemName: "xmark").font(.system(size: 10.5))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color(nsColor: ZedTheme.background).opacity(0.65))
                .overlay(alignment: .bottom) { ChromeHairline(opacity: 0.4) }
            }

            Group {
                if taskRunner.outputLines.isEmpty {
                    VStack(spacing: 8) {
                        Text(L10n("runner.empty"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        if let task = taskRunner.selectedTask {
                            quickChip("\(L10n("runner.run")) \(task.name) (⌘R)", color: ZedTheme.string) {
                                workspace.runTask(task)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(displayedLines) { line in
                                    let lineColor: NSColor = {
                                        switch line.severity {
                                        case .error: return ZedTheme.attribute
                                        case .warning: return ZedTheme.typeName
                                        case .stderr: return ZedTheme.attribute.withAlphaComponent(0.88)
                                        case .stdout: return line.location != nil ? ZedTheme.function : ZedTheme.plainText
                                        }
                                    }()
                                    if let loc = line.location {
                                        Button {
                                            workspace.openFile(url: loc.url, atLine: loc.line, atColumn: loc.column)
                                        } label: {
                                            Text(line.text)
                                                .font(consoleFont)
                                                .foregroundColor(Color(nsColor: lineColor))
                                                .underline()
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                        .help("\(loc.url.lastPathComponent):\(loc.line)")
                                    } else {
                                        Text(line.text)
                                            .font(consoleFont)
                                            .foregroundColor(Color(nsColor: lineColor))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                Color.clear.frame(height: 1)
                                    .id("RUN_BOTTOM")
                                    .onAppear { isUserScrolledUp = false }
                                    .onDisappear { isUserScrolledUp = true }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .onChange(of: taskRunner.outputRevision) { _, _ in
                            if taskRunner.autoScrollEnabled && !isUserScrolledUp && query.isEmpty {
                                proxy.scrollTo("RUN_BOTTOM", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    private var problemsBody: some View {
        let allItems = workspace.allDiagnosticEntries
        let filtered = DiagnosticsFilterEngine.filter(
            entries: allItems,
            scope: problemScope,
            activeFileURL: workspace.focusedTab?.url,
            severity: problemSeverity,
            keyword: problemKeyword
        )
        let groups = DiagnosticsFilterEngine.groupByFile(filtered)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $problemScope) {
                    Text(L10n("problems.scope.workspace")).tag(ProblemScopeFilter.workspace)
                    Text(L10n("problems.scope.currentFile")).tag(ProblemScopeFilter.currentFile)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .controlSize(.small)

                Picker("", selection: $problemSeverity) {
                    Text(L10n("problems.severity.all")).tag(ProblemSeverityFilter.all)
                    Text(L10n("problems.severity.errors")).tag(ProblemSeverityFilter.errors)
                    Text(L10n("problems.severity.warnings")).tag(ProblemSeverityFilter.warnings)
                    Text(L10n("problems.severity.info")).tag(ProblemSeverityFilter.infoAndHints)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 100)
                .controlSize(.small)

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    TextField(L10n("problems.filterPlaceholder"), text: $problemKeyword)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    if !problemKeyword.isEmpty {
                        Button { problemKeyword = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background).opacity(0.6)))
                .frame(maxWidth: 220)

                Spacer()

                Text("\(filtered.count)/\(allItems.count)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                ChromeGhostIconButton(icon: "arrow.up", iconSize: 11, helpText: L10n("menu.go.previousProblem")) {
                    _ = workspace.jumpToDiagnostic(next: false)
                }
                ChromeGhostIconButton(icon: "arrow.down", iconSize: 11, helpText: L10n("menu.go.nextProblem")) {
                    _ = workspace.jumpToDiagnostic(next: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: ZedTheme.tabBarBackground).opacity(0.5))
            .overlay(alignment: .bottom) { ChromeHairline(opacity: 0.45) }

            if groups.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 20))
                        .foregroundColor(Color(nsColor: ZedTheme.string))
                    Text(L10n(allItems.isEmpty ? "problems.empty" : "problems.emptyFiltered"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 11))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                    Text(group.relativePath)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                    Text("\(group.entries.count)")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color(nsColor: ZedTheme.background).opacity(0.75)))
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)

                                ForEach(group.entries) { entry in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(alignment: .top, spacing: 8) {
                                            Image(systemName: entry.diagnostic.severity.iconName)
                                                .font(.system(size: 12.5))
                                                .foregroundColor(Color(nsColor: NSColor(hex: entry.diagnostic.severity.colorHex)))
                                                .padding(.top, 1)

                                            Button {
                                                workspace.openFile(
                                                    url: entry.fileURL,
                                                    atLine: entry.diagnostic.range.start.line + 1,
                                                    atColumn: entry.diagnostic.range.start.character + 1,
                                                    recordHistory: true
                                                )
                                            } label: {
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(entry.diagnostic.message)
                                                        .font(.system(size: 11.5))
                                                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                    HStack(spacing: 6) {
                                                        Text("\(entry.diagnostic.range.start.line + 1):\(entry.diagnostic.range.start.character + 1)")
                                                            .font(.system(size: 10.5, design: .monospaced))
                                                            .foregroundColor(Color(nsColor: ZedTheme.function))
                                                        if let source = entry.diagnostic.source, !source.isEmpty {
                                                            Text(source)
                                                                .font(.system(size: 10))
                                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                        }
                                                        if let code = entry.diagnostic.code, !code.isEmpty {
                                                            Text("[\(code)]")
                                                                .font(.system(size: 10, design: .monospaced))
                                                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                        }
                                                    }
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            Spacer(minLength: 4)

                                            ChromeGhostIconButton(icon: "lightbulb", iconSize: 11, helpText: L10n("menu.edit.quickFix")) {
                                                workspace.openFile(
                                                    url: entry.fileURL,
                                                    atLine: entry.diagnostic.range.start.line + 1,
                                                    atColumn: entry.diagnostic.range.start.character + 1,
                                                    recordHistory: true
                                                )
                                                let diag = entry.diagnostic
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                                    workspace.onRequestCodeActionsForDiagnosticAction?(diag)
                                                }
                                            }

                                            ChromeGhostIconButton(icon: "doc.on.doc", iconSize: 11, helpText: L10n("problems.copyMessage")) {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(entry.diagnostic.message, forType: .string)
                                                workspace.statusMessage = L10n("common.copied")
                                            }
                                        }
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 3)

                                        ForEach(Array(entry.diagnostic.relatedInformation.enumerated()), id: \.offset) { _, rel in
                                            if let relURL = LSPTextUtilities.fileURL(fromURI: rel.location.uri) {
                                                Button {
                                                    workspace.openFile(
                                                        url: relURL,
                                                        atLine: rel.location.range.start.line + 1,
                                                        atColumn: rel.location.range.start.character + 1,
                                                        recordHistory: true
                                                    )
                                                } label: {
                                                    HStack(spacing: 6) {
                                                        Image(systemName: "arrow.turn.down.right")
                                                            .font(.system(size: 9.5))
                                                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                        Text("\(workspace.relativePath(for: relURL)):\(rel.location.range.start.line + 1):\(rel.location.range.start.character + 1)")
                                                            .font(.system(size: 10, design: .monospaced))
                                                            .foregroundColor(Color(nsColor: ZedTheme.function))
                                                        Text(rel.message)
                                                            .font(.system(size: 10))
                                                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                                            .lineLimit(1)
                                                    }
                                                    .padding(.leading, 36)
                                                    .padding(.vertical, 1.5)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func highlightedReferencePreview(_ line: String, symbol: String) -> AttributedString {
        var attr = AttributedString(line)
        attr.foregroundColor = Color(nsColor: ZedTheme.secondaryText)
        let needle = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let range = attr.range(of: needle) else { return attr }
        attr[range].foregroundColor = Color(nsColor: ZedTheme.primaryText)
        attr[range].backgroundColor = Color(nsColor: ZedTheme.function).opacity(0.24)
        return attr
    }

    private var referencesBody: some View {
        let flatEntries = workspace.referenceResults
        let groups = ReferencesGroupingEngine.groupByFile(flatEntries)
        return Group {
            if workspace.isLoadingReferences {
                VStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(L10n("lsp.references.loading"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if flatEntries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 18))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Text(L10n("lsp.references.empty"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(groups) { group in
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 11))
                                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                        Text(group.relativePath)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                        Text("\(group.entries.count)")
                                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color(nsColor: ZedTheme.background).opacity(0.75)))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)

                                    ForEach(group.entries) { entry in
                                        let flatIdx = flatEntries.firstIndex(of: entry) ?? 0
                                        let isSelected = flatIdx == selectedReferenceIndex
                                        Button {
                                            selectedReferenceIndex = flatIdx
                                            workspace.openFile(
                                                url: entry.fileURL,
                                                atLine: entry.line,
                                                atColumn: entry.column,
                                                recordHistory: true
                                            )
                                        } label: {
                                            HStack(spacing: 8) {
                                                Text("\(entry.line):\(entry.column)")
                                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                                    .foregroundColor(Color(nsColor: ZedTheme.function))
                                                    .frame(minWidth: 42, alignment: .trailing)

                                                Text(highlightedReferencePreview(entry.preview, symbol: workspace.referenceTargetTitle))
                                                    .font(.system(size: 11.5, design: .monospaced))
                                                    .lineLimit(1)
                                                    .truncationMode(.tail)

                                                Spacer(minLength: 4)
                                            }
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 4)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4)
                                                    .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                            )
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .id(flatIdx)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: selectedReferenceIndex) { _, idx in
                        proxy.scrollTo(idx, anchor: .center)
                    }
                    .onKeyPress(.downArrow) {
                        if !flatEntries.isEmpty {
                            selectedReferenceIndex = min(selectedReferenceIndex + 1, flatEntries.count - 1)
                        }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if !flatEntries.isEmpty {
                            selectedReferenceIndex = max(selectedReferenceIndex - 1, 0)
                        }
                        return .handled
                    }
                    .onKeyPress(.return) {
                        if flatEntries.indices.contains(selectedReferenceIndex) {
                            let entry = flatEntries[selectedReferenceIndex]
                            workspace.openFile(url: entry.fileURL, atLine: entry.line, atColumn: entry.column, recordHistory: true)
                        }
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        workspace.onFocusEditorRequested?()
                        return .handled
                    }
                }
            }
        }
    }

    private func quickChip(_ title: String, color: NSColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundColor(Color(nsColor: color))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color(nsColor: ZedTheme.hoverBackground).opacity(0.65))
                .cornerRadius(4)
        }
        .buttonStyle(.plain)
    }
}

private struct CompactLayoutEnvKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isCompactLayoutStyle: Bool {
        get { self[CompactLayoutEnvKey.self] }
        set { self[CompactLayoutEnvKey.self] = newValue }
    }
}

private struct BottomPanelTabPillButton: View {
    let isActive: Bool
    let icon: String
    let title: String
    let badgeCount: Int
    let badgeColor: NSColor
    var iconOnly: Bool = false
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let tabFont = themeManager.uiCompactFontSize
        let tabIcon = ThemeManager.iconSize(forFontSize: tabFont, ratio: 1.08, minimum: 12)
        let isCompact = themeManager.windowLayoutStyle == .compact
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        Button(action: action) {
            HStack(spacing: iconOnly ? 2 : 5) {
                Image(systemName: icon)
                    .font(.system(size: tabIcon, weight: .medium))
                if !iconOnly {
                    Text(title)
                        .font(themeManager.uiSwiftUIFont(size: tabFont, weight: isActive ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(Color(nsColor: badgeColor)))
                }
            }
            .foregroundColor(Color(nsColor: isActive || isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText))
            .padding(.horizontal, iconOnly ? 5 : 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: isFloating ? 7 : 5, style: .continuous)
                    .fill(
                        isActive
                            ? (isFloating
                                ? Color(nsColor: IslandGlassPalette.activeTabCapsuleFill)
                                : (isCompact ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.6) : Color(nsColor: ZedTheme.activeTabBackground)))
                            : (isHovered
                                ? (isFloating
                                    ? Color(nsColor: IslandGlassPalette.softPillFill)
                                    : Color(nsColor: ZedTheme.hoverBackground).opacity(0.45))
                                : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: isFloating ? 7 : 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(title)
    }
}
