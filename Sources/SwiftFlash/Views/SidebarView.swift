import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isCreatingFile = false
    @State private var anchor: URL?
    @State private var cursor: URL?
    @State private var treeFocused = false
    @State private var rootTargeted = false
    @State private var newFileName = ""

    private var activeFilePath: String? {
        workspace.focusedFileURL?.resolvingSymlinksInPath().standardized.path
    }

    private var inactiveSplitFilePath: String? {
        workspace.secondaryOpenFilePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardized.path }
    }

    private var selectedFilePaths: Set<String> {
        Set(workspace.explorerSelection.map { $0.resolvingSymlinksInPath().standardized.path })
    }

    private var treeActions: FileTreeActions {
        FileTreeActions(
            workspace: workspace,
            onSelect: { item in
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
            onNewFile: { workspace.promptNewFile(inside: $0) },
            onNewFolder: { workspace.promptNewFolder(inside: $0) },
            onRename: { workspace.promptRenameItem(at: $0, isDirectory: $1) },
            onDuplicate: { workspace.duplicateItem(at: $0, isDirectory: $1) },
            onCopyPath: { workspace.copyPathToPasteboard($0, relative: $1) },
            onRevealInFinder: { workspace.revealInFinder($0) }
        )
    }

    private var visibleItems: [FileItem] {
        func flatten(_ items: [FileItem]) -> [FileItem] {
            items.flatMap { [$0] + ($0.isExpanded ? flatten($0.children ?? []) : []) }
        }
        return flatten(workspace.rootItems)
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
        let selection = Array(workspace.explorerSelection)
        let rows = visibleItems
        let index = rows.firstIndex { $0.url == cursor }
        let current = index.map { rows[$0] }
        let directory = current.map { $0.isDirectory ? $0.url : $0.url.deletingLastPathComponent() } ?? workspace.rootURL
        if flags.contains(.command) {
            switch code {
            case 8, 7: workspace.copyFiles(selection, cut: code == 7)
            case 9: workspace.pasteFiles(into: directory, move: flags.contains(.option))
            case 51: workspace.trashFiles(selection)
            default: return false
            }
            return true
        }
        switch code {
        case 53: workspace.explorerSelection = []; cursor = nil; anchor = nil
        case 36:
            if let current, selection.count == 1, selection.contains(current.url) {
                workspace.promptRenameItem(at: current.url, isDirectory: current.isDirectory)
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
                    ChromeGhostIconButton(
                        icon: "doc.badge.plus",
                        iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.15, minimum: 13),
                        helpText: L10n("sidebar.explorer.newFileHelp")
                    ) {
                        newFileName = ""
                        isCreatingFile.toggle()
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
                        icon: themeManager.editing.followFile ? "link" : "link",
                        isActive: themeManager.editing.followFile,
                        accentColor: themeManager.editing.followFile ? ZedTheme.function : nil,
                        helpText: L10n(themeManager.editing.followFile ? "tree.followToggle.onHelp" : "tree.followToggle.offHelp")
                    ) {
                        themeManager.editing.followFile.toggle()
                        if themeManager.editing.followFile && workspace.explorerSelection.count <= 1 {
                            workspace.revealFile(workspace.focusedFileURL, explicit: false)
                        }
                    }
                    ChromeGhostIconButton(
                        icon: "scope",
                        isDisabled: workspace.focusedFileURL == nil,
                        helpText: L10n("tree.reveal")
                    ) { workspace.revealFile(workspace.focusedFileURL, explicit: true) }
                    ChromeGhostIconButton(icon: "arrow.up.left.and.arrow.down.right", helpText: L10n("tree.collapse")) {
                        @MainActor func collapse(_ items: [FileItem]) {
                            for item in items where item.isDirectory {
                                item.isExpanded = false
                                collapse(item.children ?? [])
                            }
                        }
                        collapse(workspace.rootItems)
                    }
                    ChromeGhostIconButton(
                        icon: "arrow.clockwise",
                        iconSize: ThemeManager.iconSize(forFontSize: themeManager.uiCompactFontSize, ratio: 1.12, minimum: 13),
                        helpText: L10n("sidebar.explorer.refreshHelp")
                    ) {
                        workspace.reloadWorkspace()
                    }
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

            if isCreatingFile {
                HStack(spacing: 6) {
                    TextField(L10n("sidebar.explorer.newFilePlaceholder"), text: $newFileName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(
                            Color(nsColor: isFloating ? IslandGlassPalette.softPillFill : ZedTheme.background)
                        )
                        .cornerRadius(4)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color(nsColor: ZedTheme.cursor), lineWidth: 1)
                        )
                        .onSubmit {
                            let trimmed = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                workspace.createFileInWorkspace(named: trimmed)
                            }
                            isCreatingFile = false
                        }

                    Button {
                        isCreatingFile = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 4)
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
                            ForEach(workspace.rootItems) { item in
                                FileTreeNodeView(
                                    item: item,
                                    activeFilePath: currentPath,
                                    inactiveSplitFilePath: secondaryPath,
                                    selectedPaths: selectedPaths,
                                    treeFocused: treeFocused,
                                    gitIgnoredPaths: workspace.gitIgnoredPaths,
                                    parentIgnored: false,
                                    uiFontSize: themeManager.uiFontSize,
                                    uiFontFamily: themeManager.uiFontFamily,
                                    themeCacheKey: themeManager.activeThemeCacheKey,
                                    depth: 0,
                                    actions: actions
                                )
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                        .padding(.vertical, 4)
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
                                    workspace.promptNewFile(inside: workspace.rootURL)
                                }
                            }
                            Button(L10n("explorer.context.newFolder")) {
                                DispatchQueue.main.async {
                                    workspace.promptNewFolder(inside: workspace.rootURL)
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
                      if let value { reader.scrollTo(value.standardized.path) }
                  }
                  .onChange(of: workspace.revealRequest, initial: true) { _, _ in
                      if let url = workspace.explorerSelection.first {
                          let std = url.standardized
                          anchor = std
                          cursor = std
                          DispatchQueue.main.async { reader.scrollTo(std.path, anchor: .center) }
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
                  .onChange(of: workspace.rootURL) { _, _ in cursor = nil; anchor = nil }
                }
            }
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
}

private struct FileTreeNodeView: View {
    @ObservedObject var item: FileItem
    let activeFilePath: String?
    let inactiveSplitFilePath: String?
    let selectedPaths: Set<String>
    let treeFocused: Bool
    let gitIgnoredPaths: Set<String>
    let parentIgnored: Bool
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

    private var isActiveFile: Bool {
        !item.isDirectory && activeFilePath == item.canonicalPath
    }

    private var isSecondarySplitFile: Bool {
        !item.isDirectory && !isActiveFile && inactiveSplitFilePath == item.canonicalPath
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
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Spacer()
                    .frame(width: CGFloat(depth) * 14 + 8)

                let rowIconSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 1.08, minimum: 12)
                let chevronSize = ThemeManager.iconSize(forFontSize: uiFontSize, ratio: 0.80, minimum: 10)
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
                    Image(systemName: item.language.iconName)
                        .font(.system(size: rowIconSize))
                        .foregroundColor(Color(nsColor: ignored ? ZedTheme.mutedText : item.language.iconColor))
                }

                Text(item.name)
                    .fontWeight(isActiveFile ? .semibold : (isSecondarySplitFile ? .medium : .regular))
                    .font(ThemeManager.shared.uiSwiftUIFont(size: uiFontSize))
                    .foregroundColor(
                        (isActiveFile || isSelected)
                            ? Color(nsColor: ZedTheme.primaryText)
                            : Color(nsColor: ignored ? ZedTheme.mutedText : (isSecondarySplitFile ? ZedTheme.primaryText.withAlphaComponent(0.82) : ZedTheme.secondaryText))
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()
            }
            .opacity(ignored && !isSelected && !isActiveFile ? 0.65 : 1.0)
            .padding(.vertical, 3.5)
            .padding(.trailing, 8)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        isSelected
                            ? Color(nsColor: ZedTheme.selectionBackground).opacity(treeFocused ? 0.78 : 0.48)
                            : (isActiveFile
                                ? Color(nsColor: ZedTheme.activeLineBackground).opacity(0.95)
                                : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear))
                    )
                    .padding(.horizontal, 4)
            )
            .overlay(alignment: .leading) {
                if isActiveFile {
                    RoundedRectangle(cornerRadius: 1.25)
                        .fill(Color(nsColor: ZedTheme.cursor))
                        .frame(width: 2.5)
                        .padding(.vertical, 3)
                        .padding(.leading, 4)
                } else if isSecondarySplitFile {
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
            .onTapGesture { actions.onSelect(item) }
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
                Button(L10n("explorer.context.delete"), role: .destructive) {
                    let urls = selection
                    DispatchQueue.main.async { actions.workspace.trashFiles(urls) }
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
            }

            if item.isDirectory && item.isExpanded, let children = item.children {
                ForEach(children) { child in
                    FileTreeNodeView(
                        item: child,
                        activeFilePath: activeFilePath,
                        inactiveSplitFilePath: inactiveSplitFilePath,
                        selectedPaths: selectedPaths,
                        treeFocused: treeFocused,
                        gitIgnoredPaths: gitIgnoredPaths,
                        parentIgnored: ignored,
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
