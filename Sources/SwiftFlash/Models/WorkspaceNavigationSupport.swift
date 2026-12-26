import AppKit
import Foundation

// MARK: - Breadcrumb Path & Directory Model

struct BreadcrumbPathSegment: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let url: URL
    let isDirectory: Bool
    /// Canonical path of the immediate next child along the active file's path, if this segment is a directory.
    let currentChildCanonicalPath: String?
}

struct BreadcrumbPathModel: Equatable, Sendable {
    let directories: [BreadcrumbPathSegment]
    let file: BreadcrumbPathSegment

    /// Builds interactive path segments for a real file tab. Returns `nil` for virtual tabs or untitled buffers without a file URL.
    static func build(for tab: EditorTab, workspaceRoot: URL, hasWorkspaceOpen: Bool) -> BreadcrumbPathModel? {
        guard tab.virtualKey == nil, let rawURL = tab.url else { return nil }
        let fileURL = rawURL.standardized
        let rootURL = workspaceRoot.standardized
        let fileResolved = fileURL.resolvingSymlinksInPath().standardized
        let rootResolved = rootURL.resolvingSymlinksInPath().standardized

        let baseURL: URL
        let relativeComponents: [String]

        if hasWorkspaceOpen, fileURL.path.hasPrefix(rootURL.path + "/") {
            baseURL = rootURL
            let rel = String(fileURL.path.dropFirst(rootURL.path.count + 1))
            relativeComponents = rel.split(separator: "/").map(String.init)
        } else if hasWorkspaceOpen, fileResolved.path.hasPrefix(rootResolved.path + "/") {
            baseURL = rootResolved
            let rel = String(fileResolved.path.dropFirst(rootResolved.path.count + 1))
            relativeComponents = rel.split(separator: "/").map(String.init)
        } else {
            baseURL = URL(fileURLWithPath: "/", isDirectory: true)
            relativeComponents = fileURL.path.split(separator: "/").map(String.init)
        }

        guard let fileName = relativeComponents.last, !fileName.isEmpty else {
            return nil
        }

        var dirSegments: [BreadcrumbPathSegment] = []
        var cursorURL = baseURL
        let dirNames = Array(relativeComponents.dropLast())
        for (idx, name) in dirNames.enumerated() {
            cursorURL = cursorURL.appendingPathComponent(name, isDirectory: true).standardized
            let nextComponent = idx + 1 < dirNames.count ? dirNames[idx + 1] : fileName
            let nextIsDir = idx + 1 < dirNames.count
            let nextURL = cursorURL.appendingPathComponent(nextComponent, isDirectory: nextIsDir).standardized
            dirSegments.append(BreadcrumbPathSegment(
                id: cursorURL.path,
                name: name,
                url: cursorURL,
                isDirectory: true,
                currentChildCanonicalPath: nextURL.resolvingSymlinksInPath().standardized.path
            ))
        }

        let fileSegment = BreadcrumbPathSegment(
            id: fileURL.path,
            name: fileName,
            url: fileURL,
            isDirectory: false,
            currentChildCanonicalPath: nil
        )
        return BreadcrumbPathModel(directories: dirSegments, file: fileSegment)
    }
}

struct BreadcrumbDirectoryEntry: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let url: URL
    let canonicalPath: String
    let isDirectory: Bool
    let language: CodeLanguage
    let isCurrentPath: Bool

    static func listChildren(
        of directoryURL: URL,
        workspaceRoot: URL,
        filter: ExplorerFilter,
        activeFileURL: URL?
    ) -> [BreadcrumbDirectoryEntry] {
        let dirStd = directoryURL.standardized
        let rootStd = workspaceRoot.standardized
        let prefix: String
        if dirStd.path == rootStd.path {
            prefix = ""
        } else if dirStd.path.hasPrefix(rootStd.path + "/") {
            prefix = String(dirStd.path.dropFirst(rootStd.path.count + 1)) + "/"
        } else {
            prefix = ""
        }

        let activeCanonical = activeFileURL?.resolvingSymlinksInPath().standardized.path
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dirStd,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        var entries: [BreadcrumbDirectoryEntry] = []
        entries.reserveCapacity(urls.count)
        for childURL in urls {
            let std = childURL.standardized
            let name = std.lastPathComponent
            if !filter.allows(prefix + name) { continue }
            let values = try? std.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDir = values?.isDirectory == true && values?.isSymbolicLink != true
            let canonical = std.resolvingSymlinksInPath().standardized.path
            let isCurrent: Bool
            if let activeCanonical {
                isCurrent = (canonical == activeCanonical) || (isDir && activeCanonical.hasPrefix(canonical + "/"))
            } else {
                isCurrent = false
            }
            entries.append(BreadcrumbDirectoryEntry(
                id: std.path,
                name: name,
                url: std,
                canonicalPath: canonical,
                isDirectory: isDir,
                language: isDir ? .plainText : CodeLanguage.detect(from: std),
                isCurrentPath: isCurrent
            ))
        }

        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return entries
    }
}

struct BreadcrumbLayoutResult: Equatable, Sendable {
    let collapsedDirectories: [BreadcrumbPathSegment]
    let visibleDirectories: [BreadcrumbPathSegment]
    let file: BreadcrumbPathSegment

    var hasCollapsedDirectories: Bool { !collapsedDirectories.isEmpty }
}

enum BreadcrumbLayoutCalculator {
    /// Computes which directory segments fit in `availableWidth`, prioritizing:
    /// 1. Filename
    /// 2. Nearest parent directory (if any)
    /// 3. Additional ancestor directories from nearest to furthest, collapsing the remainder into the ellipsis menu.
    static func resolve(
        model: BreadcrumbPathModel,
        availableWidth: CGFloat,
        measureText: (String) -> CGFloat,
        segmentHorizontalPadding: CGFloat = 10,
        chevronWidth: CGFloat = 14,
        ellipsisWidth: CGFloat = 24
    ) -> BreadcrumbLayoutResult {
        let dirs = model.directories
        guard !dirs.isEmpty else {
            return BreadcrumbLayoutResult(collapsedDirectories: [], visibleDirectories: [], file: model.file)
        }

        func segWidth(_ name: String) -> CGFloat {
            ceil(measureText(name)) + segmentHorizontalPadding
        }

        let fileW = segWidth(model.file.name)
        let dirWidths = dirs.map { segWidth($0.name) }

        // Check if all directories + file fit without ellipsis.
        let fullWidth = fileW + dirWidths.reduce(0, +) + CGFloat(dirs.count) * chevronWidth
        if fullWidth <= availableWidth {
            return BreadcrumbLayoutResult(collapsedDirectories: [], visibleDirectories: dirs, file: model.file)
        }

        // Only 1 directory: it IS the nearest parent directory, always prioritize keeping it visible.
        if dirs.count == 1 {
            return BreadcrumbLayoutResult(collapsedDirectories: [], visibleDirectories: dirs, file: model.file)
        }

        // Always keep filename + nearest parent directory; include as many older ancestors as fit alongside the ellipsis button.
        let lastDirIndex = dirs.count - 1
        var usedWidth = fileW + chevronWidth + dirWidths[lastDirIndex]
        var firstVisibleIndex = lastDirIndex

        // Try adding preceding directories from right to left while reserving room for ellipsis if older dirs remain.
        var candidate = lastDirIndex - 1
        while candidate >= 0 {
            let needsEllipsis = candidate > 0
            let extraWidth = dirWidths[candidate] + chevronWidth
            let ellipsisReserve = needsEllipsis ? (ellipsisWidth + chevronWidth) : 0
            if usedWidth + extraWidth + ellipsisReserve <= availableWidth {
                usedWidth += extraWidth
                firstVisibleIndex = candidate
                candidate -= 1
            } else {
                break
            }
        }

        return BreadcrumbLayoutResult(
            collapsedDirectories: Array(dirs[..<firstVisibleIndex]),
            visibleDirectories: Array(dirs[firstVisibleIndex...]),
            file: model.file
        )
    }
}

// MARK: - Outline Auto-Scroll Policy

struct OutlineAutoScrollPolicy: Equatable, Sendable {
    var suppressDurationSeconds: TimeInterval = 4.0
    private(set) var lastManualScrollTime: TimeInterval?
    var isPointerHovering: Bool = false

    mutating func recordManualScroll(at timestamp: TimeInterval) {
        lastManualScrollTime = timestamp
    }

    mutating func resetForDocumentChange() {
        lastManualScrollTime = nil
    }

    func shouldAutoScroll(at timestamp: TimeInterval) -> Bool {
        if isPointerHovering { return false }
        if let last = lastManualScrollTime, timestamp - last < suppressDurationSeconds {
            return false
        }
        return true
    }
}

// MARK: - Flattened File Tree Model (Compact Folders, Guides & Sticky Parents)

@MainActor
struct FileTreeStickyAncestor: Identifiable {
    let id: String
    let rowID: String
    let segments: [FileItem]
    let depth: Int
    let isIgnored: Bool

    var primaryItem: FileItem { segments.last! }
}

@MainActor
struct FileTreeDisplayRow: Identifiable {
    enum Kind {
        case item(
            segments: [FileItem],
            isIgnored: Bool,
            parentMatchedColorTag: Bool,
            itemMatchesFilterColor: Bool
        )
        case inlineCreate(edit: ExplorerInlineEdit)
    }

    let id: String
    let depth: Int
    let kind: Kind
    /// Ancestor directory rows above this row, ordered from outermost (depth 0) to immediate parent.
    let ancestors: [FileTreeStickyAncestor]

    var segments: [FileItem] {
        if case .item(let segments, _, _, _) = kind { return segments }
        return []
    }

    /// Primary (leaf/tail) item represented by this row; for compacted directories `[a, b, c]`, this is `c`.
    var primaryItem: FileItem? {
        segments.last
    }

    /// Head (outermost) item of a compacted chain; for `[a, b, c]`, this is `a`.
    var headItem: FileItem? {
        segments.first
    }

    var isCompactedDirectory: Bool {
        segments.count > 1
    }

    var isDirectory: Bool {
        primaryItem?.isDirectory == true
    }

    var isExpanded: Bool {
        primaryItem?.isExpanded == true
    }

    var isIgnored: Bool {
        if case .item(_, let ignored, _, _) = kind { return ignored }
        return false
    }

    func segment(matchingPath standardizedPath: String) -> FileItem? {
        segments.first { $0.url.standardized.path == standardizedPath }
    }
}

@MainActor
enum FileTreeLayoutBuilder {
    static let maxCompactChainDepth = 32

    static func buildRows(
        rootItems: [FileItem],
        rootURL: URL,
        compactFolders: Bool,
        inlineEdit: ExplorerInlineEdit?,
        pendingPermanentDelete: ExplorerPendingPermanentDelete?,
        gitIgnoredPaths: Set<String>,
        fileTags: ProjectFileTags,
        fileTagFilter: FileTagFilter,
        visibleColorTagPaths: Set<String>?,
        relativePathResolver: (URL) -> String?
    ) -> [FileTreeDisplayRow] {
        var rows: [FileTreeDisplayRow] = []
        rows.reserveCapacity(max(32, rootItems.count * 2))

        // Build set of paths that must NOT be collapsed into a compacted chain because an inline edit
        // or anchored permanent delete needs that exact directory row expanded on its own line.
        let uncompactPaths = buildUncompactPaths(
            inlineEdit: inlineEdit,
            pendingPermanentDelete: pendingPermanentDelete,
            rootURL: rootURL
        )

        if let edit = inlineEdit,
           edit.renameTargetPath == nil,
           edit.parentDirectoryPath == rootURL.standardized.path {
            rows.append(FileTreeDisplayRow(
                id: "inline-edit-\(edit.id.uuidString)",
                depth: 0,
                kind: .inlineCreate(edit: edit),
                ancestors: []
            ))
        }

        func isVisible(_ item: FileItem, parentMatchedColor: Bool) -> Bool {
            switch fileTagFilter {
            case .all:
                return true
            case .color:
                guard let rel = relativePathResolver(item.url) else { return false }
                return parentMatchedColor || (visibleColorTagPaths?.contains(rel) == true)
            case .untagged:
                guard let rel = relativePathResolver(item.url) else { return true }
                return fileTags.tags[rel] == nil
            }
        }

        func matchesColor(_ item: FileItem, parentMatchedColor: Bool) -> Bool {
            if parentMatchedColor { return true }
            guard case .color(let filterColor) = fileTagFilter,
                  let rel = relativePathResolver(item.url) else {
                return false
            }
            return fileTags.tags[rel] == filterColor
        }

        func canCompactStep(from parent: FileItem, into child: FileItem) -> Bool {
            guard compactFolders, parent.isDirectory, parent.isExpanded, child.isDirectory else {
                return false
            }
            if uncompactPaths.contains(parent.url.standardized.path)
                || uncompactPaths.contains(parent.canonicalPath)
                || uncompactPaths.contains(child.url.standardized.path)
                || uncompactPaths.contains(child.canonicalPath) {
                return false
            }
            return true
        }

        func appendSubtree(
            items: [FileItem],
            depth: Int,
            parentIgnored: Bool,
            parentMatchedColor: Bool,
            ancestors: [FileTreeStickyAncestor]
        ) {
            for item in items {
                guard isVisible(item, parentMatchedColor: parentMatchedColor) else { continue }

                var chain: [FileItem] = [item]
                var chainIgnored = parentIgnored || gitIgnoredPaths.contains(item.url.standardized.path)
                var chainMatchedColor = matchesColor(item, parentMatchedColor: parentMatchedColor)
                var current = item

                // Compact consecutive single-visible-directory chains strictly using already-expanded nodes
                // (never scanning collapsed subtrees).
                while compactFolders,
                      current.isDirectory,
                      current.isExpanded,
                      chain.count < maxCompactChainDepth,
                      let loadedChildren = current.children {
                    let visibleChildren = loadedChildren.filter { isVisible($0, parentMatchedColor: chainMatchedColor) }
                    guard visibleChildren.count == 1,
                          let onlyChild = visibleChildren.first,
                          canCompactStep(from: current, into: onlyChild) else {
                        break
                    }
                    chain.append(onlyChild)
                    chainIgnored = chainIgnored || gitIgnoredPaths.contains(onlyChild.url.standardized.path)
                    chainMatchedColor = matchesColor(onlyChild, parentMatchedColor: chainMatchedColor)
                    current = onlyChild
                }

                let rowID = current.id
                rows.append(FileTreeDisplayRow(
                    id: rowID,
                    depth: depth,
                    kind: .item(
                        segments: chain,
                        isIgnored: chainIgnored,
                        parentMatchedColorTag: parentMatchedColor,
                        itemMatchesFilterColor: chainMatchedColor
                    ),
                    ancestors: ancestors
                ))

                if current.isDirectory && current.isExpanded {
                    let nextAncestors = ancestors + [
                        FileTreeStickyAncestor(
                            id: current.id,
                            rowID: rowID,
                            segments: chain,
                            depth: depth,
                            isIgnored: chainIgnored
                        )
                    ]

                    if let edit = inlineEdit,
                       edit.renameTargetPath == nil,
                       edit.parentDirectoryPath == current.url.standardized.path {
                        rows.append(FileTreeDisplayRow(
                            id: "inline-edit-\(edit.id.uuidString)",
                            depth: depth + 1,
                            kind: .inlineCreate(edit: edit),
                            ancestors: nextAncestors
                        ))
                    }

                    if let children = current.children {
                        appendSubtree(
                            items: children,
                            depth: depth + 1,
                            parentIgnored: chainIgnored,
                            parentMatchedColor: chainMatchedColor,
                            ancestors: nextAncestors
                        )
                    }
                }
            }
        }

        appendSubtree(
            items: rootItems,
            depth: 0,
            parentIgnored: false,
            parentMatchedColor: false,
            ancestors: []
        )

        return rows
    }

    /// Collects paths that must remain un-compacted so inline rename/create or permanent-delete confirmation
    /// renders on its exact directory row.
    private static func buildUncompactPaths(
        inlineEdit: ExplorerInlineEdit?,
        pendingPermanentDelete: ExplorerPendingPermanentDelete?,
        rootURL: URL
    ) -> Set<String> {
        var result = Set<String>()
        let rootPath = rootURL.standardized.path
        let resolvedRootPath = rootURL.resolvingSymlinksInPath().standardized.path

        func insertChain(from start: URL, stopAt basePath: String) {
            var current = start.standardized
            while current.path.count > basePath.count && current.path.hasPrefix(basePath + "/") {
                result.insert(current.path)
                let parent = current.deletingLastPathComponent().standardized
                if parent.path == current.path { break }
                current = parent
            }
        }

        func insertWithAncestors(_ url: URL) {
            insertChain(from: url.standardized, stopAt: rootPath)
            insertChain(from: url.resolvingSymlinksInPath().standardized, stopAt: resolvedRootPath)
        }

        if let edit = inlineEdit {
            switch edit.kind {
            case .rename(let targetURL, _):
                insertWithAncestors(targetURL)
            case .newFile(let dir), .newFolder(let dir):
                insertWithAncestors(dir)
            }
        }
        if let pending = pendingPermanentDelete {
            insertWithAncestors(pending.anchorURL)
        }
        return result
    }
}

enum FileTreeStickyHeaderCalculator {
    /// Returns up to `maxLayers` (default 2) ancestor directories that have scrolled above the top of the viewport.
    /// Ensures sticky rows never overlap the next unrelated sibling section below.
    @MainActor
    static func stickyAncestors(
        rows: [FileTreeDisplayRow],
        scrollOffsetY: CGFloat,
        estimatedRowHeight: CGFloat,
        topPadding: CGFloat = 4,
        maxLayers: Int = 2
    ) -> [FileTreeStickyAncestor] {
        guard maxLayers > 0, !rows.isEmpty, estimatedRowHeight > 0, scrollOffsetY > topPadding + 1 else {
            return []
        }

        func rowIndex(atContentY y: CGFloat) -> Int {
            let effective = max(0, y - topPadding)
            return min(rows.count - 1, max(0, Int(floor(effective / estimatedRowHeight))))
        }

        var rowIndexByID: [String: Int] = [:]
        rowIndexByID.reserveCapacity(rows.count)
        for (idx, row) in rows.enumerated() {
            rowIndexByID[row.id] = idx
        }

        // Try from maxLayers down to 1 so sticky rows gracefully yield as a new top-level sibling approaches.
        for candidateLayers in stride(from: maxLayers, through: 1, by: -1) {
            let probeY = scrollOffsetY + CGFloat(candidateLayers) * estimatedRowHeight
            let probeIdx = rowIndex(atContentY: probeY)
            let probeRow = rows[probeIdx]

            var ancestors = probeRow.ancestors
            if probeRow.isDirectory,
               probeRow.isExpanded,
               probeIdx + 1 < rows.count,
               rows[probeIdx + 1].depth > probeRow.depth {
                let probeTop = topPadding + CGFloat(probeIdx) * estimatedRowHeight
                if probeTop < scrollOffsetY + CGFloat(candidateLayers - 1) * estimatedRowHeight {
                    let selfAncestor = FileTreeStickyAncestor(
                        id: probeRow.id,
                        rowID: probeRow.id,
                        segments: probeRow.segments,
                        depth: probeRow.depth,
                        isIgnored: probeRow.isIgnored
                    )
                    if ancestors.last?.id != selfAncestor.id {
                        ancestors.append(selfAncestor)
                    }
                }
            }

            guard ancestors.count >= candidateLayers else { continue }
            let tail = Array(ancestors.suffix(candidateLayers))
            // Verify each sticky layer's original row has actually scrolled up to or past its sticky slot.
            var allScrolledOut = true
            for (slot, ancestor) in tail.enumerated() {
                guard let idx = rowIndexByID[ancestor.rowID] else {
                    allScrolledOut = false
                    break
                }
                let rowTopY = topPadding + CGFloat(idx) * estimatedRowHeight
                let slotTopY = scrollOffsetY + CGFloat(slot) * estimatedRowHeight
                if rowTopY >= slotTopY - 1 {
                    allScrolledOut = false
                    break
                }
            }
            if allScrolledOut {
                return tail
            }
        }

        // Fallback when a single expanded parent is scrolled out and probeY already passed the last row of a short list.
        let topIdx = rowIndex(atContentY: scrollOffsetY)
        let topRow = rows[topIdx]
        let scrolledOut = topRow.ancestors.filter { ancestor in
            guard let idx = rowIndexByID[ancestor.rowID] else { return false }
            return topPadding + CGFloat(idx) * estimatedRowHeight < scrollOffsetY - 1
        }
        if !scrolledOut.isEmpty {
            return Array(scrolledOut.suffix(maxLayers))
        }
        return []
    }
}
