import AppKit
import SwiftUI

// MARK: - B4: Structured Git Diff Viewer (Unified & Side-by-Side)

struct GitDiffViewerView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    let pane: EditorPane
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var currentHunkIdx = 0

    private var context: GitDiffSessionContext? {
        guard let key = tab.virtualKey else { return nil }
        return workspace.gitWorkflow.diffSessionsByKey[key]
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        if let ctx = context {
            VStack(spacing: 0) {
                toolbar(for: ctx)
                ChromeHairline()

                if ctx.parsed.isBinary {
                    binaryPlaceholder
                } else if ctx.displayMode == .sideBySide {
                    sideBySideBody(for: ctx)
                } else {
                    HighPerformanceEditorRepresentable(workspace: workspace, activeTab: tab, pane: pane)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        } else {
            HighPerformanceEditorRepresentable(workspace: workspace, activeTab: tab, pane: pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
    }

    private func toolbar(for ctx: GitDiffSessionContext) -> some View {
        HStack(spacing: 8) {
            // Mode Switcher
            HStack(spacing: 2) {
                modeChip(L10n("git.diff.unified"), active: ctx.displayMode == .unified) {
                    workspace.setDiffDisplayMode(key: ctx.key, mode: .unified)
                }
                modeChip(L10n("git.diff.sideBySide"), active: ctx.displayMode == .sideBySide) {
                    workspace.setDiffDisplayMode(key: ctx.key, mode: .sideBySide)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.background)))

            Button {
                workspace.reloadDiffSession(key: ctx.key, ignoreWhitespace: !ctx.ignoreWhitespace)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: ctx.ignoreWhitespace ? "checkmark.square.fill" : "square")
                        .font(.system(size: 11))
                    Text(L10n("git.diff.ignoreWhitespace"))
                        .font(.system(size: 11))
                }
                .foregroundColor(Color(nsColor: ctx.ignoreWhitespace ? ZedTheme.function : ZedTheme.secondaryText))
            }
            .buttonStyle(.plain)

            if ctx.parsed.isRenamed {
                badge(L10n("git.diff.renamed"), color: ZedTheme.function)
            }
            if ctx.parsed.isBinary {
                badge(L10n("git.diff.binary"), color: ZedTheme.typeName)
            }
            if ctx.parsed.isTruncatedForPerformance {
                badge(L10n("git.diff.truncated"), color: ZedTheme.typeName)
            }

            Spacer()

            if !ctx.parsed.hunkRowIndices.isEmpty {
                Button {
                    let count = ctx.parsed.hunkRowIndices.count
                    currentHunkIdx = (currentHunkIdx - 1 + count) % count
                    scrollToHunkIfNeeded(ctx)
                } label: {
                    Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(L10n("git.diff.prevHunk"))

                Text("\(min(currentHunkIdx + 1, ctx.parsed.hunkRowIndices.count))/\(ctx.parsed.hunkRowIndices.count)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                Button {
                    let count = ctx.parsed.hunkRowIndices.count
                    currentHunkIdx = (currentHunkIdx + 1) % count
                    scrollToHunkIfNeeded(ctx)
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(L10n("git.diff.nextHunk"))
            }

            if let rel = ctx.parsed.relativePath,
               let repoDir = workspace.verifiedGitRepoTopLevel() {
                let targetURL = repoDir.appendingPathComponent(rel).standardized
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    Button {
                        workspace.openFile(url: targetURL)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 11))
                            Text(L10n("git.diff.openSource"))
                                .font(.system(size: 11))
                        }
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
    }

    private func scrollToHunkIfNeeded(_ ctx: GitDiffSessionContext) {
        guard ctx.displayMode == .unified,
              let lineIdx = GitService.parseUnifiedZeroDiff(ctx.parsed.rawUnifiedDiff)[safe: currentHunkIdx]?.newStart else {
            return
        }
        workspace.handlers(for: pane)?.jumpToLocation?(max(1, lineIdx), 1)
    }

    private var binaryPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 28))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            Text(L10n("git.diff.binaryMessage"))
                .font(.system(size: 12.5))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sideBySideBody(for ctx: GitDiffSessionContext) -> some View {
        let codeFont = themeManager.editorSwiftUIFont(size: max(11, themeManager.editorFontSize - 0.5))
        return ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ctx.parsed.rows) { row in
                        if row.oldKind == .header {
                            Text(row.oldText)
                                .font(codeFont)
                                .foregroundColor(Color(nsColor: ZedTheme.function))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color(nsColor: ZedTheme.activeTabBackground))
                                .id(row.id)
                        } else {
                            HStack(spacing: 0) {
                                diffCell(
                                    lineNumber: row.oldLineNumber,
                                    text: row.oldText,
                                    kind: row.oldKind,
                                    font: codeFont
                                )
                                Rectangle()
                                    .fill(Color(nsColor: ZedTheme.border))
                                    .frame(width: 1)
                                diffCell(
                                    lineNumber: row.newLineNumber,
                                    text: row.newText,
                                    kind: row.newKind,
                                    font: codeFont
                                )
                            }
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                workspace.jumpToSourceFromDiffRow(row, in: ctx)
                            }
                            .id(row.id)
                        }
                    }
                }
            }
            .onChange(of: currentHunkIdx) { _, idx in
                if let rowIdx = ctx.parsed.hunkRowIndices[safe: idx],
                   let rowID = ctx.parsed.rows[safe: rowIdx]?.id {
                    proxy.scrollTo(rowID, anchor: .top)
                }
            }
        }
        .background(Color(nsColor: ZedTheme.background))
    }

    private func diffCell(lineNumber: Int?, text: String, kind: GitDiffLineKind, font: Font) -> some View {
        let bg: Color
        switch kind {
        case .added: bg = Color(nsColor: ZedTheme.string).opacity(0.14)
        case .deleted: bg = Color(nsColor: ZedTheme.attribute).opacity(0.14)
        case .empty: bg = Color(nsColor: ZedTheme.border).opacity(0.12)
        default: bg = Color.clear
        }
        return HStack(spacing: 6) {
            Text(lineNumber.map { "\($0)" } ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.gutterText))
                .frame(width: 38, alignment: .trailing)
            Text(text.isEmpty ? " " : text)
                .font(font)
                .foregroundColor(Color(nsColor: ZedTheme.plainText))
                .frame(minWidth: 380, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(bg)
    }

    private func modeChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .foregroundColor(Color(nsColor: active ? ZedTheme.pillText : ZedTheme.secondaryText))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(active ? Color(nsColor: ZedTheme.pillBackground) : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private func badge(_ title: String, color: NSColor) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundColor(Color(nsColor: color))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: color).opacity(0.15)))
    }
}

// MARK: - B5: Merge Conflict Resolution Banner

struct MergeConflictBannerView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    let pane: EditorPane
    @State private var activeConflictIdx = 0

    var body: some View {
        let parsed = GitMergeConflictParser.parse(in: tab.content)
        if !parsed.blocks.isEmpty || parsed.hasMalformedMarkers {
            let safeIdx = parsed.blocks.isEmpty ? 0 : min(activeConflictIdx, parsed.blocks.count - 1)
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))

                if parsed.blocks.isEmpty && parsed.hasMalformedMarkers {
                    Text(L10n("git.conflict.malformed"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                } else {
                    Text(L10n("git.conflict.bannerFormat", safeIdx + 1, parsed.blocks.count))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    if parsed.hasMalformedMarkers {
                        Text(L10n("git.conflict.hasMalformedNote"))
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    }
                }

                Spacer()

                if !parsed.blocks.isEmpty {
                    let block = parsed.blocks[safeIdx]
                    Button {
                        activeConflictIdx = (safeIdx - 1 + parsed.blocks.count) % parsed.blocks.count
                        workspace.handlers(for: pane)?.jumpToLocation?(parsed.blocks[activeConflictIdx].startLine + 1, 1)
                    } label: {
                        Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("git.conflict.prev"))

                    Button {
                        activeConflictIdx = (safeIdx + 1) % parsed.blocks.count
                        workspace.handlers(for: pane)?.jumpToLocation?(parsed.blocks[activeConflictIdx].startLine + 1, 1)
                    } label: {
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("git.conflict.next"))

                    actionButton(L10n("git.conflict.keepCurrent"), color: ZedTheme.string) {
                        workspace.resolveMergeConflict(inTabID: tab.id, block: block, strategy: .keepCurrent, pane: pane)
                    }
                    actionButton(L10n("git.conflict.keepIncoming"), color: ZedTheme.function) {
                        workspace.resolveMergeConflict(inTabID: tab.id, block: block, strategy: .keepIncoming, pane: pane)
                    }
                    actionButton(L10n("git.conflict.keepBoth"), color: ZedTheme.typeName) {
                        workspace.resolveMergeConflict(inTabID: tab.id, block: block, strategy: .keepBoth, pane: pane)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: ZedTheme.attribute).opacity(0.12))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.attribute).opacity(0.45))
                    .frame(height: 1)
            }
        }
    }

    private func actionButton(_ title: String, color: NSColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(Color(nsColor: color))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: color).opacity(0.16)))
        }
        .buttonStyle(.plain)
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
