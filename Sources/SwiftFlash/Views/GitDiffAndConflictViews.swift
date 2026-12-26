import AppKit
import SwiftUI

// MARK: - B4: Structured Git Diff Viewer (Unified & Side-by-Side)

struct GitDiffViewerView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    let pane: EditorPane
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var currentHunkIdx = 0
    @State private var scrollLink = DiffScrollLink()
    @State private var expandedFoldIDs: Set<String> = []
    @State private var unifiedJumpTargetID: String? = nil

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

                switch ctx.loadState {
                case .loading:
                    if ctx.parsed.rawUnifiedDiff.isEmpty && ctx.parsed.rows.isEmpty {
                        loadingPlaceholder
                    } else {
                        diffReadyBody(for: ctx)
                    }
                case .timedOut(let message):
                    errorPlaceholder(
                        icon: "clock.badge.exclamationmark",
                        title: L10n("git.diff.timeoutTitle"),
                        message: message,
                        detail: nil,
                        ctx: ctx
                    )
                case .failed(let message, let detail, _):
                    errorPlaceholder(
                        icon: "exclamationmark.triangle.fill",
                        title: L10n("git.diff.errorTitle"),
                        message: message,
                        detail: detail == message ? nil : detail,
                        ctx: ctx
                    )
                case .ready:
                    diffReadyBody(for: ctx)
                }
            }
            .onChange(of: tab.contentVersion) { currentHunkIdx = 0; expandedFoldIDs.removeAll() }
            .onChange(of: ctx.key) { currentHunkIdx = 0; expandedFoldIDs.removeAll() }
        } else {
            HighPerformanceEditorRepresentable(workspace: workspace, activeTab: tab, pane: pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
    }

    @ViewBuilder
    private func diffReadyBody(for ctx: GitDiffSessionContext) -> some View {
        let externalConflict: ExternalConflictDiffContext? = {
            if case .externalConflict(let conflict) = ctx.origin { return conflict }
            return nil
        }()
        let liveLocalStaleReason: String? = {
            guard let conflict = externalConflict, !conflict.isResolved else { return nil }
            guard let orig = workspace.openTabs.first(where: { $0.id == conflict.tabID }) else {
                return L10n("editor.externalConflict.staleTabClosed")
            }
            if orig.contentVersion != conflict.localContentVersion {
                return L10n("editor.externalConflict.staleLocalChanged")
            }
            return nil
        }()
        let effectiveStaleReason = externalConflict?.isResolved == true ? nil : (externalConflict?.staleReason ?? liveLocalStaleReason)

        VStack(spacing: 0) {
            if let conflict = externalConflict {
                if conflict.isResolved, let message = conflict.resolvedMessage {
                    noticeBanner(
                        icon: "checkmark.circle.fill",
                        text: message,
                        color: ZedTheme.string
                    )
                } else if let staleReason = effectiveStaleReason {
                    externalConflictStaleBanner(reason: staleReason, ctx: ctx)
                }
                if conflict.metadataDiffers, conflict.diskIssueMessage == nil {
                    let diskMeta = [conflict.diskEncodingName, conflict.diskHadUTF8BOM == true ? "BOM" : nil, conflict.diskLineEndingLabel]
                        .compactMap { $0 }.joined(separator: " · ")
                    let localMeta = [conflict.localEncodingName, conflict.localHadUTF8BOM ? "BOM" : nil, conflict.localLineEndingLabel]
                        .compactMap { $0 }.joined(separator: " · ")
                    noticeBanner(
                        icon: "info.circle",
                        text: L10n("editor.externalConflict.metadataDiffFormat", diskMeta, localMeta),
                        color: ZedTheme.function
                    )
                }
            }

            if let conflict = externalConflict, let issue = conflict.diskIssueMessage {
                externalConflictIssuePlaceholder(issue: issue, conflict: conflict, ctx: ctx)
            } else if ctx.parsed.rawUnifiedDiff.isEmpty {
                VStack(spacing: 8) {
                    Text(externalConflict?.metadataDiffers == true
                         ? L10n("editor.externalConflict.equalTextDifferentMeta")
                         : L10n("compare.equal"))
                        .foregroundStyle(.secondary)
                    if let conflict = externalConflict {
                        Text(L10n("editor.externalConflict.localPreservedHint", conflict.fileURL.lastPathComponent))
                            .font(.system(size: 11.5))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if ctx.parsed.isBinary {
                binaryPlaceholder(for: ctx)
            } else {
                if ctx.parsed.isTruncatedForPerformance {
                    noticeBanner(
                        icon: "scissors",
                        text: L10n("git.diff.truncatedBanner"),
                        color: ZedTheme.typeName
                    )
                }
                if ctx.parsed.hasBinaryFiles {
                    let count = max(1, ctx.parsed.binaryFileSections.count)
                    noticeBanner(
                        icon: "doc.zipper",
                        text: L10n("git.diff.mixedBinaryNoticeFormat", count),
                        color: ZedTheme.secondaryText
                    )
                }
                if ctx.parsed.fileSections.count > 1 {
                    fileJumpStrip(for: ctx)
                    ChromeHairline()
                }
                if ctx.displayMode == .sideBySide {
                    sideBySideBody(for: ctx)
                } else {
                    unifiedBody(for: ctx)
                }
            }
        }
    }

    private func externalConflictStaleBanner(reason: String, ctx: GitDiffSessionContext) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(Color(nsColor: ZedTheme.typeName))
            Text(reason)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                workspace.reloadDiffSession(key: ctx.key, ignoreWhitespace: ctx.ignoreWhitespace)
            } label: {
                Text(L10n("editor.externalConflict.refreshDiff"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.pillText))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: ZedTheme.typeName).opacity(0.14))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: ZedTheme.typeName).opacity(0.45)).frame(height: 1)
        }
    }

    private func externalConflictIssuePlaceholder(
        issue: String,
        conflict: ExternalConflictDiffContext,
        ctx: GitDiffSessionContext
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundColor(Color(nsColor: ZedTheme.typeName))
            Text(L10n("editor.externalConflict.diskUnavailableTitle"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            Text(issue)
                .font(.system(size: 12))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
            Text(L10n("editor.externalConflict.localPreservedHint", conflict.fileURL.lastPathComponent))
                .font(.system(size: 11.5))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button {
                    workspace.returnToTabFromExternalConflict(key: ctx.key)
                } label: {
                    Text(L10n("editor.externalConflict.returnToEditor"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.pillBackground)))
                        .foregroundColor(Color(nsColor: ZedTheme.pillText))
                }
                .buttonStyle(.plain)

                Button {
                    workspace.reloadDiffSession(key: ctx.key, ignoreWhitespace: ctx.ignoreWhitespace)
                } label: {
                    Text(L10n("editor.externalConflict.refreshDiff"))
                        .font(.system(size: 11.5))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.background)))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func noticeBanner(icon: String, text: String, color: NSColor) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: color))
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: color).opacity(0.1))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(height: 1)
        }
    }

    private var loadingPlaceholder: some View {
        VStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(L10n("git.diff.loading"))
                .font(.system(size: 12))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorPlaceholder(
        icon: String,
        title: String,
        message: String,
        detail: String?,
        ctx: GitDiffSessionContext
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundColor(Color(nsColor: ZedTheme.attribute))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            if let detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }
            Button {
                workspace.reloadDiffSession(key: ctx.key, ignoreWhitespace: ctx.ignoreWhitespace)
            } label: {
                Text(L10n("git.diff.retry"))
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: ZedTheme.pillBackground)))
                    .foregroundColor(Color(nsColor: ZedTheme.pillText))
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toolbar(for ctx: GitDiffSessionContext) -> some View {
        ViewThatFits(in: .horizontal) {
            toolbarContent(for: ctx)
            ScrollView(.horizontal, showsIndicators: false) {
                toolbarContent(for: ctx)
            }
        }
        .background(Color(nsColor: ZedTheme.tabBarBackground))
    }

    private func toolbarContent(for ctx: GitDiffSessionContext) -> some View {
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
            if ctx.parsed.hasBinaryFiles {
                badge(L10n("git.diff.binary"), color: ZedTheme.typeName)
            }
            if ctx.parsed.isTruncatedForPerformance {
                badge(L10n("git.diff.truncated"), color: ZedTheme.typeName)
            }

            Spacer()

            if !ctx.parsed.hunkRowIndices.isEmpty {
                let allFoldIDs = DiffFolder.allFoldableIDs(in: ctx.parsed.rows)
                if !allFoldIDs.isEmpty {
                    let allExpanded = allFoldIDs.allSatisfy { expandedFoldIDs.contains($0) }
                    Button {
                        if allExpanded {
                            expandedFoldIDs.removeAll()
                        } else {
                            expandedFoldIDs = Set(allFoldIDs)
                        }
                    } label: {
                        Text(L10n(allExpanded ? "git.diff.collapseAll" : "git.diff.expandAll"))
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                }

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

            if case .externalConflict(let conflict) = ctx.origin {
                let localChanged: Bool = {
                    guard !conflict.isResolved else { return false }
                    guard let orig = workspace.openTabs.first(where: { $0.id == conflict.tabID }) else { return true }
                    return orig.contentVersion != conflict.localContentVersion
                }()
                let disableMutatingActions = conflict.isResolved || conflict.isStale || localChanged

                Button {
                    workspace.reloadDiffSession(key: ctx.key, ignoreWhitespace: ctx.ignoreWhitespace)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10.5))
                        Text(L10n("editor.externalConflict.refreshDiff")).font(.system(size: 11))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button {
                    workspace.returnToTabFromExternalConflict(key: ctx.key)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 10.5))
                        Text(L10n("editor.externalConflict.returnToEditor")).font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button {
                    workspace.applyExternalConflictReload(fromDiffKey: ctx.key)
                } label: {
                    Text(L10n("editor.externalConflict.reload"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.pillText))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(disableMutatingActions || conflict.diskIssueMessage != nil)
                .opacity((disableMutatingActions || conflict.diskIssueMessage != nil) ? 0.45 : 1)

                Button {
                    workspace.applyExternalConflictKeepLocal(fromDiffKey: ctx.key)
                } label: {
                    Text(L10n("editor.externalConflict.keepLocal"))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(disableMutatingActions)
                .opacity(disableMutatingActions ? 0.45 : 1)
            } else if let targetURL = workspace.resolvedDiffOpenSourceURL(in: ctx, activeHunkIndex: currentHunkIdx) {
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
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func scrollToHunkIfNeeded(_ ctx: GitDiffSessionContext) {
        if ctx.displayMode == .unified {
            guard let origIdx = ctx.parsed.hunkRowIndices[safe: currentHunkIdx],
                  let row = ctx.parsed.rows[safe: origIdx] else { return }
            unifiedJumpTargetID = "u-h-\(row.id)"
            return
        }
    }

    private func fileJumpStrip(for ctx: GitDiffSessionContext) -> some View {
        let font = themeManager.editorFont(size: max(11, themeManager.editorFontSize - 0.5))
        let rowHeight = themeManager.computedLineHeight(for: font)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text(L10n("git.diff.fileCountFormat", ctx.parsed.fileSections.count))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                ForEach(ctx.parsed.fileSections) { section in
                    let label = section.displayPath.map { ($0 as NSString).lastPathComponent } ?? "file"
                    Button {
                        jumpToFileSection(section, in: ctx, rowHeight: rowHeight)
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: label)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            if !section.hunkRowIndices.isEmpty {
                                Text("\(section.hunkRowIndices.count)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.function))
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(section.displayPath ?? label)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .background(Color(nsColor: ZedTheme.sidebarBackground))
    }

    private func jumpToFileSection(_ section: GitDiffFileSection, in ctx: GitDiffSessionContext, rowHeight: CGFloat) {
        guard let row = ctx.parsed.rows[safe: section.startRowIndex] else { return }
        if ctx.displayMode == .unified {
            unifiedJumpTargetID = "u-h-\(row.id)"
        } else {
            let displayItems = DiffFolder.foldRows(ctx.parsed.rows, expandedIDs: expandedFoldIDs)
            if let visIdx = DiffFolder.visibleIndex(forOriginalRowIndex: row.id, in: displayItems) {
                scrollLink.scroll(to: CGFloat(visIdx) * rowHeight)
            }
        }
    }

    private func unifiedBody(for ctx: GitDiffSessionContext) -> some View {
        let font = themeManager.editorFont(size: max(11, themeManager.editorFontSize - 0.5))
        let rowHeight = themeManager.computedLineHeight(for: font)
        let entries = DiffFolder.unifiedItems(from: ctx.parsed.rows, expandedIDs: expandedFoldIDs)

        return ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .foldedRegion(let id, let hiddenCount, _, _):
                            Button {
                                expandedFoldIDs.insert(id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.up.and.down.text.horizontal")
                                        .font(.system(size: 10))
                                    Text(L10n("git.diff.foldedLinesFormat", hiddenCount))
                                        .font(.system(size: 10.5, weight: .medium))
                                    Spacer(minLength: 0)
                                }
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .padding(.horizontal, 12)
                                .frame(minWidth: 600, maxWidth: .infinity, alignment: .leading)
                                .frame(height: rowHeight)
                                .background(Color(nsColor: ZedTheme.activeTabBackground).opacity(0.65))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(id)

                        case .line(let id, let kind, let oldLine, let newLine, let text, let segments, let sourceRow):
                            let isFileHeader = text.hasPrefix("diff --git ")
                            HStack(spacing: 6) {
                                if kind != .header {
                                    Text(oldLine.map(String.init) ?? "")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.gutterText))
                                        .frame(width: 34, alignment: .trailing)
                                    Text(newLine.map(String.init) ?? "")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.gutterText))
                                        .frame(width: 34, alignment: .trailing)
                                    Text(kind == .added ? "+" : (kind == .deleted ? "-" : " "))
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: kind == .added ? ZedTheme.string : (kind == .deleted ? ZedTheme.attribute : ZedTheme.mutedText)))
                                        .frame(width: 10)
                                }
                                if let segments {
                                    let highlightColor = (kind == .deleted ? ZedTheme.attribute : ZedTheme.string).withAlphaComponent(0.32)
                                    Text(DiffWordDiffer.attributedString(
                                        for: segments,
                                        textColor: ZedTheme.plainText,
                                        highlightBackground: highlightColor
                                    ))
                                    .font(Font(font))
                                    .lineLimit(1)
                                } else {
                                    Text(verbatim: text)
                                        .font(Font(font))
                                        .lineLimit(1)
                                        .foregroundColor(Color(nsColor: kind == .header ? ZedTheme.function : ZedTheme.plainText))
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .frame(minWidth: 600, maxWidth: .infinity, alignment: .leading)
                            .frame(height: rowHeight)
                            .background(
                                isFileHeader
                                    ? Color(nsColor: ZedTheme.tabBarBackground)
                                    : (kind == .added
                                        ? Color(nsColor: ZedTheme.string).opacity(0.13)
                                        : (kind == .deleted
                                            ? Color(nsColor: ZedTheme.attribute).opacity(0.13)
                                            : (kind == .header ? Color(nsColor: ZedTheme.activeTabBackground) : Color.clear)))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                if kind != .header {
                                    workspace.jumpToSourceFromDiffRow(sourceRow, in: ctx, left: kind == .deleted)
                                }
                            }
                            .id(id)
                        }
                    }
                }
            }
            .background(Color(nsColor: ZedTheme.background))
            .onChange(of: unifiedJumpTargetID) { _, target in
                guard let target else { return }
                proxy.scrollTo(target, anchor: .top)
                unifiedJumpTargetID = nil
            }
        }
    }

    private func binaryPlaceholder(for ctx: GitDiffSessionContext) -> some View {
        let names = ctx.parsed.binaryFileSections.compactMap(\.displayPath)
        return VStack(spacing: 8) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 28))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            Text(L10n("git.diff.binaryMessage"))
                .font(.system(size: 12.5))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            if !names.isEmpty {
                Text(verbatim: names.joined(separator: ", "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sideBySideBody(for ctx: GitDiffSessionContext) -> some View {
        let font = themeManager.editorFont(size: max(11, themeManager.editorFontSize - 0.5))
        let height = themeManager.computedLineHeight(for: font)
        let displayItems = DiffFolder.foldRows(ctx.parsed.rows, expandedIDs: expandedFoldIDs)
        return HStack(spacing: 0) {
            ForEach([true, false], id: \.self) { left in
                VStack(spacing: 0) {
                    if case .files(let before, let after) = ctx.origin {
                        fileHeading(left ? before : after)
                    } else if case .externalConflict(let conflict) = ctx.origin {
                        externalConflictHeading(conflict: conflict, isDiskLeft: left)
                    }
                    DiffColumn(
                        items: displayItems,
                        left: left,
                        font: Font(font),
                        rowHeight: height,
                        link: scrollLink,
                        onExpandFold: { id in expandedFoldIDs.insert(id) }
                    ) { row in
                        workspace.jumpToSourceFromDiffRow(row, in: ctx, left: left)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                if left { Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(width: 1) }
            }
        }
        .id(tab.id)
        .id(tab.contentVersion)
        .onChange(of: currentHunkIdx) { _, idx in
            if let origRowIdx = ctx.parsed.hunkRowIndices[safe: idx],
               let targetRow = ctx.parsed.rows[safe: origRowIdx],
               let visIdx = DiffFolder.visibleIndex(forOriginalRowIndex: targetRow.id, in: displayItems) {
                scrollLink.scroll(to: CGFloat(visIdx) * height)
            }
        }
        .background(Color(nsColor: ZedTheme.background))
    }

    private func fileHeading(_ url: URL) -> some View {
        Text(verbatim: url.path)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1).truncationMode(.head)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading).help(url.path)
            .background(Color(nsColor: ZedTheme.tabBarBackground))
    }

    private func externalConflictHeading(conflict: ExternalConflictDiffContext, isDiskLeft: Bool) -> some View {
        let meta = isDiskLeft
            ? [conflict.diskEncodingName, conflict.diskHadUTF8BOM == true ? "BOM" : nil, conflict.diskLineEndingLabel]
                .compactMap { $0 }.joined(separator: " · ")
            : [conflict.localEncodingName, conflict.localHadUTF8BOM ? "BOM" : nil, conflict.localLineEndingLabel]
                .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            Image(systemName: isDiskLeft ? "externaldrive" : "pencil.line")
                .font(.system(size: 10.5))
                .foregroundColor(Color(nsColor: isDiskLeft ? ZedTheme.function : ZedTheme.typeName))
            Text(isDiskLeft ? conflict.diskLabel : conflict.localLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if !meta.isEmpty {
                Text(meta)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(conflict.fileURL.path)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
        .overlay(alignment: .bottom) {
            ChromeHairline(opacity: 0.6)
        }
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
        let _ = workspace.gitWorkflow.mergeConflictRefreshRevision
        let capturedVersion = tab.contentVersion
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
                        navigateConflict(step: -1, fallbackIndex: safeIdx)
                    } label: {
                        Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("git.conflict.prev"))

                    Button {
                        navigateConflict(step: 1, fallbackIndex: safeIdx)
                    } label: {
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help(L10n("git.conflict.next"))

                    actionButton(L10n("git.conflict.keepCurrent"), color: ZedTheme.string) {
                        workspace.resolveMergeConflict(
                            inTabID: tab.id,
                            block: block,
                            strategy: .keepCurrent,
                            pane: pane,
                            expectedContentVersion: capturedVersion
                        )
                    }
                    actionButton(L10n("git.conflict.keepIncoming"), color: ZedTheme.function) {
                        workspace.resolveMergeConflict(
                            inTabID: tab.id,
                            block: block,
                            strategy: .keepIncoming,
                            pane: pane,
                            expectedContentVersion: capturedVersion
                        )
                    }
                    actionButton(L10n("git.conflict.keepBoth"), color: ZedTheme.typeName) {
                        workspace.resolveMergeConflict(
                            inTabID: tab.id,
                            block: block,
                            strategy: .keepBoth,
                            pane: pane,
                            expectedContentVersion: capturedVersion
                        )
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

    private func navigateConflict(step: Int, fallbackIndex: Int) {
        let liveParsed = GitMergeConflictParser.parse(in: tab.content)
        guard !liveParsed.blocks.isEmpty else {
            workspace.gitWorkflow.mergeConflictRefreshRevision &+= 1
            return
        }
        let baseIdx = min(fallbackIndex, liveParsed.blocks.count - 1)
        let nextIdx = (baseIdx + step + liveParsed.blocks.count) % liveParsed.blocks.count
        activeConflictIdx = nextIdx
        workspace.handlers(for: pane)?.jumpToLocation?(liveParsed.blocks[nextIdx].startLine + 1, 1)
        workspace.gitWorkflow.mergeConflictRefreshRevision &+= 1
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
