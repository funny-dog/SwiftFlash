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

    private var consoleFont: Font {
        themeManager.editorSwiftUIFont(size: max(11, themeManager.editorFontSize - 1))
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        VStack(spacing: 0) {
            panelHeader

            switch workspace.bottomPanelTab {
            case .terminal:
                IntegratedTerminalView(workspace: workspace, manager: terminalManager)
            case .run:
                runOutputBody
            case .problems:
                problemsBody
            case .references:
                referencesBody
            }
        }
        .background(isFloating ? Color.clear : Color(nsColor: ZedTheme.sidebarBackground))
    }

    private var panelHeader: some View {
        HStack(spacing: 8) {
            tabPill(
                tab: .terminal,
                icon: "terminal.fill",
                title: L10n("panel.tab.terminal"),
                badgeCount: terminalManager.tabs.count > 1 ? terminalManager.tabs.count : 0,
                badgeColor: ZedTheme.function
            )

            tabPill(
                tab: .run,
                icon: taskRunner.isRunning ? "play.circle.fill" : "play.fill",
                title: L10n("panel.tab.run"),
                badgeCount: 0,
                badgeColor: ZedTheme.function
            )

            let errorCount = workspace.totalErrorCount
            let warningCount = workspace.totalWarningCount
            tabPill(
                tab: .problems,
                icon: "exclamationmark.triangle",
                title: L10n("panel.tab.problems"),
                badgeCount: errorCount + warningCount,
                badgeColor: errorCount > 0 ? NSColor(hex: 0xE06C75) : NSColor(hex: 0xE5C07B)
            )

            tabPill(
                tab: .references,
                icon: "point.3.connected.trianglepath.dotted",
                title: L10n("panel.tab.references"),
                badgeCount: workspace.referenceResults.count,
                badgeColor: ZedTheme.function
            )

            Spacer()

            if workspace.bottomPanelTab == .terminal {
                if let activeTerm = terminalManager.activeTab {
                    Text(activeTerm.currentDirectory.lastPathComponent)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.trailing, 4)
                }

                let barIcon = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.12, minimum: 13)
                ChromeGhostIconButton(icon: "plus", iconSize: barIcon, helpText: L10n("terminal.newTab")) {
                    terminalManager.createTab(in: workspace.rootURL)
                }
                ChromeGhostIconButton(icon: "arrow.clockwise", iconSize: barIcon, helpText: L10n("terminal.restartHelp")) {
                    terminalManager.activeTab?.restart(in: workspace.rootURL)
                }
                ChromeGhostIconButton(icon: "trash", iconSize: barIcon, helpText: L10n("terminal.clearHelp")) {
                    terminalManager.activeTab?.clearScreen()
                }
            } else if workspace.bottomPanelTab == .run {
                if !taskRunner.activeTaskName.isEmpty {
                    Text(taskRunner.activeTaskName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if taskRunner.isRunning {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 12, height: 12)
                    quickChip(L10n("runner.stop"), color: ZedTheme.attribute) {
                        taskRunner.stop()
                    }
                } else if let task = taskRunner.selectedTask {
                    quickChip(L10n("runner.rerun"), color: ZedTheme.string) {
                        workspace.runTask(task)
                    }
                }
                ChromeGhostIconButton(icon: "trash", iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.12, minimum: 13), helpText: L10n("runner.clearHelp")) {
                    taskRunner.clear()
                }
            } else if workspace.bottomPanelTab == .problems {
                if errorCount > 0 || warningCount > 0 {
                    Text(L10n("problems.summaryFormat", errorCount, warningCount))
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
            } else if workspace.bottomPanelTab == .references {
                if !workspace.referenceTargetTitle.isEmpty {
                    Text(workspace.referenceTargetTitle)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                if workspace.isLoadingReferences {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 12, height: 12)
                }
            }

            ChromeGhostIconButton(icon: "xmark", iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12), helpText: L10n("terminal.hideHelp")) {
                workspace.onToggleTerminalAction?()
            }
        }
        .padding(.horizontal, themeManager.windowLayoutStyle == .floatingIslands ? 12 : 10)
        .frame(height: themeManager.windowLayoutStyle == .floatingIslands ? 32 : 28)
        .background(
            themeManager.windowLayoutStyle == .floatingIslands
                ? Color.clear
                : Color(nsColor: ZedTheme.tabBarBackground)
        )
        .overlay(alignment: .top) {
            if themeManager.windowLayoutStyle != .floatingIslands {
                ChromeHairline()
            }
        }
        .overlay(alignment: .bottom) {
            if themeManager.windowLayoutStyle == .floatingIslands {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline(opacity: 0.5)
            }
        }
    }

    private func tabPill(
        tab: BottomPanelTab,
        icon: String,
        title: String,
        badgeCount: Int,
        badgeColor: NSColor
    ) -> some View {
        BottomPanelTabPillButton(
            isActive: workspace.bottomPanelTab == tab,
            icon: icon,
            title: title,
            badgeCount: badgeCount,
            badgeColor: badgeColor
        ) {
            workspace.bottomPanelTab = tab
        }
    }

    private var runOutputBody: some View {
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
                            ForEach(taskRunner.outputLines) { line in
                                if let loc = line.location {
                                    Button {
                                        workspace.openFile(url: loc.url, atLine: loc.line, atColumn: loc.column)
                                    } label: {
                                        Text(line.text)
                                            .font(consoleFont)
                                            .foregroundColor(Color(nsColor: line.isError ? ZedTheme.attribute : ZedTheme.function))
                                            .underline()
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)
                                    .help("\(loc.url.lastPathComponent):\(loc.line)")
                                } else {
                                    Text(line.text)
                                        .font(consoleFont)
                                        .foregroundColor(Color(nsColor: line.isError ? ZedTheme.attribute : ZedTheme.plainText))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            Color.clear.frame(height: 1).id("RUN_BOTTOM")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: taskRunner.outputRevision) { _, _ in
                        proxy.scrollTo("RUN_BOTTOM", anchor: .bottom)
                    }
                }
            }
        }
    }

    private var problemsBody: some View {
        let items = workspace.allDiagnosticEntries
        return Group {
            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 20))
                        .foregroundColor(Color(nsColor: ZedTheme.string))
                    Text(L10n("problems.empty"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(items) { entry in
                            Button {
                                workspace.openFile(
                                    url: entry.fileURL,
                                    atLine: entry.diagnostic.range.start.line + 1,
                                    atColumn: entry.diagnostic.range.start.character + 1
                                )
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: entry.diagnostic.severity.iconName)
                                        .font(.system(size: 13))
                                        .foregroundColor(Color(nsColor: NSColor(hex: entry.diagnostic.severity.colorHex)))

                                    Text(entry.diagnostic.message)
                                        .font(.system(size: 12))
                                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 10)

                                    if let source = entry.diagnostic.source {
                                        Text(source)
                                            .font(.system(size: 10.5))
                                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    }

                                    Text("\(entry.relativePath):\(entry.diagnostic.range.start.line + 1):\(entry.diagnostic.range.start.character + 1)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private var referencesBody: some View {
        Group {
            if workspace.isLoadingReferences {
                VStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(L10n("lsp.references.loading"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if workspace.referenceResults.isEmpty {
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
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(workspace.referenceResults) { entry in
                            Button {
                                workspace.openFile(
                                    url: entry.fileURL,
                                    atLine: entry.line,
                                    atColumn: entry.column
                                )
                            } label: {
                                HStack(spacing: 8) {
                                    Text("\(entry.relativePath):\(entry.line):\(entry.column)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                        .lineLimit(1)

                                    Text(entry.preview)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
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

private struct BottomPanelTabPillButton: View {
    let isActive: Bool
    let icon: String
    let title: String
    let badgeCount: Int
    let badgeColor: NSColor
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let tabFont = themeManager.uiCompactFontSize
        let tabIcon = ThemeManager.iconSize(forFontSize: tabFont, ratio: 1.08, minimum: 12)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: tabIcon, weight: .medium))
                Text(title)
                    .font(themeManager.uiSwiftUIFont(size: tabFont, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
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
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: themeManager.windowLayoutStyle == .floatingIslands ? 7 : 5, style: .continuous)
                    .fill(
                        isActive
                            ? (themeManager.windowLayoutStyle == .floatingIslands
                                ? Color(nsColor: IslandGlassPalette.activeTabCapsuleFill)
                                : Color(nsColor: ZedTheme.activeTabBackground))
                            : (isHovered
                                ? (themeManager.windowLayoutStyle == .floatingIslands
                                    ? Color(nsColor: IslandGlassPalette.softPillFill)
                                    : Color(nsColor: ZedTheme.hoverBackground).opacity(0.65))
                                : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: themeManager.windowLayoutStyle == .floatingIslands ? 7 : 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}
