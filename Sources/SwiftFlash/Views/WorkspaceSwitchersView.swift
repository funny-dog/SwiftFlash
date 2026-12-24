import AppKit
import SwiftUI

// MARK: - 1. Zed Project / Directory Switcher

struct ZedProjectSwitcherView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var hoveredIndex: Int? = nil
    @State private var keyboardScrollNonce: Int = 0

    private var windowMatches: [URL] {
        workspace.windowProjects.filter { switcherFuzzyMatches(query: query, candidate: $0.lastPathComponent) }
    }

    private var recentMatches: [URL] {
        let windowPaths = Set(workspace.windowProjects.map { $0.standardized.path })
        let filtered = workspace.recentProjects.filter { url in
            !windowPaths.contains(url.standardized.path)
                && switcherFuzzyMatches(query: query, candidate: url.lastPathComponent)
        }
        return workspace.sortedRecentProjects(filtered)
    }

    private var combinedItems: [URL] {
        windowMatches + recentMatches
    }

    var body: some View {
        VStack(spacing: 0) {
            SwitcherSearchInput(placeholder: L10n("switcher.project.searchPlaceholder"), query: $query) {
                selectHighlighted()
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if !windowMatches.isEmpty {
                            SwitcherSectionHeader(title: L10n("switcher.project.thisWindow"))
                            ForEach(Array(windowMatches.enumerated()), id: \.element.path) { idx, url in
                                projectRow(url: url, index: idx)
                            }
                        }

                        if !recentMatches.isEmpty {
                            if !windowMatches.isEmpty {
                                Divider()
                                    .overlay(Color(nsColor: ZedTheme.border).opacity(0.65))
                                    .padding(.vertical, 4)
                            }
                            HStack {
                                SwitcherSectionHeader(title: L10n("switcher.project.recentProjects"))
                                Spacer()
                                Button(L10n("project.clearRecent")) {
                                    workspace.clearRecentProjects(keepPinned: true)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .cursor(.pointingHand)
                                .padding(.trailing, 12)
                            }
                            ForEach(Array(recentMatches.enumerated()), id: \.element.path) { offset, url in
                                let globalIdx = windowMatches.count + offset
                                projectRow(url: url, index: globalIdx)
                            }
                        }

                        if combinedItems.isEmpty {
                            Text(L10n("switcher.project.empty"))
                                .font(.system(size: 12))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 16)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 360)
                .onChange(of: keyboardScrollNonce) { _, _ in
                    proxy.scrollTo(selectedIndex)
                }
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))

            VStack(spacing: 2) {
                footerActionRow(title: L10n("switcher.project.openFolders"), icon: "folder") {
                    workspace.dismissOverlay()
                    workspace.openFolderPanel()
                }
                footerActionRow(title: L10n("switcher.project.addFolder"), icon: "folder.badge.plus") {
                    workspace.dismissOverlay()
                    workspace.addFolderToWindowPanel()
                }
            }
            .padding(.vertical, 5)
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            hoveredIndex = nil
            keyboardScrollNonce &+= 1
        }
        .modifier(
            SwitcherKeyboardHandler(
                itemCount: combinedItems.count,
                selectedIndex: $selectedIndex,
                keyboardScrollNonce: $keyboardScrollNonce,
                hostWindow: { workspace.hostWindow },
                onDismiss: { workspace.dismissOverlay() }
            )
        )
    }

    private func projectRow(url: URL, index: Int) -> some View {
        let isCurrent = url.standardized.path == workspace.rootURL.standardized.path
        let isPinned = workspace.isProjectPinned(url)
        let exists = WorkspaceState.isExistingDirectory(url)
        let isSelected = index == selectedIndex
        let isHovered = index == hoveredIndex
        let displayTitle = workspace.displayNameForProject(url, among: combinedItems)
        return Button {
            workspace.switchProject(to: url)
        } label: {
            HStack(spacing: 8) {
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                }

                Text(displayTitle)
                    .font(.system(size: 13.5, weight: isCurrent ? .medium : .regular))
                    .foregroundColor(Color(nsColor: exists ? ZedTheme.primaryText : ZedTheme.mutedText))
                    .lineLimit(1)

                if !exists {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                        .help(L10n("project.missingPath"))
                }

                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }

                Spacer()

                if isSelected || isHovered {
                    Text(switcherAbbreviatedPath(url.deletingLastPathComponent()))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isSelected
                            ? Color(nsColor: ZedTheme.selectionBackground)
                            : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                    )
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
        .id(index)
        .onHover { hovering in
            if hovering {
                hoveredIndex = index
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
        .contextMenu {
            Button(isPinned ? L10n("project.unpin") : L10n("project.pin")) {
                workspace.togglePinProject(url)
            }
            if exists {
                Button(L10n("project.openInNewWindow")) {
                    workspace.dismissOverlay()
                    workspace.onOpenProjectInNewWindowRequested?(url)
                }
                Button(L10n("explorer.context.revealInFinder")) {
                    workspace.revealInFinder(url)
                }
            }
            if !isCurrent {
                Divider()
                Button(L10n("project.removeFromRecent"), role: .destructive) {
                    workspace.removeRecentProject(url)
                }
            }
        }
    }

    private func footerActionRow(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
    }

    private func selectHighlighted() {
        let items = combinedItems
        guard !items.isEmpty else { return }
        let idx = min(max(0, selectedIndex), items.count - 1)
        workspace.switchProject(to: items[idx])
    }
}

// MARK: - 2. Zed Git Worktree Switcher

struct ZedWorktreeSwitcherView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var hoveredIndex: Int? = nil
    @State private var keyboardScrollNonce: Int = 0

    private var filteredWorktrees: [GitWorktreeItem] {
        workspace.gitWorktrees.filter { item in
            switcherFuzzyMatches(query: query, candidate: item.name)
                || switcherFuzzyMatches(query: query, candidate: item.branch)
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            SwitcherSearchInput(
                placeholder: L10n("switcher.worktree.searchPlaceholder"),
                query: $query
            ) {
                handleSubmit()
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))

            if !workspace.isGitRepository {
                VStack(spacing: 10) {
                    Text(L10n("git.notARepo.detail"))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

                    Button {
                        workspace.initializeGitRepository()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 14))
                            Text(L10n("git.init.buttonFull"))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.pillText))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: ZedTheme.pillBackground))
                        )
                    }
                    .buttonStyle(.plain)
                    .cursor(.pointingHand)
                }
                .padding(18)
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            SwitcherSectionHeader(title: L10n("switcher.worktree.section"))

                            ForEach(Array(filteredWorktrees.enumerated()), id: \.element.id) { idx, wt in
                                worktreeRow(wt, index: idx)
                            }

                            if !trimmedQuery.isEmpty {
                                Button {
                                    workspace.createAndSwitchWorktree(named: trimmedQuery)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "plus.square.on.square")
                                            .font(.system(size: 14))
                                            .foregroundColor(Color(nsColor: ZedTheme.string))
                                        Text(L10n("switcher.worktree.createFormat", trimmedQuery))
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color(nsColor: ZedTheme.hoverBackground).opacity(0.6))
                                            .padding(.horizontal, 4)
                                    )
                                }
                                .buttonStyle(.plain)
                                .cursor(.pointingHand)
                                .padding(.top, 4)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 300)
                    .onChange(of: keyboardScrollNonce) { _, _ in
                        proxy.scrollTo(selectedIndex)
                    }
                }

                Divider().overlay(Color(nsColor: ZedTheme.border))

                Button {
                    workspace.dismissOverlay()
                    workspace.openFolderPanel()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 14))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        Text(L10n("switcher.worktree.openFolder"))
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            hoveredIndex = nil
            keyboardScrollNonce &+= 1
        }
        .modifier(
            SwitcherKeyboardHandler(
                itemCount: filteredWorktrees.count,
                selectedIndex: $selectedIndex,
                keyboardScrollNonce: $keyboardScrollNonce,
                hostWindow: { workspace.hostWindow },
                onDismiss: { workspace.dismissOverlay() }
            )
        )
    }

    private func worktreeRow(_ wt: GitWorktreeItem, index: Int) -> some View {
        let isSelected = index == selectedIndex
        let isHovered = index == hoveredIndex
        return Button {
            workspace.switchWorktree(to: wt)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.right.and.arrow.down.left")
                    .font(.system(size: 13))
                    .foregroundColor(Color(nsColor: wt.isCurrent ? ZedTheme.function : ZedTheme.secondaryText))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(wt.name)
                            .font(.system(size: 13, weight: wt.isCurrent ? .semibold : .regular))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        if !wt.branch.isEmpty {
                            Text(wt.branch)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.pillText))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color(nsColor: ZedTheme.pillBackground))
                                )
                        }
                    }

                    Text(switcherAbbreviatedPath(wt.url))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if wt.isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                } else if !wt.commitShort.isEmpty {
                    Text(wt.commitShort)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isSelected
                            ? Color(nsColor: ZedTheme.selectionBackground)
                            : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                    )
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
        .id(index)
        .onHover { hovering in
            if hovering {
                hoveredIndex = index
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
    }

    private func handleSubmit() {
        let items = filteredWorktrees
        if !items.isEmpty {
            let idx = min(max(0, selectedIndex), items.count - 1)
            workspace.switchWorktree(to: items[idx])
        } else if !trimmedQuery.isEmpty {
            workspace.createAndSwitchWorktree(named: trimmedQuery)
        }
    }
}

// MARK: - 3. Zed Git Branch Switcher

struct ZedBranchSwitcherView: View {
    private enum BranchInlineMode: Equatable {
        case create(startPoint: String)
        case rename(branch: GitBranchItem)
    }

    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var hoveredIndex: Int? = nil
    @State private var keyboardScrollNonce: Int = 0
    @State private var inlineMode: BranchInlineMode? = nil
    @State private var inlineDraft: String = ""
    @State private var inlineSessionID = UUID()

    private var localBranches: [GitBranchItem] {
        workspace.gitBranches.filter { !$0.isRemote && switcherFuzzyMatches(query: query, candidate: $0.name) }
    }

    private var remoteBranches: [GitBranchItem] {
        workspace.gitBranches.filter { $0.isRemote && switcherFuzzyMatches(query: query, candidate: $0.name) }
    }

    private var combinedBranches: [GitBranchItem] {
        localBranches + remoteBranches
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCreateBranch: Bool {
        !trimmedQuery.isEmpty && !workspace.gitBranches.contains(where: { !$0.isRemote && $0.name == trimmedQuery })
    }

    var body: some View {
        VStack(spacing: 0) {
            SwitcherSearchInput(
                placeholder: L10n("switcher.branch.searchPlaceholder"),
                query: $query
            ) {
                handleSubmit()
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))

            if let mode = inlineMode {
                branchInlineInputBar(mode: mode)
                Divider().overlay(Color(nsColor: ZedTheme.border))
            }

            if !workspace.isGitRepository {
                VStack(spacing: 10) {
                    Text(L10n("git.notARepo.detail"))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

                    Button {
                        workspace.initializeGitRepository()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 14))
                            Text(L10n("git.init.buttonFull"))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.pillText))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: ZedTheme.pillBackground))
                        )
                    }
                    .buttonStyle(.plain)
                    .cursor(.pointingHand)
                }
                .padding(18)
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if !localBranches.isEmpty {
                                SwitcherSectionHeader(title: L10n("switcher.branch.local"))
                                ForEach(Array(localBranches.enumerated()), id: \.element.id) { idx, branch in
                                    branchRow(branch, index: idx)
                                }
                            }

                            if !remoteBranches.isEmpty {
                                if !localBranches.isEmpty {
                                    Divider()
                                        .overlay(Color(nsColor: ZedTheme.border).opacity(0.65))
                                        .padding(.vertical, 4)
                                }
                                SwitcherSectionHeader(title: L10n("switcher.branch.remote"))
                                ForEach(Array(remoteBranches.enumerated()), id: \.element.id) { offset, branch in
                                    branchRow(branch, index: localBranches.count + offset)
                                }
                            }

                            if combinedBranches.isEmpty && !canCreateBranch {
                                Text(L10n("switcher.branch.empty"))
                                    .font(.system(size: 12))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 14)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: keyboardScrollNonce) { _, _ in
                        proxy.scrollTo(selectedIndex)
                    }
                }

                if canCreateBranch {
                    Divider().overlay(Color(nsColor: ZedTheme.border))
                    Button {
                        workspace.switchGitBranch(to: trimmedQuery, createNew: true)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(Color(nsColor: ZedTheme.string))
                            Text(L10n("switcher.branch.createFormat", trimmedQuery))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .cursor(.pointingHand)
                }
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            hoveredIndex = nil
            keyboardScrollNonce &+= 1
        }
        .modifier(
            SwitcherKeyboardHandler(
                itemCount: combinedBranches.count,
                selectedIndex: $selectedIndex,
                keyboardScrollNonce: $keyboardScrollNonce,
                hostWindow: { workspace.hostWindow },
                onDismiss: {
                    if inlineMode != nil {
                        inlineMode = nil
                    } else {
                        workspace.dismissOverlay()
                    }
                }
            )
        )
    }

    private func branchInlineInputBar(mode: BranchInlineMode) -> some View {
        let title: String
        let isRename: Bool
        switch mode {
        case .create(let startPoint):
            title = L10n("git.branch.createFromFormat", startPoint)
            isRename = false
        case .rename(let branch):
            title = L10n("git.branch.renameTitleFormat", branch.name)
            isRename = true
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .lineLimit(1)

            HStack(spacing: 6) {
                InlineEditableTextField(
                    sessionID: inlineSessionID,
                    text: $inlineDraft,
                    placeholder: "feature/my-branch",
                    font: themeManager.uiNSFont(size: 12.5),
                    textColor: ZedTheme.primaryText,
                    selectAllOnFocus: isRename,
                    onSubmit: {
                        submitInlineBranch(checkout: true)
                    },
                    onCancel: {
                        inlineMode = nil
                    },
                    onBlur: {}
                )
                .frame(height: 20)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: ZedTheme.background))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: ZedTheme.cursor), lineWidth: 1)
                )

                if case .create = mode {
                    Button {
                        _ = submitInlineBranch(checkout: true)
                    } label: {
                        Text(L10n("git.branch.createAndCheckout"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.pillText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        _ = submitInlineBranch(checkout: false)
                    } label: {
                        Text(L10n("git.branch.createOnly"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.hoverBackground)))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        _ = submitInlineBranch(checkout: true)
                    } label: {
                        Text(L10n("explorer.context.rename"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.pillText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.pillBackground)))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    inlineMode = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: ZedTheme.activeLineBackground).opacity(0.6))
    }

    private func submitInlineBranch(checkout: Bool) -> Bool {
        guard let mode = inlineMode else { return true }
        let name = inlineDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            inlineMode = nil
            return true
        }
        switch mode {
        case .create(let startPoint):
            workspace.createGitBranch(named: name, startPoint: startPoint, checkout: checkout)
        case .rename(let branch):
            workspace.renameGitBranch(oldName: branch.name, newName: name)
        }
        inlineMode = nil
        return true
    }

    private func branchRow(_ branch: GitBranchItem, index: Int) -> some View {
        let isSelected = index == selectedIndex
        let isHovered = index == hoveredIndex
        return Button {
            workspace.switchGitBranch(to: branch.name, createNew: false, isRemote: branch.isRemote)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: branch.isRemote ? "cloud" : "arrow.triangle.branch")
                    .font(.system(size: 13))
                    .foregroundColor(Color(nsColor: branch.isCurrent ? ZedTheme.function : ZedTheme.secondaryText))

                Text(branch.name)
                    .font(.system(size: 13, weight: branch.isCurrent ? .semibold : .regular))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)

                if !branch.upstream.isEmpty {
                    Text("→ \(branch.upstream)")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .lineLimit(1)
                }

                if branch.ahead > 0 || branch.behind > 0 {
                    Text("\(branch.ahead > 0 ? "↑\(branch.ahead)" : "")\(branch.ahead > 0 && branch.behind > 0 ? " " : "")\(branch.behind > 0 ? "↓\(branch.behind)" : "")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }

                if branch.isCheckedOutElsewhere {
                    Text(L10n("switcher.branch.worktreeBadge"))
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color(nsColor: ZedTheme.hoverBackground))
                        )
                }

                Spacer()

                if !branch.commitShort.isEmpty {
                    Text(branch.commitShort)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }

                if branch.isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isSelected
                            ? Color(nsColor: ZedTheme.selectionBackground)
                            : (isHovered ? Color(nsColor: ZedTheme.hoverBackground) : Color.clear)
                    )
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
        .id(index)
        .onHover { hovering in
            if hovering {
                hoveredIndex = index
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
        .contextMenu {
            if branch.isRemote {
                Button(L10n("git.branch.createTracking")) {
                    workspace.switchGitBranch(to: branch.name, createNew: false, isRemote: true)
                }
            } else {
                Button(L10n("git.branch.createFromHere")) {
                    DispatchQueue.main.async {
                        inlineDraft = ""
                        inlineSessionID = UUID()
                        inlineMode = .create(startPoint: branch.name)
                    }
                }
                Button(L10n("git.branch.rename")) {
                    DispatchQueue.main.async {
                        inlineDraft = branch.name
                        inlineSessionID = UUID()
                        inlineMode = .rename(branch: branch)
                    }
                }
                if !branch.isCurrent && !branch.isCheckedOutElsewhere {
                    Divider()
                    Button(L10n("git.branch.delete"), role: .destructive) {
                        workspace.deleteGitBranch(branch, force: false)
                    }
                }
            }
        }
    }

    private func handleSubmit() {
        let items = combinedBranches
        if !items.isEmpty {
            let idx = min(max(0, selectedIndex), items.count - 1)
            let branch = items[idx]
            workspace.switchGitBranch(to: branch.name, createNew: false, isRemote: branch.isRemote)
        } else if canCreateBranch {
            workspace.switchGitBranch(to: trimmedQuery, createNew: true)
        }
    }
}
