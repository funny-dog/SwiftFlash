import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var anchor: URL?
    @State private var cursor: URL?
    @State private var revealedCursorPath: String?
    @State private var treeFocused = false
    @State private var rootTargeted = false
    @State private var treeScrollOffsetY: CGFloat = 0
    @State private var outlineHeight: CGFloat = 190
    @State private var outlineDragStartHeight: CGFloat? = nil

    private var activeFilePath: String? {
        workspace.focusedFileURL?.resolvingSymlinksInPath().standardized.path
    }

    private var inactiveSplitFilePath: String? {
        workspace.secondaryOpenFilePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardized.path }
    }

    private var selectedFilePaths: Set<String> {
        Set(workspace.explorerSelection.map { $0.resolvingSymlinksInPath().standardized.path })
    }

    private var compactFoldersEnabled: Bool {
        themeManager.editing.compactFolders
    }

    private var standardTreeRowHeight: CGFloat {
        max(22, ceil(themeManager.uiFontSize * 1.42) + 6)
    }

    private var activeTagFilterVisiblePaths: Set<String>? {
        guard case .color(let color) = workspace.fileTagFilter else { return nil }
        return workspace.fileTags.visiblePaths(matching: color)
    }

    private var displayRows: [FileTreeDisplayRow] {
        let _ = workspace.explorerTreeRevision
        return FileTreeLayoutBuilder.buildRows(
            rootItems: workspace.rootItems,
            rootURL: workspace.rootURL,
            compactFolders: compactFoldersEnabled,
            inlineEdit: workspace.explorerInlineEdit,
            pendingPermanentDelete: workspace.explorerPendingPermanentDelete,
            gitIgnoredPaths: workspace.gitIgnoredPaths,
            fileTags: workspace.fileTags,
            fileTagFilter: workspace.fileTagFilter,
            visibleColorTagPaths: activeTagFilterVisiblePaths,
            relativePathResolver: { workspace.normalizedWorkspaceRelativePath(for: $0) }
        )
    }

    private var itemRows: [FileTreeDisplayRow] {
        displayRows.filter { $0.primaryItem != nil }
    }

    private func scrollRowID(for url: URL, in rows: [FileTreeDisplayRow]) -> String {
        let stdPath = url.standardized.path
        if let row = rows.first(where: { $0.segment(matchingPath: stdPath) != nil }) {
            return row.id
        }
        return stdPath
    }

    private var preferredCreationDirectory: URL {
        let candidateURL = cursor ?? workspace.explorerSelection.first
        if let candidateURL {
            let stdPath = candidateURL.standardized.path
            for row in itemRows {
                if let matched = row.segment(matchingPath: stdPath) {
                    return matched.isDirectory ? matched.url : matched.url.deletingLastPathComponent()
                }
            }
        }
        return workspace.rootURL
    }

    private var treeActions: FileTreeActions {
        FileTreeActions(
            workspace: workspace,
            onSelectSegment: { row, segment, toggleExpansion in
                if workspace.explorerPendingPermanentDelete != nil {
                    workspace.cancelPendingPermanentDelete()
                }
                let modifiers = NSEvent.modifierFlags
                select(
                    segment,
                    in: itemRows,
                    extending: modifiers.contains(.shift),
                    toggling: modifiers.contains(.command)
                )
                if modifiers.isDisjoint(with: [.shift, .command]) {
                    if segment.isDirectory {
                        if toggleExpansion {
                            workspace.toggleDirectoryRowExpansion(row.segments, compactFolders: compactFoldersEnabled)
                        }
                    } else {
                        let isDoubleClick = (NSApp.currentEvent?.clickCount ?? 1) >= 2
                        workspace.openFile(
                            url: segment.url,
                            asPreview: !isDoubleClick && workspace.preferences.enablePreviewTabs
                        )
                    }
                }
                treeFocused = true
            },
            onToggleChevron: { row in
                if workspace.explorerPendingPermanentDelete != nil {
                    workspace.cancelPendingPermanentDelete()
                }
                if let primary = row.primaryItem {
                    select(primary, in: itemRows, extending: false, toggling: false)
                }
                workspace.toggleDirectoryRowExpansion(row.segments, compactFolders: compactFoldersEnabled)
                treeFocused = true
            },
            onOpen: { workspace.openFile(url: $0, asPreview: false) },
            onNewFile: { workspace.beginInlineNewFile(inside: $0) },
            onNewFolder: { workspace.beginInlineNewFolder(inside: $0) },
            onRename: { workspace.beginInlineRename(at: $0, isDirectory: $1) },
            onDuplicate: { workspace.duplicateItem(at: $0, isDirectory: $1) },
            onCopyPath: { workspace.copyPathToPasteboard($0, relative: $1) },
            onRevealInFinder: { workspace.revealInFinder($0) },
            onRestoreTreeFocus: { treeFocused = true }
        )
    }

    private func select(_ item: FileItem, in rows: [FileTreeDisplayRow], extending: Bool, toggling: Bool = false) {
        cursor = item.url
        if extending {
            let anchorPath = anchor?.standardized.path
            let targetPath = item.url.standardized.path
            if let anchorPath,
               let a = rows.firstIndex(where: { $0.segment(matchingPath: anchorPath) != nil }),
               let b = rows.firstIndex(where: { $0.segment(matchingPath: targetPath) != nil }) {
                var urls = Set(rows[min(a, b)...max(a, b)].compactMap { $0.primaryItem?.url })
                if let anchorURL = anchor { urls.insert(anchorURL) }
                urls.insert(item.url)
                workspace.explorerSelection = urls
                return
            }
        }
        anchor = item.url
        if toggling {
            workspace.explorerSelection.formSymmetricDifference([item.url])
        } else {
            workspace.explorerSelection = [item.url]
        }
    }

    private func treeKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
        if workspace.explorerInlineEdit != nil { return false }
        if workspace.explorerPendingPermanentDelete != nil {
            switch code {
            case 36, 76:
                _ = workspace.confirmPendingPermanentDelete()
            case 53:
                workspace.cancelPendingPermanentDelete()
            default:
                break
            }
            return true
        }
        let selection = Array(workspace.explorerSelection)
        let rows = itemRows
        let cursorPath = cursor?.standardized.path
        let index = cursorPath.flatMap { path in
            rows.firstIndex { $0.segment(matchingPath: path) != nil }
        }
        let currentRow = index.map { rows[$0] }
        let currentItem: FileItem? = {
            guard let currentRow else { return nil }
            if let cursorPath, let matched = currentRow.segment(matchingPath: cursorPath) {
                return matched
            }
            return currentRow.primaryItem
        }()
        let directory = currentItem.map { $0.isDirectory ? $0.url : $0.url.deletingLastPathComponent() } ?? workspace.rootURL
        if flags.contains(.command) {
            switch code {
            case 8, 7: workspace.copyFiles(selection, cut: code == 7)
            case 9: workspace.pasteFiles(into: directory, move: flags.contains(.option))
            case 51:
                if flags.contains(.option) {
                    workspace.requestPermanentDelete(selection, anchor: cursor)
                } else {
                    workspace.trashFiles(selection)
                }
            default: return false
            }
            return true
        }
        switch code {
        case 53:
            workspace.explorerSelection = []
            cursor = nil
            anchor = nil
        case 36:
            if let currentItem, selection.count == 1, selection.contains(currentItem.url) {
                workspace.beginInlineRename(at: currentItem.url, isDirectory: currentItem.isDirectory)
            }
        case 125, 126:
            guard !rows.isEmpty else { return true }
            let next = min(rows.count - 1, max(0, (index ?? -1) + (code == 125 ? 1 : -1)))
            if let nextItem = rows[next].primaryItem {
                select(nextItem, in: rows, extending: flags.contains(.shift))
            }
        case 123, 124:
            guard let currentRow, let tail = currentRow.primaryItem else { return true }
            if code == 123 {
                if tail.isDirectory && tail.isExpanded {
                    workspace.collapseDirectoryChain(currentRow.segments)
                } else if let parentItem = currentRow.ancestors.last?.primaryItem {
                    select(parentItem, in: rows, extending: false)
                }
            } else if tail.isDirectory {
                if !tail.isExpanded {
                    workspace.expandDirectoryOnDemand(tail, compactFolders: compactFoldersEnabled)
                } else if let index, index + 1 < rows.count, rows[index + 1].depth > currentRow.depth,
                          let firstChild = rows[index + 1].primaryItem {
                    select(firstChild, in: rows, extending: false)
                }
            }
        default: return false
        }
        return true
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        let isCompact = themeManager.windowLayoutStyle == .compact
        VStack(spacing: 0) {
            if isFloating {
                FloatingSidebarHeaderView(workspace: workspace)
            } else if isCompact {
                CompactSidebarHeaderView(workspace: workspace)
            }

            Group {
                switch workspace.sidebarMode {
                case .explorer:
                    explorerSection
                case .git:
                    ZedGitPanelView(workspace: workspace)
                case .search:
                    GlobalSearchView(workspace: workspace)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isFloating {
                FloatingSidebarFooterView(workspace: workspace)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(isFloating ? Color.clear : Color(nsColor: ZedTheme.sidebarBackground))
    }

    private var explorerSection: some View {
        let currentPath = activeFilePath
        let secondaryPath = inactiveSplitFilePath
        let selectedPaths = selectedFilePaths
        let gitStatusMap = FileTreeGitStatusKind.buildStatusMap(from: workspace.gitChanges)
        let actions = treeActions
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        let isCompact = themeManager.windowLayoutStyle == .compact
        let rows = displayRows
        let rowHeight = standardTreeRowHeight
        let stickyAncestors = FileTreeStickyHeaderCalculator.stickyAncestors(
            rows: rows,
            scrollOffsetY: treeScrollOffsetY,
            estimatedRowHeight: rowHeight,
            topPadding: 4,
            maxLayers: 2
        )

        return VStack(spacing: 0) {
            // Project Toolbar (minimal header, no duplicate project switcher)
            HStack(spacing: 4) {
                Text(
                    (isFloating || isCompact)
                        ? L10n("sidebar.explorer.title").uppercased()
                        : (workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("sidebar.explorer.title"))
                )
                .font(themeManager.uiSwiftUIFont(size: (isFloating || isCompact) ? 10 : 11, weight: .semibold))
                .foregroundColor(Color(nsColor: (isFloating || isCompact) ? ZedTheme.mutedText : ZedTheme.secondaryText))
                .lineLimit(1)

                Spacer()

                if workspace.hasWorkspaceOpen {
                    FileTagFilterToolbarButton(workspace: workspace)

                    ChromeGhostIconButton(
                        icon: "doc.badge.plus",
                        iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.15, minimum: 13),
                        helpText: L10n("sidebar.explorer.newFileHelp")
                    ) {
                        workspace.beginInlineNewFile(inside: preferredCreationDirectory)
                    }

                    ChromeGhostIconButton(
                        icon: "folder.badge.plus",
                        iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.15, minimum: 13),
                        helpText: L10n("sidebar.explorer.newFolderHelp")
                    ) {
                        workspace.beginInlineNewFolder(inside: preferredCreationDirectory)
                    }
                }

                ChromeGhostIconButton(
                    icon: "folder",
                    iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.15, minimum: 13),
                    helpText: L10n("sidebar.explorer.openFolderHelp")
                ) {
                    workspace.openFolderPanel()
                }

                if workspace.hasWorkspaceOpen {
                    ChromeGhostIconButton(
                        icon: "scope",
                        isDisabled: workspace.focusedFileURL == nil,
                        helpText: L10n("tree.reveal")
                    ) { workspace.revealFile(workspace.focusedFileURL, explicit: true) }
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(height: (isFloating || isCompact) ? 28 : 32)

            if isFloating {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline(opacity: isCompact ? 0.5 : 1.0)
            }

            if workspace.hasWorkspaceOpen, workspace.fileTagFilter.isActive {
                FileTagActiveFilterBanner(workspace: workspace, uiFontSize: themeManager.uiCompactFontSize)
                if isFloating {
                    Rectangle()
                        .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                        .frame(height: 1)
                } else {
                    ChromeHairline()
                }
            }

            GeometryReader { sectionGeo in
                let totalH = max(120, sectionGeo.size.height)
                let minTreeH: CGFloat = min(110, totalH * 0.45)
                let minOutlineH: CGFloat = min(96, totalH * 0.35)
                let maxOutlineH = max(minOutlineH, totalH - minTreeH)
                let clampedOutlineH = min(max(outlineHeight, minOutlineH), maxOutlineH)

                VStack(spacing: 0) {
                    explorerTreeArea(
                        rows: rows,
                        rowHeight: rowHeight,
                        stickyAncestors: stickyAncestors,
                        currentPath: currentPath,
                        secondaryPath: secondaryPath,
                        selectedPaths: selectedPaths,
                        gitStatusMap: gitStatusMap,
                        actions: actions,
                        isFloating: isFloating
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if workspace.isSidebarOutlineExpanded {
                        SidebarOutlineResizeDivider(
                            isFloating: isFloating,
                            onDragBegan: {
                                outlineDragStartHeight = clampedOutlineH
                            },
                            onDragDeltaY: { deltaY in
                                let start = outlineDragStartHeight ?? clampedOutlineH
                                outlineHeight = min(max(start - deltaY, minOutlineH), maxOutlineH)
                            },
                            onDragEnded: {
                                outlineDragStartHeight = nil
                            }
                        )
                    } else {
                        if isFloating {
                            Rectangle()
                                .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                                .frame(height: 1)
                        } else {
                            ChromeHairline()
                        }
                    }

                    SidebarOutlineSectionView(workspace: workspace, isFloating: isFloating)
                        .frame(height: workspace.isSidebarOutlineExpanded ? clampedOutlineH : SidebarOutlineSectionView.collapsedHeight)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $workspace.isFileTagLabelsEditorPresented) {
            FileTagLabelsEditorSheet(workspace: workspace)
        }
    }

    @ViewBuilder
    private func explorerTreeArea(
        rows: [FileTreeDisplayRow],
        rowHeight: CGFloat,
        stickyAncestors: [FileTreeStickyAncestor],
        currentPath: String?,
        secondaryPath: String?,
        selectedPaths: Set<String>,
        gitStatusMap: [String: GitChangedFileItem],
        actions: FileTreeActions,
        isFloating: Bool
    ) -> some View {
        if !workspace.hasWorkspaceOpen {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "folder")
                    .font(.system(size: 24))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Button {
                    workspace.openFolderPanel()
                } label: {
                    Text(L10n("menu.file.openFolder"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(nsColor: ZedTheme.pillBackground))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { reader in
                GeometryReader { geo in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            let rootHasNoTagMatches: Bool = {
                                guard case .color = workspace.fileTagFilter else { return false }
                                return rows.allSatisfy { $0.primaryItem == nil }
                            }()
                            if rootHasNoTagMatches {
                                VStack(spacing: 6) {
                                    Text(L10n("fileTag.filter.empty"))
                                        .font(themeManager.uiSwiftUIFont(size: themeManager.uiCompactFontSize))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    Button(L10n("fileTag.filter.clear")) {
                                        workspace.setFileTagFilter(.all)
                                    }
                                    .buttonStyle(.plain)
                                    .font(themeManager.uiSwiftUIFont(size: themeManager.uiCompactFontSize, weight: .medium))
                                    .foregroundColor(Color(nsColor: ZedTheme.function))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                            }

                            ForEach(rows) { row in
                                switch row.kind {
                                case .inlineCreate(let edit):
                                    ExplorerInlineCreateRowView(
                                        workspace: workspace,
                                        edit: edit,
                                        depth: row.depth,
                                        uiFontSize: themeManager.uiFontSize,
                                        onRestoreTreeFocus: { treeFocused = true }
                                    )
                                    .id(row.id)
                                case .item:
                                    FileTreeFlatRowView(
                                        row: row,
                                        rowHeight: rowHeight,
                                        activeFilePath: currentPath,
                                        inactiveSplitFilePath: secondaryPath,
                                        selectedPaths: selectedPaths,
                                        inlineEdit: workspace.explorerInlineEdit,
                                        pendingPermanentDelete: workspace.explorerPendingPermanentDelete,
                                        treeFocused: treeFocused,
                                        gitStatusByCanonicalPath: gitStatusMap,
                                        fileTags: workspace.fileTags,
                                        uiFontSize: themeManager.uiFontSize,
                                        uiFontFamily: themeManager.uiFontFamily,
                                        themeCacheKey: themeManager.activeThemeCacheKey,
                                        actions: actions
                                    )
                                    .id(row.id)
                                }
                            }

                            Color.clear
                                .frame(maxWidth: .infinity, minHeight: 24)
                                .frame(maxHeight: .infinity)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if workspace.explorerPendingPermanentDelete != nil {
                                        workspace.cancelPendingPermanentDelete()
                                    }
                                }
                        }
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                        .padding(.vertical, 4)
                        .padding(.bottom, workspace.explorerTrashUndoNotice != nil ? 44 : 0)
                        .background(
                            NSScrollViewObserverView(
                                onScrollOffsetChanged: { newY in
                                    if abs(treeScrollOffsetY - newY) >= 0.5 {
                                        treeScrollOffsetY = newY
                                    }
                                }
                            )
                        )
                        .contentShape(Rectangle())
                        .background(rootTargeted ? Color.accentColor.opacity(0.10) : .clear)
                        .dropDestination(for: ExplorerDrag.self) { items, _ in
                            workspace.dropFiles(items, into: workspace.rootURL)
                        } isTargeted: { rootTargeted = $0 }
                        .contextMenu {
                            Button(L10n("menu.edit.paste")) { workspace.pasteFiles(into: workspace.rootURL) }
                            Button(L10n("tree.terminal")) { workspace.onOpenTerminalAt?(workspace.rootURL) }
                            Button(L10n("explorer.context.newFile")) {
                                DispatchQueue.main.async {
                                    workspace.beginInlineNewFile(inside: workspace.rootURL)
                                }
                            }
                            Button(L10n("explorer.context.newFolder")) {
                                DispatchQueue.main.async {
                                    workspace.beginInlineNewFolder(inside: workspace.rootURL)
                                }
                            }
                            Divider()
                            Button {
                                themeManager.editing.compactFolders.toggle()
                            } label: {
                                Text(
                                    themeManager.editing.compactFolders
                                        ? "\(L10n("tree.compactFolders")) ✓"
                                        : L10n("tree.compactFolders")
                                )
                            }
                            Divider()
                            Button(L10n("explorer.context.refresh")) {
                                workspace.reloadWorkspace()
                            }
                            Button(L10n("explorer.context.revealInFinder")) {
                                workspace.revealInFinder(workspace.rootURL)
                            }
                        }
                    }
                    .background(TreeResponder(requestFocus: $treeFocused, handle: treeKey))
                    .overlay(alignment: .top) {
                        if !stickyAncestors.isEmpty {
                            FileTreeStickyHeadersOverlayView(
                                ancestors: stickyAncestors,
                                rowHeight: rowHeight,
                                uiFontSize: themeManager.uiFontSize,
                                isFloating: isFloating,
                                onSelectAncestor: { ancestor, segment in
                                    select(segment, in: itemRows, extending: false, toggling: false)
                                    treeFocused = true
                                    reader.scrollTo(ancestor.rowID, anchor: .top)
                                },
                                onCollapseAncestor: { ancestor in
                                    workspace.collapseDirectoryChain(ancestor.segments)
                                    reader.scrollTo(ancestor.rowID, anchor: .top)
                                }
                            )
                        }
                    }
                }
                .onChange(of: cursor) { _, value in
                    if let suppressed = revealedCursorPath {
                        revealedCursorPath = nil
                        if suppressed == value?.standardized.path { return }
                    }
                    if let value {
                        reader.scrollTo(scrollRowID(for: value, in: rows))
                    }
                }
                .onChange(of: workspace.revealRequest, initial: true) { _, requestID in
                    if let url = workspace.explorerSelection.first {
                        let std = url.standardized
                        anchor = std
                        if cursor?.standardized != std {
                            revealedCursorPath = std.path
                            cursor = std
                        }
                        DispatchQueue.main.async {
                            guard workspace.revealRequest == requestID else { return }
                            reader.scrollTo(scrollRowID(for: std, in: displayRows), anchor: .center)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            guard workspace.revealRequest == requestID else { return }
                            reader.scrollTo(scrollRowID(for: std, in: displayRows), anchor: .center)
                        }
                    }
                }
                .onChange(of: currentPath, initial: true) { _, _ in
                    if themeManager.editing.followFile && workspace.explorerSelection.count <= 1 {
                        workspace.revealFile(workspace.focusedFileURL, explicit: false)
                    }
                }
                .onChange(of: workspace.sidebarMode) { _, mode in
                    if mode == .explorer && themeManager.editing.followFile && workspace.explorerSelection.count <= 1 {
                        workspace.revealFile(workspace.focusedFileURL, explicit: false)
                    }
                }
                .onChange(of: workspace.explorerInlineEdit?.id) { _, editID in
                    guard let editID, let edit = workspace.explorerInlineEdit else { return }
                    let targetID: String
                    if let renamePath = edit.renameTargetPath {
                        targetID = renamePath
                    } else {
                        targetID = "inline-edit-\(editID.uuidString)"
                    }
                    DispatchQueue.main.async {
                        reader.scrollTo(targetID, anchor: .center)
                    }
                }
                .onChange(of: workspace.explorerPendingPermanentDelete?.id) { _, pendingID in
                    guard let pendingID else { return }
                    DispatchQueue.main.async {
                        reader.scrollTo("inline-perm-delete-\(pendingID.uuidString)", anchor: .center)
                    }
                }
                .onChange(of: workspace.rootURL) { _, _ in
                    cursor = nil
                    anchor = nil
                    treeScrollOffsetY = 0
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = workspace.explorerTrashUndoNotice {
                    ExplorerTrashUndoBanner(
                        notice: notice,
                        uiFontSize: themeManager.uiCompactFontSize,
                        onUndo: { _ = workspace.undoLastTrash() },
                        onDismiss: { workspace.dismissTrashUndoNotice() },
                        onHoverChanged: { workspace.setTrashUndoBannerHovered($0) }
                    )
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.16), value: workspace.explorerTrashUndoNotice?.id)
        }
    }
}

// MARK: - Native NSScrollView Observer (Sticky Scroll & Outline User-Scroll Guard)

private struct NSScrollViewObserverView: NSViewRepresentable {
    var onScrollOffsetChanged: ((CGFloat) -> Void)? = nil
    var onUserScrollDetected: (() -> Void)? = nil

    @MainActor
    final class Coordinator: NSObject {
        var onScrollOffsetChanged: ((CGFloat) -> Void)?
        var onUserScrollDetected: (() -> Void)?
        private weak var observedScrollView: NSScrollView?
        private weak var observedClipView: NSClipView?
        private var lastReportedY: CGFloat = -1

        func attach(to view: NSView) {
            guard let scrollView = view.enclosingScrollView else { return }
            if observedScrollView === scrollView { return }
            detach()
            observedScrollView = scrollView
            let clipView = scrollView.contentView
            observedClipView = clipView
            clipView.postsBoundsChangedNotifications = true

            let nc = NotificationCenter.default
            nc.addObserver(
                self,
                selector: #selector(handleBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
            nc.addObserver(
                self,
                selector: #selector(handleLiveScroll(_:)),
                name: NSScrollView.willStartLiveScrollNotification,
                object: scrollView
            )
            nc.addObserver(
                self,
                selector: #selector(handleLiveScroll(_:)),
                name: NSScrollView.didLiveScrollNotification,
                object: scrollView
            )
            reportOffset(from: scrollView)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedScrollView = nil
            observedClipView = nil
            lastReportedY = -1
        }

        @objc private func handleBoundsChanged(_ note: Notification) {
            guard let scrollView = observedScrollView else { return }
            reportOffset(from: scrollView)
            if let event = NSApp?.currentEvent,
               event.type == .scrollWheel || event.type == .leftMouseDragged {
                onUserScrollDetected?()
            }
        }

        @objc private func handleLiveScroll(_ note: Notification) {
            onUserScrollDetected?()
            if let scrollView = observedScrollView {
                reportOffset(from: scrollView)
            }
        }

        private func reportOffset(from scrollView: NSScrollView) {
            guard onScrollOffsetChanged != nil else { return }
            let clipView = scrollView.contentView
            let rawY: CGFloat
            if let doc = scrollView.documentView, !doc.isFlipped {
                rawY = max(0, doc.bounds.height - clipView.bounds.height - clipView.bounds.origin.y)
            } else {
                rawY = max(0, clipView.bounds.origin.y)
            }
            guard abs(rawY - lastReportedY) >= 0.5 else { return }
            lastReportedY = rawY
            Task { @MainActor [weak self] in
                self?.onScrollOffsetChanged?(rawY)
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attach(to: self)
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            coordinator?.attach(to: self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        context.coordinator.onScrollOffsetChanged = onScrollOffsetChanged
        context.coordinator.onUserScrollDetected = onUserScrollDetected
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        context.coordinator.onScrollOffsetChanged = onScrollOffsetChanged
        context.coordinator.onUserScrollDetected = onUserScrollDetected
        nsView.coordinator = context.coordinator
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - Subtle File Tree Indent Guides & Sticky Parent Overlay

private struct FileTreeIndentGuidesView: View {
    let depth: Int
    let chevronWidth: CGFloat

    var body: some View {
        if depth > 0 {
            let guideColor = Color(nsColor: ZedTheme.mutedText).opacity(ZedTheme.isDark ? 0.17 : 0.22)
            Canvas { context, size in
                for level in 0..<depth {
                    let x = floor(CGFloat(level) * 14 + 8 + chevronWidth * 0.5) + 0.5
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(path, with: .color(guideColor), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct FileTreeStickyHeadersOverlayView: View {
    let ancestors: [FileTreeStickyAncestor]
    let rowHeight: CGFloat
    let uiFontSize: CGFloat
    let isFloating: Bool
    let onSelectAncestor: (FileTreeStickyAncestor, FileItem) -> Void
    let onCollapseAncestor: (FileTreeStickyAncestor) -> Void

    var body: some View {
        let rowIconSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 1.05, minimum: 12)
        let chevronSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 0.80, minimum: 10)
        let chevronWidth = max(12, chevronSize + 2)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(ancestors) { ancestor in
                let indent = CGFloat(ancestor.depth) * 14 + 8
                HStack(spacing: 5) {
                    Spacer().frame(width: indent)

                    Button {
                        onCollapseAncestor(ancestor)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: chevronSize, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .frame(width: chevronWidth, height: rowHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Image(systemName: "folder.fill")
                        .font(.system(size: rowIconSize))
                        .foregroundColor(Color(nsColor: ancestor.isIgnored ? ZedTheme.mutedText : ZedTheme.function))

                    if ancestor.segments.count == 1, let only = ancestor.segments.first {
                        Text(only.name)
                            .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize, weight: .medium))
                            .foregroundColor(Color(nsColor: ancestor.isIgnored ? ZedTheme.mutedText : ZedTheme.primaryText))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        HStack(spacing: 2) {
                            ForEach(Array(ancestor.segments.enumerated()), id: \.element.id) { idx, seg in
                                if idx > 0 {
                                    Text("/")
                                        .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.65))
                                }
                                Text(seg.name)
                                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize, weight: .medium))
                                    .foregroundColor(Color(nsColor: ancestor.isIgnored ? ZedTheme.mutedText : ZedTheme.primaryText))
                                    .lineLimit(1)
                                    .onTapGesture {
                                        onSelectAncestor(ancestor, seg)
                                    }
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .padding(.trailing, 8)
                .frame(height: rowHeight)
                .background(FileTreeIndentGuidesView(depth: ancestor.depth, chevronWidth: chevronWidth))
                .contentShape(Rectangle())
                .onTapGesture {
                    onSelectAncestor(ancestor, ancestor.primaryItem)
                }
            }
        }
        .background(
            isFloating
                ? Color(nsColor: IslandGlassPalette.surfaceColor(for: .sidebar).withAlphaComponent(0.96))
                : Color(nsColor: ZedTheme.sidebarBackground)
        )
        .overlay(alignment: .bottom) {
            if isFloating {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline(opacity: 0.75)
            }
        }
        .shadow(color: Color.black.opacity(ZedTheme.isDark ? 0.28 : 0.08), radius: 3, x: 0, y: 1.5)
    }
}

// MARK: - Collapsible Sidebar Outline Section

private struct SidebarOutlineResizeDivider: View {
    let isFloating: Bool
    let onDragBegan: () -> Void
    let onDragDeltaY: (CGFloat) -> Void
    let onDragEnded: () -> Void

    @State private var isDragging = false
    @State private var isHovered = false
    @State private var cursorPushed = false

    private func syncCursor() {
        let shouldPush = isHovered || isDragging
        if shouldPush && !cursorPushed {
            NSCursor.resizeUpDown.push()
            cursorPushed = true
        } else if !shouldPush && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    var body: some View {
        ZStack {
            if isFloating {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline()
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            syncCursor()
        }
        .onDisappear {
            isHovered = false
            isDragging = false
            syncCursor()
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if !isDragging {
                        isDragging = true
                        syncCursor()
                        onDragBegan()
                    }
                    onDragDeltaY(value.translation.height)
                }
                .onEnded { _ in
                    isDragging = false
                    onDragEnded()
                    syncCursor()
                }
        )
    }
}

private struct SidebarOutlineSectionView: View {
    static let collapsedHeight: CGFloat = 26

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    let isFloating: Bool

    @State private var autoScrollPolicy = OutlineAutoScrollPolicy()

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let symbols = workspace.activeDocumentSymbols
        let activeSymbolID = workspace.currentBreadcrumbSymbol?.id
        let isExpanded = workspace.isSidebarOutlineExpanded
        let headerFont = isFloating ? 10.0 : 11.0
        let uiFont = themeManager.uiCompactFontSize

        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        workspace.isSidebarOutlineExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .frame(width: 10)

                        Text(isFloating ? L10n("sidebar.outline.title").uppercased() : L10n("sidebar.outline.title"))
                            .font(themeManager.uiSwiftUIFont(size: headerFont, weight: .semibold))
                            .foregroundColor(Color(nsColor: isFloating ? ZedTheme.mutedText : ZedTheme.secondaryText))
                            .lineLimit(1)

                        if !symbols.isEmpty {
                            Text("\(symbols.count)")
                                .font(.system(size: max(9.5, headerFont - 0.5), design: .monospaced))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        }

                        if !isExpanded, let activeSym = workspace.currentBreadcrumbSymbol {
                            Text("·")
                                .font(.system(size: headerFont))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
                            Text(activeSym.name)
                                .font(themeManager.uiSwiftUIFont(size: max(10, headerFont)))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n("sidebar.outline.toggleHelp"))

                if workspace.focusedTab != nil && workspace.focusedTab?.virtualKey == nil {
                    ChromeGhostIconButton(
                        icon: "list.bullet.indent",
                        iconSize: ThemeManager.iconSize(forFontSize: uiFont, ratio: 0.98, minimum: 11),
                        helpText: L10n("sidebar.outline.openModalHelp")
                    ) {
                        workspace.openSymbolOutline(forPane: workspace.focusedEditorPane)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .frame(height: Self.collapsedHeight)

            if isExpanded {
                if isFloating {
                    Rectangle()
                        .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                        .frame(height: 1)
                } else {
                    ChromeHairline(opacity: 0.55)
                }

                if workspace.focusedTab == nil {
                    Text(L10n("sidebar.outline.noFile"))
                        .font(themeManager.uiSwiftUIFont(size: uiFont))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 12)
                } else if symbols.isEmpty {
                    Text(L10n("sidebar.outline.empty"))
                        .font(themeManager.uiSwiftUIFont(size: uiFont))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 12)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(symbols) { symbol in
                                    SidebarOutlineRowView(
                                        symbol: symbol,
                                        isActive: symbol.id == activeSymbolID,
                                        uiFontSize: themeManager.uiFontSize
                                    ) {
                                        workspace.jumpToOutlineSymbol(symbol)
                                    }
                                    .id(symbol.id)
                                }
                            }
                            .padding(.vertical, 3)
                            .background(
                                NSScrollViewObserverView(
                                    onUserScrollDetected: {
                                        autoScrollPolicy.recordManualScroll(at: ProcessInfo.processInfo.systemUptime)
                                    }
                                )
                            )
                        }
                        .onHover { hovering in
                            autoScrollPolicy.isPointerHovering = hovering
                        }
                        .onAppear {
                            if let activeSymbolID {
                                DispatchQueue.main.async {
                                    proxy.scrollTo(activeSymbolID)
                                }
                            }
                        }
                        .onChange(of: activeSymbolID) { _, newID in
                            guard let newID,
                                  autoScrollPolicy.shouldAutoScroll(at: ProcessInfo.processInfo.systemUptime) else {
                                return
                            }
                            proxy.scrollTo(newID)
                        }
                        .onChange(of: workspace.focusedTabID) { _, _ in
                            autoScrollPolicy.resetForDocumentChange()
                            if let target = workspace.currentBreadcrumbSymbol?.id {
                                DispatchQueue.main.async {
                                    proxy.scrollTo(target)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SidebarOutlineRowView: View {
    let symbol: LSPDocumentSymbol
    let isActive: Bool
    let uiFontSize: CGFloat
    let action: () -> Void

    @State private var isHovered = false

    private var markdownHeadingBadge: String? {
        guard symbol.kind == .string,
              let detail = symbol.detail,
              detail.hasPrefix("H"),
              detail.count == 2 else {
            return nil
        }
        return detail
    }

    var body: some View {
        let indent = CGFloat(min(symbol.depth, 5)) * 11 + 8
        let fontSize = max(11, uiFontSize - 0.5)
        let iconSize = ThemeManager.iconSize(forFontSize: fontSize, ratio: 0.96, minimum: 10.5)
        Button(action: action) {
            HStack(spacing: 5) {
                Spacer().frame(width: indent)

                if let headingBadge = markdownHeadingBadge {
                    Text(headingBadge)
                        .font(.system(size: max(9, fontSize - 2), weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: isActive ? ZedTheme.function : ZedTheme.mutedText))
                        .frame(width: 18, alignment: .leading)
                } else {
                    Image(systemName: symbol.kind.iconName)
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: NSColor(hex: symbol.kind.badgeColorHex)).opacity(isActive ? 1.0 : 0.85))
                        .frame(width: 14)
                }

                Text(symbol.name)
                    .font(ThemeManager.shared.uiSwiftUIFont(size: fontSize, weight: isActive ? .semibold : .regular))
                    .foregroundColor(Color(nsColor: (isActive || isHovered) ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text(":\(symbol.selectionRange.start.line + 1)")
                    .font(.system(size: max(9.5, fontSize - 1.5), design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(isHovered || isActive ? 0.85 : 0.5))
                    .lineLimit(1)
            }
            .padding(.vertical, 3)
            .padding(.trailing, 8)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isActive
                            ? Color(nsColor: ZedTheme.activeLineBackground).opacity(0.95)
                            : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                    )
                    .padding(.horizontal, 4)
            )
            .overlay(alignment: .leading) {
                if isActive {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color(nsColor: ZedTheme.cursor))
                        .frame(width: 2)
                        .padding(.vertical, 3)
                        .padding(.leading, 4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct TreeResponder: NSViewRepresentable {
    @Binding var requestFocus: Bool
    let handle: (UInt16, NSEvent.ModifierFlags) -> Bool

    final class Responder: NSView {
        var handle: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func keyDown(with event: NSEvent) {
            if handle?(event.keyCode, event.modifierFlags) != true { super.keyDown(with: event) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.modifierFlags.contains(.command),
                  event.modifierFlags.intersection([.control, .shift]).isEmpty else { return false }
            return handle?(event.keyCode, event.modifierFlags) ?? false
        }
        @objc func copy(_ sender: Any?) { _ = handle?(8, .command) }
        @objc func cut(_ sender: Any?) { _ = handle?(7, .command) }
        @objc func paste(_ sender: Any?) { _ = handle?(9, .command) }
    }
    func makeNSView(context: Context) -> Responder { Responder() }
    func updateNSView(_ view: Responder, context: Context) {
        view.handle = handle
        if requestFocus {
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
                requestFocus = false
            }
        }
    }
}

// MARK: - Explorer File Tree Row (Flattened, Compact-Aware & Decoupled)

private struct FileTreeActions {
    let workspace: WorkspaceState
    let onSelectSegment: (FileTreeDisplayRow, FileItem, Bool) -> Void
    let onToggleChevron: (FileTreeDisplayRow) -> Void
    let onOpen: (URL) -> Void
    let onNewFile: (URL) -> Void
    let onNewFolder: (URL) -> Void
    let onRename: (URL, Bool) -> Void
    let onDuplicate: (URL, Bool) -> Void
    let onCopyPath: (URL, Bool) -> Void
    let onRevealInFinder: (URL) -> Void
    let onRestoreTreeFocus: () -> Void
}

private struct ExplorerInlineErrorLine: View {
    let message: String
    let leadingIndent: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            Spacer().frame(width: leadingIndent)
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10))
                .foregroundColor(Color.red.opacity(0.9))
            Text(message)
                .font(.system(size: 10.5))
                .foregroundColor(Color.red.opacity(0.9))
                .lineLimit(2)
            Spacer()
        }
        .padding(.trailing, 8)
        .padding(.vertical, 2)
    }
}

private struct ExplorerInlineCreateRowView: View {
    @ObservedObject var workspace: WorkspaceState
    let edit: ExplorerInlineEdit
    let depth: Int
    let uiFontSize: CGFloat
    let onRestoreTreeFocus: () -> Void

    private var isFolder: Bool {
        if case .newFolder = edit.kind { return true }
        return false
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { workspace.explorerInlineEdit?.id == edit.id ? (workspace.explorerInlineEdit?.draftName ?? "") : edit.draftName },
            set: { workspace.updateExplorerInlineDraft($0) }
        )
    }

    private var iconSpec: (name: String, color: NSColor) {
        if isFolder {
            return ("folder", ZedTheme.function)
        }
        let trimmed = (workspace.explorerInlineEdit?.draftName ?? edit.draftName).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("doc.text", ZedTheme.mutedText)
        }
        let lang = CodeLanguage.detect(from: URL(fileURLWithPath: trimmed))
        return (lang.iconName, lang.iconColor)
    }

    private var placeholder: String {
        isFolder ? L10n("explorer.dialog.newFolderPlaceholder") : L10n("explorer.dialog.newFilePlaceholder")
    }

    var body: some View {
        let rowIconSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 1.08, minimum: 12)
        let chevronSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 0.80, minimum: 10)
        let chevronWidth = max(12, chevronSize + 2)
        let indent = CGFloat(depth) * 14 + 8
        let hasError = (edit.errorMessage?.isEmpty == false)
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let icon = iconSpec

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Spacer().frame(width: indent)
                Spacer().frame(width: chevronWidth)
                Image(systemName: icon.name)
                    .font(.system(size: rowIconSize))
                    .foregroundColor(Color(nsColor: icon.color))

                InlineEditableTextField(
                    sessionID: edit.id,
                    text: draftBinding,
                    placeholder: placeholder,
                    font: ThemeManager.shared.uiNSFont(size: uiFontSize),
                    textColor: ZedTheme.primaryText,
                    selectStemOnly: false,
                    selectAllOnFocus: false,
                    onSubmit: {
                        let folderMode = isFolder
                        let finished = workspace.commitExplorerInlineEdit(cancelOnError: false)
                        if finished && folderMode {
                            onRestoreTreeFocus()
                        }
                        return finished
                    },
                    onCancel: {
                        workspace.cancelExplorerInlineEdit()
                        onRestoreTreeFocus()
                    },
                    onBlur: {
                        guard workspace.explorerInlineEdit?.id == edit.id else { return }
                        _ = workspace.commitExplorerInlineEdit(cancelOnError: true)
                    }
                )
                .frame(height: max(18, uiFontSize + 5))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: isFloating ? IslandGlassPalette.softPillFill : ZedTheme.background))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(hasError ? Color.red.opacity(0.85) : Color(nsColor: ZedTheme.cursor), lineWidth: 1)
                )
            }
            .padding(.vertical, 2.5)
            .padding(.trailing, 8)
            .background(FileTreeIndentGuidesView(depth: depth, chevronWidth: chevronWidth))

            if let errorMessage = edit.errorMessage, !errorMessage.isEmpty {
                ExplorerInlineErrorLine(
                    message: errorMessage,
                    leadingIndent: indent + chevronWidth + 5 + rowIconSize + 5
                )
            }
        }
    }
}

private struct ExplorerInlinePermanentDeleteConfirmView: View {
    let pending: ExplorerPendingPermanentDelete
    let depth: Int
    let uiFontSize: CGFloat
    let onConfirm: () -> Void
    let onCancel: () -> Void

    private var titleText: String {
        if pending.targets.count == 1, let only = pending.targets.first {
            return L10n("explorer.dialog.deletePermanentlyTitle", only.lastPathComponent)
        }
        return L10n("explorer.dialog.deletePermanentlyMultiTitle", pending.targets.count)
    }

    private var detailText: String {
        let base = L10n("explorer.dialog.deletePermanentlyMessage")
        guard pending.targets.count > 1 else { return base }
        let preview = pending.targets.prefix(4).map(\.lastPathComponent).joined(separator: ", ")
        let overflow = pending.targets.count > 4 ? " +\(pending.targets.count - 4)" : ""
        return "\(preview)\(overflow) — \(base)"
    }

    var body: some View {
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let indent = min(CGFloat(depth) * 14 + 8, 42)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color.red.opacity(0.92))
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(ThemeManager.shared.uiSwiftUIFont(size: max(10.5, uiFontSize - 0.5), weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(2)

                    Text(detailText)
                        .font(ThemeManager.shared.uiSwiftUIFont(size: max(10, uiFontSize - 1.5)))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .lineLimit(2)
                }
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)

                Button {
                    onCancel()
                } label: {
                    Text(L10n("common.cancel"))
                        .font(ThemeManager.shared.uiSwiftUIFont(size: max(10, uiFontSize - 1), weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color(nsColor: isFloating ? IslandGlassPalette.softPillFill : ZedTheme.hoverBackground))
                        )
                }
                .buttonStyle(.plain)

                Button {
                    onConfirm()
                } label: {
                    Text(L10n("explorer.dialog.deletePermanentlyConfirm"))
                        .font(ThemeManager.shared.uiSwiftUIFont(size: max(10, uiFontSize - 1), weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.red.opacity(0.88))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: isFloating ? IslandGlassPalette.popoverTint : ZedTheme.background))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.red.opacity(0.42), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(ZedTheme.isDark ? 0.30 : 0.10), radius: 6, x: 0, y: 2)
        .padding(.leading, indent)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
    }
}

private struct ExplorerTrashUndoBanner: View {
    let notice: ExplorerTrashUndoNotice
    let uiFontSize: CGFloat
    let onUndo: () -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void

    var body: some View {
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        HStack(spacing: 7) {
            Image(systemName: "trash")
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

            Text(L10n("status.movedToTrashFormat", notice.summaryName))
                .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            Button {
                onUndo()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(L10n("common.undo"))
                        .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize, weight: .semibold))
                }
                .foregroundColor(Color(nsColor: ZedTheme.function))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: ZedTheme.function).opacity(0.14))
                )
            }
            .buttonStyle(.plain)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: isFloating ? IslandGlassPalette.popoverTint : ZedTheme.background))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(ZedTheme.isDark ? 0.35 : 0.14), radius: 8, x: 0, y: 3)
        .onHover(perform: onHoverChanged)
    }
}

private struct FileTreeFlatRowView: View {
    let row: FileTreeDisplayRow
    let rowHeight: CGFloat
    let activeFilePath: String?
    let inactiveSplitFilePath: String?
    let selectedPaths: Set<String>
    let inlineEdit: ExplorerInlineEdit?
    let pendingPermanentDelete: ExplorerPendingPermanentDelete?
    let treeFocused: Bool
    let gitStatusByCanonicalPath: [String: GitChangedFileItem]
    let fileTags: ProjectFileTags
    let uiFontSize: CGFloat
    let uiFontFamily: String
    let themeCacheKey: String
    let actions: FileTreeActions

    @State private var isHovered = false
    @State private var targeted = false

    private var primaryItem: FileItem {
        row.primaryItem!
    }

    private func selection(for targetItem: FileItem) -> [URL] {
        let selected = actions.workspace.explorerSelection
        return selected.contains(targetItem.url) ? Array(selected) : [targetItem.url]
    }

    private func itemTag(for targetItem: FileItem) -> FileTagColor? {
        guard let rel = actions.workspace.normalizedWorkspaceRelativePath(for: targetItem.url) else { return nil }
        return fileTags.tags[rel]
    }

    private var activeRenameEdit: ExplorerInlineEdit? {
        guard let edit = inlineEdit, edit.renameTargetPath == primaryItem.url.standardized.path else {
            return nil
        }
        return edit
    }

    private var isActiveFile: Bool {
        !primaryItem.isDirectory && activeFilePath == primaryItem.canonicalPath
    }

    private var isSecondarySplitFile: Bool {
        !primaryItem.isDirectory && !isActiveFile && inactiveSplitFilePath == primaryItem.canonicalPath
    }

    private var isPendingPermanentDeleteTarget: Bool {
        guard let pending = pendingPermanentDelete else { return false }
        return row.segments.contains { pending.canonicalTargetPaths.contains($0.canonicalPath) }
    }

    private var anchoredPermanentDelete: ExplorerPendingPermanentDelete? {
        guard let pending = pendingPermanentDelete, pending.anchorPath == primaryItem.url.standardized.path else {
            return nil
        }
        return pending
    }

    private var isAnySegmentSelected: Bool {
        targeted || row.segments.contains { selectedPaths.contains($0.canonicalPath) }
    }

    @ViewBuilder
    private func contextMenuItems(for targetItem: FileItem) -> some View {
        let targetDirectory = targetItem.isDirectory ? targetItem.url : targetItem.url.deletingLastPathComponent()
        let itemSelection = selection(for: targetItem)

        if !targetItem.isDirectory {
            Button(L10n("explorer.context.open")) {
                actions.onOpen(targetItem.url)
            }
            if itemSelection.count == 2,
               let other = itemSelection.first(where: { $0 != targetItem.url }),
               !other.hasDirectoryPath {
                Button(L10n("compare.title")) { actions.workspace.compareFiles(targetItem.url, other) }
            } else {
                CompareFileMenu(workspace: actions.workspace, url: targetItem.url)
            }
            Divider()
        }

        Button(L10n("explorer.context.newFile")) {
            DispatchQueue.main.async {
                actions.onNewFile(targetDirectory)
            }
        }
        Button(L10n("explorer.context.newFolder")) {
            DispatchQueue.main.async {
                actions.onNewFolder(targetDirectory)
            }
        }

        Divider()

        Button(L10n("menu.edit.copy")) { actions.workspace.copyFiles(itemSelection, cut: false) }
        Button(L10n("menu.edit.cut")) { actions.workspace.copyFiles(itemSelection, cut: true) }
        Button(L10n("menu.edit.paste")) { actions.workspace.pasteFiles(into: targetDirectory) }
        Button(L10n("tree.terminal")) { actions.workspace.onOpenTerminalAt?(targetDirectory) }
        Button(L10n("search.context.findInFolder")) { actions.workspace.searchInFolder(targetDirectory) }
        Divider()
        Button(L10n("explorer.context.rename")) {
            DispatchQueue.main.async {
                actions.onRename(targetItem.url, targetItem.isDirectory)
            }
        }
        Button(L10n("explorer.context.duplicate")) {
            actions.onDuplicate(targetItem.url, targetItem.isDirectory)
        }
        Button(L10n("explorer.context.delete")) {
            let urls = itemSelection
            DispatchQueue.main.async { actions.workspace.trashFiles(urls) }
        }
        Button(L10n("explorer.context.deletePermanently"), role: .destructive) {
            let urls = itemSelection
            let anchorURL = targetItem.url
            DispatchQueue.main.async {
                actions.workspace.requestPermanentDelete(urls, anchor: anchorURL)
                actions.onRestoreTreeFocus()
            }
        }

        Divider()

        Button(L10n("tree.copyName")) { actions.workspace.copyFileName(targetItem.url) }
        Button(L10n("explorer.context.copyPath")) {
            actions.onCopyPath(targetItem.url, false)
        }
        Button(L10n("explorer.context.copyRelativePath")) {
            actions.onCopyPath(targetItem.url, true)
        }
        Button(L10n("explorer.context.revealInFinder")) {
            actions.onRevealInFinder(targetItem.url)
        }

        Divider()

        let tagTargets = itemSelection
        let targetTags = Set(tagTargets.compactMap { actions.workspace.fileTag(for: $0) })
        let anyTagged = !targetTags.isEmpty
        let tagMenuTitle = tagTargets.count > 1
            ? L10n("fileTag.menu.batchTitleFormat", tagTargets.count)
            : L10n("fileTag.menu.title")
        Menu(tagMenuTitle) {
            ForEach(FileTagColor.allCases) { color in
                let allHaveThisColor = !tagTargets.isEmpty && tagTargets.allSatisfy {
                    actions.workspace.fileTag(for: $0) == color
                }
                let titleText = allHaveThisColor
                    ? "\(fileTags.displayName(for: color)) ✓"
                    : fileTags.displayName(for: color)
                Button {
                    actions.workspace.setFileTag(color, for: tagTargets)
                } label: {
                    Label {
                        Text(titleText)
                    } icon: {
                        Image(nsImage: color.menuSwatchImage())
                            .renderingMode(.original)
                    }
                }
            }

            Divider()

            Button(L10n("fileTag.menu.clear")) {
                actions.workspace.setFileTag(nil, for: tagTargets)
            }
            .disabled(!anyTagged)

            Divider()

            Button(L10n("fileTag.menu.customizeLabels")) {
                DispatchQueue.main.async {
                    actions.workspace.isFileTagLabelsEditorPresented = true
                }
            }
        }
    }

    var body: some View {
        let _ = themeCacheKey
        let _ = uiFontFamily
        let item = primaryItem
        let ignored = row.isIgnored
        let renameEdit = activeRenameEdit
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let indent = CGFloat(row.depth) * 14 + 8
        let rowIconSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 1.08, minimum: 12)
        let chevronSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 0.80, minimum: 10)
        let chevronWidth = max(12, chevronSize + 2)
        let rowSelected = isAnySegmentSelected

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                    .frame(width: indent)

                if item.isDirectory {
                    Image(systemName: item.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: chevronSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: chevronWidth, height: rowHeight)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if renameEdit == nil {
                                actions.onToggleChevron(row)
                            }
                        }

                    Image(systemName: item.isExpanded ? "folder.fill" : "folder")
                        .font(.system(size: rowIconSize))
                        .foregroundColor(Color(nsColor: ignored ? ZedTheme.mutedText : ZedTheme.function))
                } else {
                    Spacer().frame(width: chevronWidth)
                    let previewLang: CodeLanguage = {
                        if let renameEdit {
                            let trimmed = renameEdit.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                return CodeLanguage.detect(from: URL(fileURLWithPath: trimmed))
                            }
                        }
                        return item.language
                    }()
                    Image(systemName: previewLang.iconName)
                        .font(.system(size: rowIconSize))
                        .foregroundColor(Color(nsColor: ignored ? ZedTheme.mutedText : previewLang.iconColor))
                }

                if let renameEdit {
                    let hasError = (renameEdit.errorMessage?.isEmpty == false)
                    let draftBinding = Binding(
                        get: { actions.workspace.explorerInlineEdit?.id == renameEdit.id ? (actions.workspace.explorerInlineEdit?.draftName ?? item.name) : renameEdit.draftName },
                        set: { actions.workspace.updateExplorerInlineDraft($0) }
                    )
                    InlineEditableTextField(
                        sessionID: renameEdit.id,
                        text: draftBinding,
                        placeholder: item.name,
                        font: ThemeManager.shared.uiNSFont(size: uiFontSize),
                        textColor: ZedTheme.primaryText,
                        selectStemOnly: !item.isDirectory,
                        selectAllOnFocus: item.isDirectory,
                        onSubmit: {
                            let finished = actions.workspace.commitExplorerInlineEdit(cancelOnError: false)
                            if finished {
                                actions.onRestoreTreeFocus()
                            }
                            return finished
                        },
                        onCancel: {
                            actions.workspace.cancelExplorerInlineEdit()
                            actions.onRestoreTreeFocus()
                        },
                        onBlur: {
                            guard actions.workspace.explorerInlineEdit?.id == renameEdit.id else { return }
                            _ = actions.workspace.commitExplorerInlineEdit(cancelOnError: true)
                        }
                    )
                    .frame(height: max(18, uiFontSize + 5))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(nsColor: isFloating ? IslandGlassPalette.softPillFill : ZedTheme.background))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(hasError ? Color.red.opacity(0.85) : Color(nsColor: ZedTheme.cursor), lineWidth: 1)
                    )
                } else if row.isCompactedDirectory {
                    HStack(spacing: 1) {
                        ForEach(Array(row.segments.enumerated()), id: \.element.id) { idx, seg in
                            if idx > 0 {
                                Text("/")
                                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.6))
                                    .padding(.horizontal, 1)
                            }
                            let isLast = (idx == row.segments.count - 1)
                            let segSelected = selectedPaths.contains(seg.canonicalPath)
                            CompactedFolderSegmentView(
                                segment: seg,
                                tag: itemTag(for: seg),
                                isSelected: segSelected,
                                isRowSelected: rowSelected,
                                isIgnored: ignored,
                                uiFontSize: uiFontSize,
                                onTap: {
                                    actions.onSelectSegment(row, seg, isLast)
                                },
                                onDrop: { items in
                                    actions.workspace.dropFiles(items, into: seg.url)
                                }
                            )
                            .draggable(ExplorerDrag(urls: selection(for: seg), owner: actions.workspace.workspaceID))
                            .contextMenu {
                                contextMenuItems(for: seg)
                            }
                        }
                    }

                    Spacer(minLength: 4)
                } else {
                    let tag = itemTag(for: item)
                    let nameWeight: Font.Weight = (isActiveFile || tag == .red)
                        ? .semibold
                        : (tag == .yellow || isSecondarySplitFile ? .medium : .regular)
                    let nameColor: NSColor = {
                        if let tag {
                            return tag.textNSColor(isDark: ZedTheme.isDark, isSelected: rowSelected || isActiveFile)
                        }
                        if isActiveFile || rowSelected {
                            return ZedTheme.primaryText
                        }
                        if ignored {
                            return ZedTheme.mutedText
                        }
                        return isSecondarySplitFile
                            ? ZedTheme.primaryText.withAlphaComponent(0.82)
                            : ZedTheme.secondaryText
                    }()

                    Text(item.name)
                        .fontWeight(nameWeight)
                        .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
                        .foregroundColor(Color(nsColor: nameColor))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !item.isDirectory,
                       let change = gitStatusByCanonicalPath[item.canonicalPath],
                       let gitStatusKind = FileTreeGitStatusKind.resolve(from: change) {
                        FileTreeGitStatusDotView(
                            kind: gitStatusKind,
                            tooltip: gitStatusKind.tooltip(for: change),
                            size: max(6.5, min(7.5, uiFontSize * 0.54))
                        )
                    }

                    Spacer(minLength: 4)
                }
            }
            .opacity(ignored && !rowSelected && !isActiveFile && renameEdit == nil ? 0.65 : 1.0)
            .padding(.trailing, 8)
            .frame(minHeight: rowHeight)
            .background(FileTreeIndentGuidesView(depth: row.depth, chevronWidth: chevronWidth))
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        renameEdit != nil
                            ? Color.clear
                            : (isPendingPermanentDeleteTarget
                                ? Color.red.opacity(0.12)
                                : (rowSelected
                                    ? Color(nsColor: ZedTheme.selectionBackground).opacity(treeFocused ? 0.78 : 0.48)
                                    : (isActiveFile
                                        ? Color(nsColor: ZedTheme.activeLineBackground).opacity(0.95)
                                        : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear))))
                    )
                    .padding(.horizontal, 4)
            )
            .overlay(alignment: .leading) {
                if isPendingPermanentDeleteTarget && renameEdit == nil {
                    RoundedRectangle(cornerRadius: 1.25)
                        .fill(Color.red.opacity(0.85))
                        .frame(width: 2.5)
                        .padding(.vertical, 3)
                        .padding(.leading, 4)
                } else if isActiveFile && renameEdit == nil {
                    RoundedRectangle(cornerRadius: 1.25)
                        .fill(Color(nsColor: ZedTheme.cursor))
                        .frame(width: 2.5)
                        .padding(.vertical, 3)
                        .padding(.leading, 4)
                } else if isSecondarySplitFile && renameEdit == nil {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color(nsColor: ZedTheme.mutedText).opacity(0.55))
                        .frame(width: 2)
                        .padding(.vertical, 4)
                        .padding(.leading, 4)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovered = hovering
            }
            .onTapGesture {
                if renameEdit == nil {
                    actions.onSelectSegment(row, item, true)
                }
            }
            .draggable(ExplorerDrag(urls: selection(for: item), owner: actions.workspace.workspaceID))
            .dropDestination(for: ExplorerDrag.self) { items, _ in
                actions.workspace.dropFiles(items, into: item.isDirectory ? item.url : item.url.deletingLastPathComponent())
            } isTargeted: { targeted = $0 }
            .contextMenu {
                contextMenuItems(for: item)
            }

            if let renameEdit, let errorMessage = renameEdit.errorMessage, !errorMessage.isEmpty {
                ExplorerInlineErrorLine(
                    message: errorMessage,
                    leadingIndent: indent + chevronWidth + 5 + rowIconSize + 5
                )
            }

            if let pending = anchoredPermanentDelete {
                ExplorerInlinePermanentDeleteConfirmView(
                    pending: pending,
                    depth: row.depth,
                    uiFontSize: uiFontSize,
                    onConfirm: {
                        _ = actions.workspace.confirmPendingPermanentDelete()
                        actions.onRestoreTreeFocus()
                    },
                    onCancel: {
                        actions.workspace.cancelPendingPermanentDelete()
                        actions.onRestoreTreeFocus()
                    }
                )
                .id("inline-perm-delete-\(pending.id.uuidString)")
            }
        }
    }
}

private struct CompactedFolderSegmentView: View {
    let segment: FileItem
    let tag: FileTagColor?
    let isSelected: Bool
    let isRowSelected: Bool
    let isIgnored: Bool
    let uiFontSize: CGFloat
    let onTap: () -> Void
    let onDrop: ([ExplorerDrag]) -> Bool

    @State private var isHovered = false
    @State private var isDropTargeted = false

    var body: some View {
        let nameWeight: Font.Weight = (tag == .red || isSelected) ? .semibold : (tag == .yellow ? .medium : .regular)
        let nameColor: NSColor = {
            if let tag {
                return tag.textNSColor(isDark: ZedTheme.isDark, isSelected: isSelected || isRowSelected)
            }
            if isSelected || isRowSelected || isHovered {
                return ZedTheme.primaryText
            }
            if isIgnored {
                return ZedTheme.mutedText
            }
            return ZedTheme.secondaryText
        }()

        Text(segment.name)
            .fontWeight(nameWeight)
            .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
            .foregroundColor(Color(nsColor: nameColor))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 2.5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3.5)
                    .fill(
                        isDropTargeted
                            ? Color.accentColor.opacity(0.24)
                            : (isSelected
                                ? Color(nsColor: ZedTheme.cursor).opacity(ZedTheme.isDark ? 0.24 : 0.16)
                                : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.95) : Color.clear))
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 3.5))
            .onHover { isHovered = $0 }
            .onTapGesture(perform: onTap)
            .dropDestination(for: ExplorerDrag.self) { items, _ in
                onDrop(items)
            } isTargeted: { isDropTargeted = $0 }
            .help(segment.url.lastPathComponent)
    }
}

// MARK: - File Tree Git Status Indicator (Decoupled from Learning Tags)

enum FileTreeGitStatusKind: String, CaseIterable, Equatable, Sendable {
    case added
    case untracked
    case modified
    case deleted
    case conflict
    case renamed

    static func resolve(from item: GitChangedFileItem) -> FileTreeGitStatusKind? {
        if item.isConflicted
            || item.displayStatus == "!"
            || item.indexStatus == "U"
            || item.worktreeStatus == "U"
            || (item.indexStatus == "A" && item.worktreeStatus == "A")
            || (item.indexStatus == "D" && item.worktreeStatus == "D") {
            return .conflict
        }
        if item.isUntracked || item.displayStatus == "?" {
            return .untracked
        }
        if item.worktreeStatus == "D"
            || (item.indexStatus == "D" && item.worktreeStatus == " ")
            || item.displayStatus == "D" {
            return .deleted
        }
        if item.indexStatus == "R" || item.worktreeStatus == "R" || item.displayStatus == "R" {
            return .renamed
        }
        if item.displayStatus == "A" || (item.indexStatus == "A" && item.worktreeStatus == " ") {
            return .added
        }
        if item.displayStatus == "M"
            || item.displayStatus == "T"
            || item.indexStatus == "M"
            || item.worktreeStatus == "M"
            || item.indexStatus == "C"
            || item.worktreeStatus == "C" {
            return .modified
        }
        return nil
    }

    static func buildStatusMap(from changes: [GitChangedFileItem]) -> [String: GitChangedFileItem] {
        guard !changes.isEmpty else { return [:] }
        var map: [String: GitChangedFileItem] = [:]
        map.reserveCapacity(changes.count)
        for change in changes {
            let key = change.url.resolvingSymlinksInPath().standardized.path
            map[key] = change
        }
        return map
    }

    func fillNSColor(isDark: Bool) -> NSColor {
        switch self {
        case .added, .untracked:
            return isDark ? NSColor(hex: 0x3FB950) : NSColor(hex: 0x1A7F37)
        case .modified:
            return isDark ? NSColor(hex: 0xE3B341) : NSColor(hex: 0xBF8700)
        case .deleted, .conflict:
            return isDark ? NSColor(hex: 0xF85149) : NSColor(hex: 0xCF222E)
        case .renamed:
            return isDark ? NSColor(hex: 0x58A6FF) : NSColor(hex: 0x0969DA)
        }
    }

    func strokeNSColor(isDark: Bool) -> NSColor {
        fillNSColor(isDark: isDark).withAlphaComponent(isDark ? 0.35 : 0.25)
    }

    @MainActor
    func tooltip(for item: GitChangedFileItem) -> String {
        switch self {
        case .added:
            return L10n("git.treeStatus.added")
        case .untracked:
            return L10n("git.treeStatus.untracked")
        case .modified:
            if item.isStaged && item.hasUnstagedChanges {
                return L10n("git.treeStatus.modifiedBoth")
            } else if item.isStaged {
                return L10n("git.treeStatus.modifiedStaged")
            } else {
                return L10n("git.treeStatus.modified")
            }
        case .deleted:
            return L10n("git.treeStatus.deleted")
        case .conflict:
            return L10n("git.treeStatus.conflict")
        case .renamed:
            if item.hasUnstagedChanges {
                return L10n("git.treeStatus.renamedModified")
            }
            return L10n("git.treeStatus.renamed")
        }
    }
}

private struct FileTreeGitStatusDotView: View {
    let kind: FileTreeGitStatusKind
    let tooltip: String
    var size: CGFloat = 7

    var body: some View {
        let isDark = ZedTheme.isDark
        Circle()
            .fill(Color(nsColor: kind.fillNSColor(isDark: isDark)))
            .overlay(
                Circle()
                    .strokeBorder(
                        Color(nsColor: kind.strokeNSColor(isDark: isDark)),
                        lineWidth: 0.5
                    )
            )
            .frame(width: size, height: size)
            .help(tooltip)
    }
}

// MARK: - File Tag UI Components

private struct FileTagDotView: View {
    let color: FileTagColor
    var tooltip: String? = nil
    var size: CGFloat = 7

    var body: some View {
        let isDark = ZedTheme.isDark
        let dot = Circle()
            .fill(Color(nsColor: color.fillNSColor(isDark: isDark)))
            .overlay(
                Circle()
                    .strokeBorder(
                        Color(nsColor: color.strokeNSColor(isDark: isDark)),
                        lineWidth: color == .white ? (isDark ? 0.75 : 1.0) : 0.6
                    )
            )
            .frame(width: size, height: size)
        if let tooltip, !tooltip.isEmpty {
            dot.help(tooltip)
        } else {
            dot
        }
    }
}

private struct FileTagFilterToolbarButton: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var activeFilterColor: FileTagColor? {
        if case .color(let color) = workspace.fileTagFilter { return color }
        return nil
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let iconSize = ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.08, minimum: 12)
        let isActive = workspace.fileTagFilter.isActive
        let hitWidth = max(24, iconSize + 10)
        let hitHeight = max(22, iconSize + 8)

        Menu {
            Button {
                workspace.setFileTagFilter(.all)
            } label: {
                Text(workspace.fileTagFilter == .all ? "\(L10n("fileTag.filter.all")) ✓" : L10n("fileTag.filter.all"))
            }

            Divider()

            ForEach(FileTagColor.allCases) { color in
                let count = workspace.fileTags.count(for: color)
                let name = workspace.displayName(for: color)
                let selected = workspace.fileTagFilter == .color(color)
                let title = selected ? "\(name) (\(count)) ✓" : "\(name) (\(count))"
                Button {
                    workspace.setFileTagFilter(.color(color))
                } label: {
                    Label {
                        Text(title)
                    } icon: {
                        Image(nsImage: color.menuSwatchImage())
                            .renderingMode(.original)
                    }
                }
            }

            Button {
                workspace.setFileTagFilter(.untagged)
            } label: {
                Text(workspace.fileTagFilter == .untagged ? "\(L10n("fileTag.filter.untagged")) ✓" : L10n("fileTag.filter.untagged"))
            }

            Divider()

            Button(L10n("fileTag.menu.customizeLabels")) {
                DispatchQueue.main.async {
                    workspace.isFileTagLabelsEditorPresented = true
                }
            }

            Button(L10n("fileTag.menu.importJSON")) {
                DispatchQueue.main.async {
                    workspace.presentImportFileTagsPanel()
                }
            }
        } label: {
            Group {
                if let activeColor = activeFilterColor {
                    FileTagDotView(color: activeColor, size: 8.5)
                        .frame(width: hitWidth, height: hitHeight)
                } else {
                    Image(systemName: isActive ? "tag.fill" : "tag")
                        .font(.system(size: iconSize, weight: .medium))
                        .foregroundColor(Color(nsColor: isActive ? ZedTheme.function : (isHovered ? ZedTheme.primaryText : ZedTheme.secondaryText)))
                        .frame(width: hitWidth, height: hitHeight)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        isActive
                            ? Color(nsColor: ZedTheme.activeTabBackground)
                            : (isHovered ? Color(nsColor: ZedTheme.hoverBackground).opacity(0.85) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(L10n("fileTag.filter.help"))
    }
}

private struct FileTagActiveFilterBanner: View {
    @ObservedObject var workspace: WorkspaceState
    let uiFontSize: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            switch workspace.fileTagFilter {
            case .all:
                EmptyView()
            case .color(let color):
                FileTagDotView(color: color, size: 7)
                Text(L10n("fileTag.filter.activeFormat", workspace.displayName(for: color)))
                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(1)
            case .untagged:
                Image(systemName: "tag.slash")
                    .font(.system(size: 10))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                Text(L10n("fileTag.filter.untagged"))
                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                workspace.setFileTagFilter(.all)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n("fileTag.filter.clear"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(Color(nsColor: ZedTheme.hoverBackground).opacity(0.45))
    }
}

private struct FileTagLabelsEditorSheet: View {
    @ObservedObject var workspace: WorkspaceState
    @Environment(\.dismiss) private var dismiss
    @State private var redDraft: String = ""
    @State private var yellowDraft: String = ""
    @State private var whiteDraft: String = ""

    private func binding(for color: FileTagColor) -> Binding<String> {
        switch color {
        case .red: return $redDraft
        case .yellow: return $yellowDraft
        case .white: return $whiteDraft
        }
    }

    var body: some View {
        let isDark = ZedTheme.isDark
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n("fileTag.editor.title"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Text(L10n("fileTag.editor.subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            }

            VStack(spacing: 10) {
                ForEach(FileTagColor.allCases) { color in
                    HStack(spacing: 10) {
                        FileTagDotView(color: color, size: 10)
                            .frame(width: 14)
                        Text(color.defaultDisplayName)
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .frame(width: 44, alignment: .leading)
                        TextField(
                            L10n("fileTag.editor.placeholder.\(color.rawValue)"),
                            text: binding(for: color)
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    }
                }
            }

            HStack {
                Button(L10n("fileTag.editor.reset")) {
                    redDraft = ""
                    yellowDraft = ""
                    whiteDraft = ""
                }
                .buttonStyle(.borderless)
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                Spacer()

                Button(L10n("common.cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n("fileTag.editor.save")) {
                    workspace.setFileTagLabels([
                        .red: redDraft,
                        .yellow: yellowDraft,
                        .white: whiteDraft
                    ])
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 340)
        .background(Color(nsColor: isDark ? ZedTheme.background : ZedTheme.sidebarBackground))
        .onAppear {
            redDraft = workspace.fileTags.customLabel(for: .red) ?? ""
            yellowDraft = workspace.fileTags.customLabel(for: .yellow) ?? ""
            whiteDraft = workspace.fileTags.customLabel(for: .white) ?? ""
        }
    }
}
