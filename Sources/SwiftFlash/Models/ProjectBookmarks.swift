import CryptoKit
import Foundation

// MARK: - Per-Project Line Bookmarks (Zero Source Code Stored)

struct ProjectBookmark: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String { "\(relativePath):\(line)" }
    var relativePath: String
    var line: Int // 1-based
    var updatedAt: TimeInterval

    init(relativePath: String, line: Int, updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.relativePath = relativePath
        self.line = max(1, line)
        self.updatedAt = updatedAt
    }

    /// Counts line breaks (`\r\n`, `\n`, `\r`) inside a UTF-16 slice of `text`.
    static func countLineBreaks(in nsText: NSString, range: NSRange) -> Int {
        let safeLoc = max(0, min(range.location, nsText.length))
        let safeLen = max(0, min(range.length, nsText.length - safeLoc))
        let end = safeLoc + safeLen
        var count = 0
        var i = safeLoc
        while i < end {
            let ch = nsText.character(at: i)
            if ch == 0x000D {
                count += 1
                if i + 1 < end && nsText.character(at: i + 1) == 0x000A {
                    i += 2
                    continue
                }
            } else if ch == 0x000A {
                count += 1
            }
            i += 1
        }
        return count
    }

    /// Computes 1-based `(line, column)` at a UTF-16 offset in `nsText`.
    static func lineAndColumn(in nsText: NSString, atUTF16Offset offset: Int) -> (line: Int, column: Int) {
        let clamped = max(0, min(offset, nsText.length))
        var line = 1
        var lastLineStart = 0
        var i = 0
        while i < clamped {
            let ch = nsText.character(at: i)
            if ch == 0x000D {
                line += 1
                if i + 1 < clamped && nsText.character(at: i + 1) == 0x000A {
                    i += 2
                } else {
                    i += 1
                }
                lastLineStart = i
                continue
            } else if ch == 0x000A {
                line += 1
                i += 1
                lastLineStart = i
                continue
            }
            i += 1
        }
        return (line, clamped - lastLineStart + 1)
    }

    /// Shifts a 1-based bookmark line after a text replacement starting at `(editStartLine, editStartColumn)`.
    static func shiftedLine(
        _ line: Int,
        editStartLine: Int,
        editStartColumn: Int,
        oldNewlineCount: Int,
        newNewlineCount: Int
    ) -> Int {
        let lineDelta = newNewlineCount - oldNewlineCount
        guard lineDelta != 0 else { return line }
        let editEndLine = editStartLine + oldNewlineCount

        if line < editStartLine {
            return line
        }
        if line == editStartLine {
            // Inserting newline(s) at column 1 of a bookmarked line pushes that line downward.
            if editStartColumn == 1 && oldNewlineCount == 0 && newNewlineCount > 0 {
                return line + newNewlineCount
            }
            return line
        }
        if line > editEndLine {
            return max(1, line + lineDelta)
        }
        // Bookmark was inside a replaced/deleted multi-line span; anchor it to the edit start line.
        return max(1, editStartLine)
    }
}

struct ProjectBookmarksStoreData: Codable, Equatable, Sendable {
    var version: Int = 1
    var bookmarks: [ProjectBookmark] = []
}

struct ResolvedBookmarkItem: Identifiable, Equatable, Sendable {
    let bookmark: ProjectBookmark
    let url: URL
    let existsOnDisk: Bool
    let totalLines: Int?

    var id: String { bookmark.id }

    var isValid: Bool {
        guard existsOnDisk else { return false }
        if let totalLines {
            return bookmark.line >= 1 && bookmark.line <= max(1, totalLines)
        }
        return true
    }

    var isOutOfRange: Bool {
        guard existsOnDisk, let totalLines else { return false }
        return bookmark.line > max(1, totalLines)
    }

    var fileName: String {
        url.lastPathComponent
    }
}

enum ProjectBookmarksLoader {
    static let maxFileSizeBytes = 2 * 1024 * 1024

    static var defaultStorageDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("dev.swiftflash.ide", isDirectory: true)
            .appendingPathComponent("Bookmarks", isDirectory: true)
            .standardized
    }

    static func fileURL(for workspaceRoot: URL, in storageDirectory: URL = defaultStorageDirectory) -> URL {
        storageDirectory
            .appendingPathComponent("\(ProjectFileTagsLoader.projectKey(for: workspaceRoot)).json")
            .standardized
    }

    static func canonicalized(_ bookmarks: [ProjectBookmark]) -> [ProjectBookmark] {
        var byKey: [String: ProjectBookmark] = [:]
        byKey.reserveCapacity(bookmarks.count)
        for item in bookmarks {
            guard let normalized = ProjectFileTagsLoader.normalizeRelativePath(item.relativePath),
                  item.line >= 1 else {
                continue
            }
            let cleaned = ProjectBookmark(relativePath: normalized, line: item.line, updatedAt: item.updatedAt)
            if let existing = byKey[cleaned.id] {
                if cleaned.updatedAt > existing.updatedAt {
                    byKey[cleaned.id] = cleaned
                }
            } else {
                byKey[cleaned.id] = cleaned
            }
        }
        return byKey.values.sorted { lhs, rhs in
            if lhs.relativePath != rhs.relativePath {
                return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
            }
            return lhs.line < rhs.line
        }
    }

    static func load(from url: URL) -> [ProjectBookmark] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return [] }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isSymbolicLink != true,
              values?.isRegularFile == true,
              (values?.fileSize ?? 0) <= maxFileSizeBytes,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ProjectBookmarksStoreData.self, from: data) else {
            return []
        }
        return canonicalized(decoded.bookmarks)
    }

    @discardableResult
    static func save(_ bookmarks: [ProjectBookmark], to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = ProjectBookmarksStoreData(version: 1, bookmarks: canonicalized(bookmarks))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

struct ProjectBookmarksCache {
    var storageDirectory: URL

    init(storageDirectory: URL = ProjectBookmarksLoader.defaultStorageDirectory) {
        self.storageDirectory = storageDirectory
    }

    func storageURL(for workspaceRoot: URL) -> URL {
        ProjectBookmarksLoader.fileURL(for: workspaceRoot, in: storageDirectory)
    }

    func load(for workspaceRoot: URL) -> [ProjectBookmark] {
        ProjectBookmarksLoader.load(from: storageURL(for: workspaceRoot))
    }

    @discardableResult
    func save(_ bookmarks: [ProjectBookmark], for workspaceRoot: URL) -> Bool {
        ProjectBookmarksLoader.save(bookmarks, to: storageURL(for: workspaceRoot))
    }
}

// MARK: - WorkspaceState Bookmark Operations

extension WorkspaceState {
    func reloadBookmarks() {
        guard hasWorkspaceOpen else {
            projectBookmarks = []
            onBookmarksUpdated?()
            return
        }
        projectBookmarks = bookmarksCache.load(for: rootURL)
        onBookmarksUpdated?()
    }

    func persistBookmarks() {
        guard hasWorkspaceOpen else { return }
        _ = bookmarksCache.save(projectBookmarks, for: rootURL)
    }

    func bookmarkedLines(for fileURL: URL?) -> Set<Int> {
        guard hasWorkspaceOpen,
              let fileURL,
              let rel = normalizedWorkspaceRelativePath(for: fileURL) else {
            return []
        }
        // Returns 0-based line indices for EditorGutterView.
        return Set(projectBookmarks.filter { $0.relativePath == rel }.map { max(0, $0.line - 1) })
    }

    func isLineBookmarked(url: URL, line: Int) -> Bool {
        guard hasWorkspaceOpen,
              let rel = normalizedWorkspaceRelativePath(for: url) else {
            return false
        }
        let targetLine = max(1, line)
        return projectBookmarks.contains { $0.relativePath == rel && $0.line == targetLine }
    }

    @discardableResult
    func toggleBookmark(at url: URL? = nil, line: Int? = nil) -> Bool {
        guard hasWorkspaceOpen else {
            statusMessage = L10n("bookmarks.requiresWorkspace")
            return false
        }
        let targetURL = (url ?? focusedTab?.url)?.standardized
        guard let targetURL,
              let rel = normalizedWorkspaceRelativePath(for: targetURL) else {
            statusMessage = L10n("bookmarks.outsideWorkspace")
            return false
        }
        let targetLine = max(1, line ?? editorStatus.cursorLine)
        var updated = projectBookmarks
        if let idx = updated.firstIndex(where: { $0.relativePath == rel && $0.line == targetLine }) {
            updated.remove(at: idx)
            projectBookmarks = ProjectBookmarksLoader.canonicalized(updated)
            persistBookmarks()
            onBookmarksUpdated?()
            statusMessage = L10n("bookmarks.status.removedFormat", targetURL.lastPathComponent, targetLine)
            return false
        } else {
            updated.append(ProjectBookmark(relativePath: rel, line: targetLine))
            projectBookmarks = ProjectBookmarksLoader.canonicalized(updated)
            persistBookmarks()
            onBookmarksUpdated?()
            statusMessage = L10n("bookmarks.status.addedFormat", targetURL.lastPathComponent, targetLine)
            return true
        }
    }

    func removeBookmark(_ bookmark: ProjectBookmark) {
        let before = projectBookmarks.count
        projectBookmarks.removeAll { $0.relativePath == bookmark.relativePath && $0.line == bookmark.line }
        guard projectBookmarks.count != before else { return }
        persistBookmarks()
        onBookmarksUpdated?()
    }

    @discardableResult
    func removeInvalidBookmarks() -> Int {
        let invalidIDs = Set(resolvedBookmarks().filter { !$0.isValid }.map(\.id))
        guard !invalidIDs.isEmpty else { return 0 }
        let before = projectBookmarks.count
        projectBookmarks.removeAll { invalidIDs.contains($0.id) }
        let removed = before - projectBookmarks.count
        if removed > 0 {
            persistBookmarks()
            onBookmarksUpdated?()
            statusMessage = L10n("bookmarks.status.clearedInvalidFormat", removed)
        }
        return removed
    }

    func resolvedBookmarks() -> [ResolvedBookmarkItem] {
        guard hasWorkspaceOpen else { return [] }
        let fm = FileManager.default
        let openLineCountsByRel: [String: Int] = {
            var map: [String: Int] = [:]
            for tab in openTabs where tab.virtualKey == nil {
                if let url = tab.url, let rel = normalizedWorkspaceRelativePath(for: url) {
                    map[rel] = Self.countLogicalLines(in: tab.content)
                }
            }
            return map
        }()
        return projectBookmarks.map { bookmark in
            let url = rootURL.appendingPathComponent(bookmark.relativePath).standardized
            let exists = fm.fileExists(atPath: url.path)
            let totalLines: Int?
            if let openCount = openLineCountsByRel[bookmark.relativePath] {
                totalLines = openCount
            } else if exists,
                      let size = FileDiskSnapshot.capture(at: url)?.fileSize,
                      size <= Int64(DocumentPolicy.byteLimit),
                      let data = try? Data(contentsOf: url),
                      let text = Self.decodeTextFile(data) {
                totalLines = Self.countLogicalLines(in: text)
            } else {
                totalLines = nil
            }
            return ResolvedBookmarkItem(bookmark: bookmark, url: url, existsOnDisk: exists, totalLines: totalLines)
        }
    }

    static func countLogicalLines(in text: String) -> Int {
        if text.isEmpty { return 1 }
        let ns = text as NSString
        return max(1, ProjectBookmark.countLineBreaks(in: ns, range: NSRange(location: 0, length: ns.length)) + 1)
    }

    func jumpToBookmark(_ item: ResolvedBookmarkItem) {
        guard item.existsOnDisk else {
            statusMessage = L10n("status.externalFileDeletedFormat", item.fileName)
            return
        }
        let targetLine: Int
        if let totalLines = item.totalLines {
            targetLine = min(max(1, item.bookmark.line), max(1, totalLines))
        } else {
            targetLine = max(1, item.bookmark.line)
        }
        openFile(url: item.url, atLine: targetLine, atColumn: 1, recordHistory: true)
    }

    @discardableResult
    func jumpToAdjacentBookmark(next: Bool) -> Bool {
        let validItems = resolvedBookmarks().filter(\.isValid)
        guard !validItems.isEmpty else {
            statusMessage = L10n("bookmarks.noneValid")
            return false
        }
        let currentRel = focusedTab?.url.flatMap { normalizedWorkspaceRelativePath(for: $0) }
        let currentLine = editorStatus.cursorLine

        func compareToCursor(_ item: ResolvedBookmarkItem) -> ComparisonResult {
            guard let currentRel else { return .orderedDescending }
            let pathCmp = item.bookmark.relativePath.localizedStandardCompare(currentRel)
            if pathCmp != .orderedSame { return pathCmp }
            if item.bookmark.line < currentLine { return .orderedAscending }
            if item.bookmark.line > currentLine { return .orderedDescending }
            return .orderedSame
        }

        let target: ResolvedBookmarkItem
        if next {
            target = validItems.first(where: { compareToCursor($0) == .orderedDescending }) ?? validItems[0]
        } else {
            target = validItems.last(where: { compareToCursor($0) == .orderedAscending }) ?? validItems[validItems.count - 1]
        }
        jumpToBookmark(target)
        return true
    }

    func relocateBookmarks(from oldURL: URL, to newURL: URL, isDirectory: Bool) {
        guard hasWorkspaceOpen, !projectBookmarks.isEmpty else { return }
        guard let oldRel = normalizedWorkspaceRelativePath(for: oldURL),
              let newRel = normalizedWorkspaceRelativePath(for: newURL) else {
            return
        }
        var changed = false
        let updated = projectBookmarks.map { item -> ProjectBookmark in
            if item.relativePath == oldRel {
                changed = true
                return ProjectBookmark(relativePath: newRel, line: item.line, updatedAt: item.updatedAt)
            }
            if isDirectory && item.relativePath.hasPrefix(oldRel + "/") {
                changed = true
                let suffix = String(item.relativePath.dropFirst(oldRel.count))
                return ProjectBookmark(relativePath: newRel + suffix, line: item.line, updatedAt: item.updatedAt)
            }
            return item
        }
        if changed {
            projectBookmarks = ProjectBookmarksLoader.canonicalized(updated)
            persistBookmarks()
            onBookmarksUpdated?()
        }
    }

    func adjustBookmarksForEdit(
        in fileURL: URL,
        oldText: String,
        editedRange: NSRange,
        replacement: String
    ) {
        guard hasWorkspaceOpen,
              let rel = normalizedWorkspaceRelativePath(for: fileURL),
              projectBookmarks.contains(where: { $0.relativePath == rel }) else {
            return
        }
        let nsOld = oldText as NSString
        let oldNewlines = ProjectBookmark.countLineBreaks(in: nsOld, range: editedRange)
        let nsNew = replacement as NSString
        let newNewlines = ProjectBookmark.countLineBreaks(in: nsNew, range: NSRange(location: 0, length: nsNew.length))
        guard oldNewlines != newNewlines else { return }

        let (startLine, startColumn) = ProjectBookmark.lineAndColumn(in: nsOld, atUTF16Offset: editedRange.location)
        var changed = false
        let updated = projectBookmarks.map { item -> ProjectBookmark in
            guard item.relativePath == rel else { return item }
            let nextLine = ProjectBookmark.shiftedLine(
                item.line,
                editStartLine: startLine,
                editStartColumn: startColumn,
                oldNewlineCount: oldNewlines,
                newNewlineCount: newNewlines
            )
            if nextLine != item.line {
                changed = true
                return ProjectBookmark(relativePath: item.relativePath, line: nextLine, updatedAt: item.updatedAt)
            }
            return item
        }
        if changed {
            projectBookmarks = ProjectBookmarksLoader.canonicalized(updated)
            persistBookmarks()
            onBookmarksUpdated?()
        }
    }

    func adjustBookmarksForContentDiff(in fileURL: URL, from oldText: String, to newText: String) {
        guard hasWorkspaceOpen,
              let rel = normalizedWorkspaceRelativePath(for: fileURL),
              projectBookmarks.contains(where: { $0.relativePath == rel }),
              let patch = ExternalBufferSyncDiff.compute(from: oldText, to: newText) else {
            return
        }
        adjustBookmarksForEdit(in: fileURL, oldText: oldText, editedRange: patch.replaceRange, replacement: patch.replacement)
    }
}
