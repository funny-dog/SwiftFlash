import AppKit
import SwiftUI

// MARK: - IntegratedTerminalView (Multi-Tab Real PTY)

struct IntegratedTerminalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject var manager: TerminalTabManager
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        VStack(spacing: 0) {
            if manager.tabs.count > 1 {
                HStack(spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(manager.tabs.enumerated()), id: \.element.id) { idx, tab in
                                let isActive = tab.id == manager.activeTab?.id
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(Color(nsColor: tab.isAlive ? ZedTheme.string : ZedTheme.mutedText))
                                        .frame(width: 5.5, height: 5.5)
                                    Text("\(idx + 1): \(tab.title)")
                                        .font(.system(size: 11, weight: isActive ? .semibold : .regular, design: .monospaced))
                                        .foregroundColor(Color(nsColor: isActive ? ZedTheme.primaryText : ZedTheme.secondaryText))
                                        .lineLimit(1)
                                    Button {
                                        manager.closeTab(id: tab.id, fallbackDirectory: workspace.rootURL)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10.5, weight: .semibold))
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
                                .onTapGesture {
                                    manager.activeTabID = tab.id
                                }
                            }
                        }
                    }
                    Spacer(minLength: 4)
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

            if let activeSession = manager.activeTab {
                PTYTerminalRepresentable(
                    session: activeSession,
                    workspaceRootURL: workspace.rootURL,
                    onOpenFileLocation: { location in
                        workspace.openFile(
                            url: location.url,
                            atLine: location.line,
                            atColumn: location.column,
                            recordHistory: true
                        )
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    themeManager.windowLayoutStyle == .floatingIslands
                        ? Color.clear
                        : Color(nsColor: ZedTheme.sidebarBackground)
                )
            }
        }
        .onChange(of: workspace.rootURL) { _, newRoot in
            manager.syncWorkspaceDirectory(newRoot)
        }
    }
}
