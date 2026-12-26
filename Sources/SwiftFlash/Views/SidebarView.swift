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

    private var activeFilePath: String? {
        workspace.focusedFileURL?.resolvingSymlinksInPath().standardized.path
    }

    private var inactiveSplitFilePath: String? {
        workspace.secondaryOpenFilePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardized.path }
    }

    private var selectedFilePaths: Set<String> {
        Set(workspace.explorerSelection.map { $0.resolvingSymlinksInPath().standardized.path })
    }

    private var preferredCreationDirectory: URL {
        let candidateURL = cursor ?? workspace.explorerSelection.first
        if let candidateURL,
           let item = visibleItems.first(where: { $0.url.standardized.path == candidateURL.standardized.path }) {
            return item.isDirectory ? item.url : item.url.deletingLastPathComponent()
        }
        return workspace.rootURL
    }

    private var treeActions: FileTreeActions {
        FileTreeActions(
            workspace: workspace,
            onSelect: { item in
                if workspace.explorerPendingPermanentDelete != nil {
                    workspace.cancelPendingPermanentDelete()
                }
                let modifiers = NSEvent.modifierFlags
                select(item, extending: modifiers.contains(.shift), toggling: modifiers.contains(.command))
                if modifiers.isDisjoint(with: [.shift, .command]) {
                    if item.isDirectory {
                        item.loadChildrenIfNeeded()
                        item.isExpanded.toggle()
                    } else { workspace.openFile(url: item.url) }
                }
                treeFocused = true
            },
            onOpen: { workspace.openFile(url: $0) },
            onNewFile: { workspace.beginInlineNewFile(inside: $0) },
            onNewFolder: { workspace.beginInlineNewFolder(inside: $0) },
            onRename: { workspace.beginInlineRename(at: $0, isDirectory: $1) },
            onDuplicate: { workspace.duplicateItem(at: $0, isDirectory: $1) },
            onCopyPath: { workspace.copyPathToPasteboard($0, relative: $1) },
            onRevealInFinder: { workspace.revealInFinder($0) },
            onRestoreTreeFocus: { treeFocused = true }
        )
    }

    private var activeTagFilterVisiblePaths: Set<String>? {
        guard case .color(let color) = workspace.fileTagFilter else { return nil }
        return workspace.fileTags.visiblePaths(matching: color)
    }

    private func isItemVisible(_ item: FileItem, visibleColorPaths: Set<String>?, parentMatchedColor: Bool) -> Bool {
        switch workspace.fileTagFilter {
        case .all:
            return true
        case .color:
            guard let rel = workspace.normalizedWorkspaceRelativePath(for: item.url) else { return false }
            return parentMatchedColor || (visibleColorPaths?.contains(rel) == true)
        case .untagged:
            guard let rel = workspace.normalizedWorkspaceRelativePath(for: item.url) else { return true }
            return workspace.fileTags.tags[rel] == nil
        }
    }

    private var visibleItems: [FileItem] {
        let visibleColorPaths = activeTagFilterVisiblePaths
        let filterColor: FileTagColor? = {
            if case .color(let c) = workspace.fileTagFilter { return c }
            return nil
        }()
        func flatten(_ items: [FileItem], parentMatchedColor: Bool) -> [FileItem] {
            items.flatMap { item -> [FileItem] in
                guard isItemVisible(item, visibleColorPaths: visibleColorPaths, parentMatchedColor: parentMatchedColor) else {
                    return []
                }
                let selfMatchedColor: Bool = {
                    guard let filterColor, let rel = workspace.normalizedWorkspaceRelativePath(for: item.url) else {
                        return false
                    }
                    return parentMatchedColor || workspace.fileTags.tags[rel] == filterColor
                }()
                return [item] + (item.isExpanded ? flatten(item.children ?? [], parentMatchedColor: selfMatchedColor) : [])
            }
        }
        return flatten(workspace.rootItems, parentMatchedColor: false)
    }

    private func select(_ item: FileItem, extending: Bool, toggling: Bool = false) {
        cursor = item.url
        if extending {
            let rows = visibleItems
            if let a = rows.firstIndex(where: { $0.url == anchor }),
               let b = rows.firstIndex(where: { $0.url == item.url }) {
                workspace.explorerSelection = Set(rows[min(a,b)...max(a,b)].map(\.url))
                return
            }
        }
        anchor = item.url
        if toggling { workspace.explorerSelection.formSymmetricDifference([item.url]) }
        else { workspace.explorerSelection = [item.url] }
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
        let rows = visibleItems
        let index = rows.firstIndex { $0.url == cursor }
        let current = index.map { rows[$0] }
        let directory = current.map { $0.isDirectory ? $0.url : $0.url.deletingLastPathComponent() } ?? workspace.rootURL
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
        case 53: workspace.explorerSelection = []; cursor = nil; anchor = nil
        case 36:
            if let current, selection.count == 1, selection.contains(current.url) {
                workspace.beginInlineRename(at: current.url, isDirectory: current.isDirectory)
            }
        case 125, 126:
            guard !rows.isEmpty else { return true }
            let next = min(rows.count - 1, max(0, (index ?? -1) + (code == 125 ? 1 : -1)))
            select(rows[next], extending: flags.contains(.shift))
        case 123, 124:
            guard let current else { return true }
            if code == 123 && !current.isExpanded {
                if let parent = rows.first(where: { $0.url.path == current.url.deletingLastPathComponent().path }) {
                    select(parent, extending: false)
                }
            } else if current.isDirectory {
                current.loadChildrenIfNeeded()
                current.isExpanded = code == 124
            }
        default: return false
        }
        return true
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        VStack(spacing: 0) {
            if isFloating {
                FloatingSidebarHeaderView(workspace: workspace)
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
        return VStack(spacing: 0) {
            // Project Toolbar (minimal header, no duplicate project switcher)
            HStack(spacing: 4) {
                Text(
                    isFloating
                        ? L10n("sidebar.explorer.title").uppercased()
                        : (workspace.hasWorkspaceOpen ? workspace.rootURL.lastPathComponent : L10n("sidebar.explorer.title"))
                )
                .font(themeManager.uiSwiftUIFont(size: isFloating ? 10 : 11, weight: .semibold))
                .foregroundColor(Color(nsColor: isFloating ? ZedTheme.mutedText : ZedTheme.secondaryText))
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
            .frame(height: themeManager.windowLayoutStyle == .floatingIslands ? 28 : 32)

            if themeManager.windowLayoutStyle == .floatingIslands {
                Rectangle()
                    .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                    .frame(height: 1)
            } else {
                ChromeHairline()
            }

            if workspace.hasWorkspaceOpen, workspace.fileTagFilter.isActive {
                FileTagActiveFilterBanner(workspace: workspace, uiFontSize: themeManager.uiCompactFontSize)
                if themeManager.windowLayoutStyle == .floatingIslands {
                    Rectangle()
                        .fill(Color(nsColor: IslandGlassPalette.hairlineSeparator))
                        .frame(height: 1)
                } else {
                    ChromeHairline()
                }
            }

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
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if let edit = workspace.explorerInlineEdit,
                               edit.renameTargetPath == nil,
                               edit.parentDirectoryPath == workspace.rootURL.standardized.path {
                                ExplorerInlineCreateRowView(
                                    workspace: workspace,
                                    edit: edit,
                                    depth: 0,
                                    uiFontSize: themeManager.uiFontSize,
                                    onRestoreTreeFocus: { treeFocused = true }
                                )
                                .id("inline-edit-\(edit.id.uuidString)")
                            }

                            let visibleColorPaths = activeTagFilterVisiblePaths
                            let rootHasNoTagMatches: Bool = {
                                guard case .color = workspace.fileTagFilter else { return false }
                                return workspace.rootItems.allSatisfy {
                                    !isItemVisible($0, visibleColorPaths: visibleColorPaths, parentMatchedColor: false)
                                }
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
                            ForEach(workspace.rootItems) { item in
                                if isItemVisible(item, visibleColorPaths: visibleColorPaths, parentMatchedColor: false) {
                                    FileTreeNodeView(
                                        item: item,
                                        activeFilePath: currentPath,
                                        inactiveSplitFilePath: secondaryPath,
                                        selectedPaths: selectedPaths,
                                        inlineEdit: workspace.explorerInlineEdit,
                                        pendingPermanentDelete: workspace.explorerPendingPermanentDelete,
                                        treeFocused: treeFocused,
                                        gitIgnoredPaths: workspace.gitIgnoredPaths,
                                        gitStatusByCanonicalPath: gitStatusMap,
                                        parentIgnored: false,
                                        fileTags: workspace.fileTags,
                                        fileTagFilter: workspace.fileTagFilter,
                                        visibleColorTagPaths: visibleColorPaths,
                                        parentMatchedColorTag: false,
                                        uiFontSize: themeManager.uiFontSize,
                                        uiFontFamily: themeManager.uiFontFamily,
                                        themeCacheKey: themeManager.activeThemeCacheKey,
                                        depth: 0,
                                        actions: actions
                                    )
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
                            Button(L10n("explorer.context.refresh")) {
                                workspace.reloadWorkspace()
                            }
                            Button(L10n("explorer.context.revealInFinder")) {
                                workspace.revealInFinder(workspace.rootURL)
                            }
                        }
                    }
                    .background(TreeResponder(requestFocus: $treeFocused, handle: treeKey))
                  }
                  .onChange(of: cursor) { _, value in
                      if let suppressed = revealedCursorPath {
                          revealedCursorPath = nil
                          if suppressed == value?.standardized.path { return }
                      }
                      if let value { reader.scrollTo(value.standardized.path) }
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
                              reader.scrollTo(std.path, anchor: .center)
                          }
                          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                              guard workspace.revealRequest == requestID else { return }
                              reader.scrollTo(std.path, anchor: .center)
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
                  .onChange(of: workspace.rootURL) { _, _ in cursor = nil; anchor = nil }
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
        .sheet(isPresented: $workspace.isFileTagLabelsEditorPresented) {
            FileTagLabelsEditorSheet(workspace: workspace)
        }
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

// MARK: - Explorer File Tree Row (Decoupled from WorkspaceState ObservableObject)

private struct FileTreeActions {
    let workspace: WorkspaceState
    let onSelect: (FileItem) -> Void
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
        let indent = CGFloat(depth) * 14 + 8
        let hasError = (edit.errorMessage?.isEmpty == false)
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let icon = iconSpec

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Spacer().frame(width: indent)
                Spacer().frame(width: max(12, chevronSize + 2))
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

            if let errorMessage = edit.errorMessage, !errorMessage.isEmpty {
                ExplorerInlineErrorLine(
                    message: errorMessage,
                    leadingIndent: indent + max(12, chevronSize + 2) + 5 + rowIconSize + 5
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

private struct FileTreeNodeView: View {
    @ObservedObject var item: FileItem
    let activeFilePath: String?
    let inactiveSplitFilePath: String?
    let selectedPaths: Set<String>
    let inlineEdit: ExplorerInlineEdit?
    let pendingPermanentDelete: ExplorerPendingPermanentDelete?
    let treeFocused: Bool
    let gitIgnoredPaths: Set<String>
    let gitStatusByCanonicalPath: [String: GitChangedFileItem]
    let parentIgnored: Bool
    let fileTags: ProjectFileTags
    let fileTagFilter: FileTagFilter
    let visibleColorTagPaths: Set<String>?
    let parentMatchedColorTag: Bool
    let uiFontSize: CGFloat
    let uiFontFamily: String
    let themeCacheKey: String
    let depth: Int
    let actions: FileTreeActions
    @State private var isHovered = false

    @State private var targeted = false
    private var selection: [URL] {
        let selected = actions.workspace.explorerSelection
        return selected.contains(item.url) ? Array(selected) : [item.url]
    }

    private var itemRelativePath: String? {
        actions.workspace.normalizedWorkspaceRelativePath(for: item.url)
    }

    private var itemTag: FileTagColor? {
        guard let rel = itemRelativePath else { return nil }
        return fileTags.tags[rel]
    }

    private var itemMatchesFilterColor: Bool {
        if parentMatchedColorTag { return true }
        guard case .color(let color) = fileTagFilter else { return false }
        return itemTag == color
    }

    private func isChildVisible(_ child: FileItem) -> Bool {
        switch fileTagFilter {
        case .all:
            return true
        case .color:
            guard let rel = actions.workspace.normalizedWorkspaceRelativePath(for: child.url) else { return false }
            return itemMatchesFilterColor || (visibleColorTagPaths?.contains(rel) == true)
        case .untagged:
            guard let rel = actions.workspace.normalizedWorkspaceRelativePath(for: child.url) else { return true }
            return fileTags.tags[rel] == nil
        }
    }

    private var activeRenameEdit: ExplorerInlineEdit? {
        guard let edit = inlineEdit, edit.renameTargetPath == item.url.standardized.path else {
            return nil
        }
        return edit
    }

    private var childInlineCreateEdit: ExplorerInlineEdit? {
        guard item.isDirectory,
              let edit = inlineEdit,
              edit.renameTargetPath == nil,
              edit.parentDirectoryPath == item.url.standardized.path else {
            return nil
        }
        return edit
    }

    private var isActiveFile: Bool {
        !item.isDirectory && activeFilePath == item.canonicalPath
    }

    private var isSecondarySplitFile: Bool {
        !item.isDirectory && !isActiveFile && inactiveSplitFilePath == item.canonicalPath
    }

    private var isPendingPermanentDeleteTarget: Bool {
        pendingPermanentDelete?.canonicalTargetPaths.contains(item.canonicalPath) == true
    }

    private var anchoredPermanentDelete: ExplorerPendingPermanentDelete? {
        guard let pending = pendingPermanentDelete, pending.anchorPath == item.url.standardized.path else {
            return nil
        }
        return pending
    }

    private var isSelected: Bool {
        targeted || selectedPaths.contains(item.canonicalPath)
    }

    private var isIgnored: Bool {
        parentIgnored || gitIgnoredPaths.contains(item.url.standardized.path)
    }

    var body: some View {
        let _ = themeCacheKey
        let _ = uiFontFamily
        let ignored = isIgnored
        let renameEdit = activeRenameEdit
        let isFloating = ThemeManager.shared.windowLayoutStyle == .floatingIslands
        let indent = CGFloat(depth) * 14 + 8
        let rowIconSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 1.08, minimum: 12)
        let chevronSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 0.80, minimum: 10)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Spacer()
                    .frame(width: indent)

                if item.isDirectory {
                    Image(systemName: item.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: chevronSize, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: max(12, chevronSize + 2))

                    Image(systemName: item.isExpanded ? "folder.fill" : "folder")
                        .font(.system(size: rowIconSize))
                        .foregroundColor(Color(nsColor: ignored ? ZedTheme.mutedText : ZedTheme.function))
                } else {
                    Spacer().frame(width: max(12, chevronSize + 2))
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
                } else {
                    let tag = itemTag
                    let nameWeight: Font.Weight = (isActiveFile || tag == .red)
                        ? .semibold
                        : (tag == .yellow || isSecondarySplitFile ? .medium : .regular)
                    let nameColor: NSColor = {
                        if let tag {
                            return tag.textNSColor(isDark: ZedTheme.isDark, isSelected: isSelected || isActiveFile)
                        }
                        if isActiveFile || isSelected {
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
            .opacity(ignored && !isSelected && !isActiveFile && renameEdit == nil ? 0.65 : 1.0)
            .padding(.vertical, renameEdit != nil ? 2.5 : 3.5)
            .padding(.trailing, 8)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        renameEdit != nil
                            ? Color.clear
                            : (isPendingPermanentDeleteTarget
                                ? Color.red.opacity(0.12)
                                : (isSelected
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
            .id(item.id)
            .onTapGesture {
                if renameEdit == nil {
                    actions.onSelect(item)
                }
            }
            .draggable(ExplorerDrag(urls: selection, owner: actions.workspace.workspaceID))
            .dropDestination(for: ExplorerDrag.self) { items, _ in
                actions.workspace.dropFiles(items, into: item.isDirectory ? item.url : item.url.deletingLastPathComponent())
            } isTargeted: { targeted = $0 }
            .contextMenu {
                let targetDirectory = item.isDirectory ? item.url : item.url.deletingLastPathComponent()

                if !item.isDirectory {
                    Button(L10n("explorer.context.open")) {
                        actions.onOpen(item.url)
                    }
                    if selection.count == 2, let other = selection.first(where: { $0 != item.url }), !other.hasDirectoryPath {
                        Button(L10n("compare.title")) { actions.workspace.compareFiles(item.url, other) }
                    } else {
                        CompareFileMenu(workspace: actions.workspace, url: item.url)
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

                Button(L10n("menu.edit.copy")) { actions.workspace.copyFiles(selection, cut: false) }
                Button(L10n("menu.edit.cut")) { actions.workspace.copyFiles(selection, cut: true) }
                Button(L10n("menu.edit.paste")) { actions.workspace.pasteFiles(into: targetDirectory) }
                Button(L10n("tree.terminal")) { actions.workspace.onOpenTerminalAt?(targetDirectory) }
                Button(L10n("search.context.findInFolder")) { actions.workspace.searchInFolder(targetDirectory) }
                Divider()
                Button(L10n("explorer.context.rename")) {
                    DispatchQueue.main.async {
                        actions.onRename(item.url, item.isDirectory)
                    }
                }
                Button(L10n("explorer.context.duplicate")) {
                    actions.onDuplicate(item.url, item.isDirectory)
                }
                Button(L10n("explorer.context.delete")) {
                    let urls = selection
                    DispatchQueue.main.async { actions.workspace.trashFiles(urls) }
                }
                Button(L10n("explorer.context.deletePermanently"), role: .destructive) {
                    let urls = selection
                    let anchorURL = item.url
                    DispatchQueue.main.async {
                        actions.workspace.requestPermanentDelete(urls, anchor: anchorURL)
                        actions.onRestoreTreeFocus()
                    }
                }

                Divider()

                Button(L10n("tree.copyName")) { actions.workspace.copyFileName(item.url) }
                Button(L10n("explorer.context.copyPath")) {
                    actions.onCopyPath(item.url, false)
                }
                Button(L10n("explorer.context.copyRelativePath")) {
                    actions.onCopyPath(item.url, true)
                }
                Button(L10n("explorer.context.revealInFinder")) {
                    actions.onRevealInFinder(item.url)
                }

                Divider()

                let tagTargets = selection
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

            if let renameEdit, let errorMessage = renameEdit.errorMessage, !errorMessage.isEmpty {
                ExplorerInlineErrorLine(
                    message: errorMessage,
                    leadingIndent: indent + max(12, chevronSize + 2) + 5 + rowIconSize + 5
                )
            }

            if let pending = anchoredPermanentDelete {
                ExplorerInlinePermanentDeleteConfirmView(
                    pending: pending,
                    depth: depth,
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

            if item.isDirectory && item.isExpanded {
                if let createEdit = childInlineCreateEdit {
                    ExplorerInlineCreateRowView(
                        workspace: actions.workspace,
                        edit: createEdit,
                        depth: depth + 1,
                        uiFontSize: uiFontSize,
                        onRestoreTreeFocus: actions.onRestoreTreeFocus
                    )
                    .id("inline-edit-\(createEdit.id.uuidString)")
                }
                if let children = item.children {
                    ForEach(children) { child in
                        if isChildVisible(child) {
                            FileTreeNodeView(
                                item: child,
                                activeFilePath: activeFilePath,
                                inactiveSplitFilePath: inactiveSplitFilePath,
                                selectedPaths: selectedPaths,
                                inlineEdit: inlineEdit,
                                pendingPermanentDelete: pendingPermanentDelete,
                                treeFocused: treeFocused,
                                gitIgnoredPaths: gitIgnoredPaths,
                                gitStatusByCanonicalPath: gitStatusByCanonicalPath,
                                parentIgnored: ignored,
                                fileTags: fileTags,
                                fileTagFilter: fileTagFilter,
                                visibleColorTagPaths: visibleColorTagPaths,
                                parentMatchedColorTag: itemMatchesFilterColor,
                                uiFontSize: uiFontSize,
                                uiFontFamily: uiFontFamily,
                                themeCacheKey: themeCacheKey,
                                depth: depth + 1,
                                actions: actions
                            )
                        }
                    }
                }
            }
        }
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
