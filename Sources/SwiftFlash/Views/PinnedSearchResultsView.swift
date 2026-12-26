import AppKit
import SwiftUI

struct PinnedSearchResultsView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var collapsedFilePaths: Set<String> = []
    @State private var selectedMatchID: UUID? = nil

    private var session: PinnedSearchResultSession? {
        guard let key = tab.virtualKey else { return nil }
        return workspace.searchState.pinnedSessionsByKey[key]
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        if let session {
            VStack(spacing: 0) {
                toolbar(session: session)
                ChromeHairline()

                if session.isTruncated {
                    noticeBanner(
                        icon: "scissors",
                        text: L10n("search.pinned.truncatedNotice"),
                        color: ZedTheme.typeName
                    )
                }

                if let warning = session.lastValidationWarning {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        Text(warning)
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            workspace.rerunPinnedSearchInSidebar(key: session.key)
                        } label: {
                            Text(L10n("search.pinned.rerun"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.pillText))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: ZedTheme.typeName).opacity(0.14))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color(nsColor: ZedTheme.typeName).opacity(0.45)).frame(height: 1)
                    }
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(session.groupedResults) { group in
                            let isCollapsed = collapsedFilePaths.contains(group.id)
                            fileHeader(group: group, isCollapsed: isCollapsed)
                            if !isCollapsed {
                                ForEach(group.matches) { match in
                                    PinnedSearchMatchRow(
                                        match: match,
                                        isSelected: selectedMatchID == match.id,
                                        isStaleHint: session.lastValidationMatchID == match.id,
                                        onSelect: {
                                            selectedMatchID = match.id
                                        },
                                        onOpen: {
                                            selectedMatchID = match.id
                                            workspace.openPinnedSearchMatch(match, inSessionKey: session.key, inSideSplit: false)
                                        },
                                        onOpenToSide: {
                                            selectedMatchID = match.id
                                            workspace.openPinnedSearchMatch(match, inSessionKey: session.key, inSideSplit: true)
                                        },
                                        onCopyFullLine: {
                                            workspace.copyFullSearchMatchLine(match)
                                        },
                                        onCopyPath: {
                                            workspace.copyPathToPasteboard(match.url, relative: false)
                                        },
                                        onCopyRelativePath: {
                                            workspace.copyPathToPasteboard(match.url, relative: true)
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .background(Color(nsColor: ZedTheme.background))
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "pin.slash")
                    .font(.system(size: 24))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Text(L10n("search.pinned.unavailable"))
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: ZedTheme.background))
        }
    }

    private func toolbar(session: PinnedSearchResultSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "pin.fill")
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            Text(verbatim: session.query)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(1)
                .truncationMode(.tail)

            if session.options.caseSensitive { optionBadge("Aa") }
            if session.options.wholeWord { optionBadge("W") }
            if session.options.useRegex { optionBadge(".*") }

            badge(session.scopeDisplayName, color: ZedTheme.secondaryText)

            Text(L10n(
                "search.matchesLinesFilesFormat",
                session.totalOccurrenceCount,
                session.matches.count,
                session.groupedResults.count
            ))
            .font(.system(size: 10.5))
            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            .lineLimit(1)

            Spacer(minLength: 4)

            badge(L10n("search.pinned.readOnlyBadge"), color: ZedTheme.mutedText)
                .fixedSize()

            Button {
                workspace.copyAllMatchingLinesFromPinnedSession(key: session.key)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "doc.on.doc").font(.system(size: 10.5))
                    Text(L10n("search.copyAllLines")).font(.system(size: 11))
                }
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                workspace.rerunPinnedSearchInSidebar(key: session.key)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n("search.pinned.rerun"))

            Button {
                collapsedFilePaths.removeAll()
            } label: {
                Image(systemName: "arrow.up.and.down.square")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n("search.expandAll"))

            Button {
                collapsedFilePaths = Set(session.groupedResults.map(\.id))
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n("search.collapseAll"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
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

    private func fileHeader(group: SearchResultFileGroup, isCollapsed: Bool) -> some View {
        let lang = CodeLanguage.detect(from: group.url)
        return Button {
            if isCollapsed {
                collapsedFilePaths.remove(group.id)
            } else {
                collapsedFilePaths.insert(group.id)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 12)
                Image(systemName: lang.iconName)
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: lang.iconColor))
                Text(verbatim: group.relativePath)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 4)
                Text("\(group.matches.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color(nsColor: ZedTheme.hoverBackground)))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4.5)
            .background(Color(nsColor: ZedTheme.tabBarBackground).opacity(0.65))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func optionBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundColor(Color(nsColor: ZedTheme.function))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.function).opacity(0.14)))
            .fixedSize()
    }

    private func badge(_ text: String, color: NSColor) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(Color(nsColor: color))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: color).opacity(0.12)))
    }
}

private struct PinnedSearchMatchRow: View {
    let match: SearchMatch
    let isSelected: Bool
    let isStaleHint: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onOpenToSide: () -> Void
    let onCopyFullLine: () -> Void
    let onCopyPath: () -> Void
    let onCopyRelativePath: () -> Void
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var highlightedPreview: AttributedString {
        let displayLine = match.verification?.rawLineText ?? match.linePreview
        let matchRanges: [NSRange] = {
            if let v = match.verification, !v.lineMatchRanges.isEmpty {
                return v.lineMatchRanges
            }
            if let r = match.previewMatchRange { return [r] }
            return []
        }()
        var attr = AttributedString(displayLine)
        attr.foregroundColor = Color(nsColor: ZedTheme.secondaryText)
        for nsRange in matchRanges {
            if let range = Range(nsRange, in: displayLine),
               let lower = AttributedString.Index(range.lowerBound, within: attr),
               let upper = AttributedString.Index(range.upperBound, within: attr) {
                attr[lower..<upper].backgroundColor = Color(nsColor: ZedTheme.typeName).opacity(0.30)
                attr[lower..<upper].foregroundColor = Color(nsColor: ZedTheme.primaryText)
            }
        }
        return attr
    }

    var body: some View {
        let font = themeManager.editorFont(size: max(11, themeManager.editorFontSize - 1))
        HStack(spacing: 8) {
            Text("\(match.lineNumber)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.number))
                .frame(minWidth: 42, alignment: .trailing)

            Text(highlightedPreview)
                .font(Font(font))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if isStaleHint {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    .help(L10n("search.pinned.fileChanged", match.url.lastPathComponent))
            }

            if match.isMemoryContent {
                Text(L10n("search.badge.memory"))
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.typeName))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.18)))
            }
        }
        .padding(.leading, 22)
        .padding(.trailing, 12)
        .padding(.vertical, 3.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected
                ? Color(nsColor: ZedTheme.selectionBackground)
                : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) { onOpen() }
        .onTapGesture(count: 1) { onSelect() }
        .contextMenu {
            Button(L10n("explorer.context.open"), action: onOpen)
            Button(L10n("tab.context.openToSide"), action: onOpenToSide)
            Divider()
            Button(L10n("search.context.copyMatch"), action: onCopyFullLine)
            Button(L10n("explorer.context.copyPath"), action: onCopyPath)
            Button(L10n("explorer.context.copyRelativePath"), action: onCopyRelativePath)
        }
    }
}
