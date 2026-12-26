import AppKit
@preconcurrency import CodeEditTextView
import Foundation

// MARK: - Indentation, Line Ending & Encoding Helpers

enum IndentStyle: Equatable, Hashable, Sendable {
    case spaces(Int)
    case tabs(Int)

    var tabWidth: Int {
        switch self {
        case .spaces(let n), .tabs(let n):
            return max(1, n)
        }
    }

    var insertSpaces: Bool {
        if case .spaces = self { return true }
        return false
    }

    var indentUnit: String {
        switch self {
        case .spaces(let n):
            return String(repeating: " ", count: max(1, n))
        case .tabs:
            return "\t"
        }
    }

    @MainActor
    var displayLabel: String {
        switch self {
        case .spaces(let n):
            return L10n("statusbar.indent.spacesFormat", n)
        case .tabs(let n):
            return L10n("statusbar.indent.tabsFormat", n)
        }
    }

    /// Scans up to the first 100 indented lines to infer Tabs vs 2-space vs 4-space indentation.
    static func detect(in text: String) -> IndentStyle {
        var tabLines = 0
        var spaceLines = 0
        var twoSpaceSignal = 0
        var fourSpaceSignal = 0
        var scannedIndented = 0
        var prevSpaces = 0

        // Bound inference even when the file contains no indented lines.
        String(decoding: text.utf8.prefix(65_536), as: UTF8.self).enumerateLines { line, stop in
            guard !line.isEmpty else { return }
            if line.first == "\t" {
                tabLines += 1
                scannedIndented += 1
            } else if line.first == " " {
                var spaces = 0
                for ch in line {
                    if ch == " " { spaces += 1 } else { break }
                }
                if spaces > 0 && spaces < line.count {
                    spaceLines += 1
                    scannedIndented += 1
                    let diff = abs(spaces - prevSpaces)
                    if diff == 2 || (spaces % 4 == 2) {
                        twoSpaceSignal += 1
                    } else if diff == 4 || (spaces % 4 == 0) {
                        fourSpaceSignal += 1
                    }
                    prevSpaces = spaces
                }
            } else {
                prevSpaces = 0
            }
            if scannedIndented >= 100 {
                stop = true
            }
        }

        if tabLines > spaceLines && tabLines > 0 {
            return .tabs(4)
        }
        if twoSpaceSignal > fourSpaceSignal && twoSpaceSignal > 0 {
            return .spaces(2)
        }
        return .spaces(4)
    }
}

extension LineEnding {
    var shortLabel: String {
        switch self {
        case .lineFeed: return "LF"
        case .carriageReturnLineFeed: return "CRLF"
        case .carriageReturn: return "CR"
        }
    }

    static func detect(in text: String) -> LineEnding {
        let ns = text as NSString
        let len = min(ns.length, 65_536)
        var lfCount = 0
        var crlfCount = 0
        var crCount = 0
        var i = 0
        while i < len {
            let ch = ns.character(at: i)
            if ch == 0x000D {
                if i + 1 < len && ns.character(at: i + 1) == 0x000A {
                    crlfCount += 1
                    i += 2
                    continue
                } else {
                    crCount += 1
                }
            } else if ch == 0x000A {
                lfCount += 1
            }
            i += 1
        }
        if crlfCount > lfCount && crlfCount >= crCount {
            return .carriageReturnLineFeed
        }
        if crCount > lfCount && crCount > crlfCount {
            return .carriageReturn
        }
        return .lineFeed
    }
}

extension String.Encoding {
    var flashDisplayName: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf16LittleEndian, .utf16: return "UTF-16 LE"
        case .utf16BigEndian: return "UTF-16 BE"
        case .isoLatin1: return "ISO Latin-1"
        default: return "UTF-8"
        }
    }

    static let supportedFlashEncodings: [(name: String, encoding: String.Encoding)] = [
        ("UTF-8", .utf8),
        ("UTF-16 LE", .utf16LittleEndian),
        ("UTF-16 BE", .utf16BigEndian),
        ("ISO Latin-1", .isoLatin1)
    ]
}

// MARK: - Language Definition

enum CodeLanguage: String, CaseIterable, Identifiable, Sendable {
    case swift = "Swift"
    case rust = "Rust"
    case python = "Python"
    case typescript = "TypeScript"
    case javascript = "JavaScript"
    case json = "JSON"
    case markdown = "Markdown"
    case shell = "Shell"
    case c = "C/C++"
    case go = "Go"
    case yaml = "YAML"
    case toml = "TOML"
    case html = "HTML"
    case css = "CSS"
    case diff = "Diff"
    case plainText = "Plain Text"

    var id: String { rawValue }

    var lineCommentPrefix: String? {
        switch self {
        case .swift, .rust, .typescript, .javascript, .c, .css, .go:
            return "//"
        case .python, .shell, .yaml, .toml:
            return "#"
        case .html:
            return "<!--"
        case .json, .markdown, .diff, .plainText:
            return nil
        }
    }

    var iconName: String {
        switch self {
        case .swift: return "swift"
        case .rust: return "gearshape.2"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .typescript, .javascript: return "curlybraces"
        case .json: return "curlybraces.square"
        case .markdown: return "doc.richtext"
        case .shell: return "terminal"
        case .c: return "cpu"
        case .go: return "hare"
        case .yaml, .toml: return "list.bullet.rectangle"
        case .html, .css: return "globe"
        case .diff: return "plusminus"
        case .plainText: return "doc.text"
        }
    }

    var iconColor: NSColor {
        switch self {
        case .swift: return NSColor(hex: 0xF05138)
        case .rust: return NSColor(hex: 0xDEA584)
        case .python: return NSColor(hex: 0x3572A5)
        case .typescript: return NSColor(hex: 0x3178C6)
        case .javascript: return NSColor(hex: 0xF7DF1E)
        case .json: return NSColor(hex: 0xE5C07B)
        case .markdown: return NSColor(hex: 0x61AFEF)
        case .shell: return NSColor(hex: 0x98C379)
        case .c: return NSColor(hex: 0x56B6C2)
        case .go: return NSColor(hex: 0x00ADD8)
        case .yaml, .toml: return NSColor(hex: 0xC678DD)
        case .html: return NSColor(hex: 0xE06C75)
        case .css: return NSColor(hex: 0x61AFEF)
        case .diff: return NSColor(hex: 0x56B6C2)
        case .plainText: return NSColor(hex: 0x8A9199)
        }
    }

    static func isSwiftShebang(in text: String) -> Bool {
        guard text.hasPrefix("#!") else { return false }
        let firstLineEnd = text.firstIndex(of: "\n") ?? text.endIndex
        let firstLine = text[..<firstLineEnd].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return firstLine.contains("/swift") || firstLine.hasSuffix(" swift") || firstLine.contains(" swift ")
    }

    static func detect(from url: URL) -> CodeLanguage {
        detect(from: url, content: nil)
    }

    static func detect(from url: URL, content: String?) -> CodeLanguage {
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent.lowercased()
        if name == "package.swift" || ext == "swift" { return .swift }
        switch ext {
        case "rs": return .rust
        case "py", "pyi": return .python
        case "ts", "tsx", "mts", "cts": return .typescript
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "json", "jsonc": return .json
        case "md", "markdown": return .markdown
        case "sh", "zsh", "bash": return .shell
        case "c", "h", "cpp", "hpp", "cc", "cxx", "hh", "m", "mm": return .c
        case "go": return .go
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "html", "htm", "xml", "plist": return .html
        case "css", "scss": return .css
        case "diff", "patch": return .diff
        default:
            if let content, content.hasPrefix("#!") {
                let firstLineEnd = content.firstIndex(of: "\n") ?? content.endIndex
                let firstLine = content[..<firstLineEnd].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if firstLine.contains("/swift") || firstLine.hasSuffix(" swift") || firstLine.contains(" swift ") {
                    return .swift
                }
                if firstLine.contains("python") {
                    return .python
                }
                if firstLine.contains("bash") || firstLine.contains("zsh") || firstLine.hasSuffix("/sh") || firstLine.hasSuffix(" sh") {
                    return .shell
                }
            }
            return .plainText
        }
    }
}

// MARK: - File Tree & Editor Tab Models

enum ExplorerInlineEditKind: Equatable {
    case newFile(parentDirectory: URL)
    case newFolder(parentDirectory: URL)
    case rename(targetURL: URL, isDirectory: Bool)
}

struct ExplorerInlineEdit: Equatable, Identifiable {
    let id: UUID
    let kind: ExplorerInlineEditKind
    var draftName: String
    var errorMessage: String? = nil

    var parentDirectoryPath: String {
        switch kind {
        case .newFile(let dir), .newFolder(let dir):
            return dir.standardized.path
        case .rename(let url, _):
            return url.deletingLastPathComponent().standardized.path
        }
    }

    var renameTargetPath: String? {
        if case .rename(let url, _) = kind {
            return url.standardized.path
        }
        return nil
    }
}

struct ExplorerPendingPermanentDelete: Equatable, Identifiable {
    let id: UUID
    let anchorURL: URL
    let targets: [URL]

    var anchorPath: String {
        anchorURL.standardized.path
    }

    var canonicalTargetPaths: Set<String> {
        Set(targets.map { $0.resolvingSymlinksInPath().standardized.path })
    }
}

struct TrashedFileRecord: Equatable {
    let originalURL: URL
    let trashedURL: URL
    let isDirectory: Bool
}

struct ExplorerTrashUndoNotice: Equatable, Identifiable {
    let id: UUID
    let items: [TrashedFileRecord]
    let summaryName: String
}

@MainActor
final class FileItem: Identifiable, ObservableObject {
    let id: String
    let url: URL
    let canonicalPath: String
    let name: String
    let isDirectory: Bool
    let language: CodeLanguage
    @Published var isExpanded: Bool = false
    @Published var children: [FileItem]? = nil

    nonisolated static let ignoredNames: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", ".DS_Store",
        "DerivedData", "__pycache__", ".pytest_cache", "target", ".vscode", ".idea"
    ]

    private let filter: ExplorerFilter
    private let prefix: String

    init(url: URL, isDirectory: Bool, filter: ExplorerFilter = .init(), prefix: String = "") {
        self.filter = filter
        self.prefix = prefix
        let standardizedURL = url.standardized
        self.id = standardizedURL.path
        self.url = standardizedURL
        self.canonicalPath = standardizedURL.resolvingSymlinksInPath().standardized.path
        self.name = standardizedURL.lastPathComponent
        self.isDirectory = isDirectory
        self.language = isDirectory ? .plainText : CodeLanguage.detect(from: standardizedURL)
    }

    func loadChildrenIfNeeded() {
        guard isDirectory, children == nil else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            children = []
            return
        }

        var items: [FileItem] = []
        for childURL in urls {
            let name = childURL.lastPathComponent
            if !filter.allows(prefix + name) { continue }
            let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDir = values?.isDirectory == true && values?.isSymbolicLink != true
            items.append(FileItem(url: childURL, isDirectory: isDir, filter: filter, prefix: prefix + name + "/"))
        }

        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        children = items
    }
}

/// Lightweight filesystem metadata snapshot used to detect external changes without reading file bytes on every keystroke.
struct FileDiskSnapshot: Equatable, Hashable, Sendable {
    let modificationDate: Date?
    let fileSize: Int64?
    let inode: UInt64?

    static func capture(at url: URL) -> FileDiskSnapshot? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.standardized.path) else {
            return nil
        }
        let modDate = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.int64Value
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        return FileDiskSnapshot(modificationDate: modDate, fileSize: size, inode: inode)
    }
}

/// Reference-backed text buffer allowing in-place keystroke updates without triggering
/// `@Published var openTabs` full-window SwiftUI redraw storms on every typed character.
@MainActor
final class TextBufferBox {
    var text: String
    var contentVersion: UInt64
    private(set) var nextHistoryCapture: ContinuousClock.Instant?

    func beginHistoryInterval(at now: ContinuousClock.Instant = .now) -> Bool {
        if let nextHistoryCapture, now < nextHistoryCapture { return false }
        nextHistoryCapture = now.advanced(by: .seconds(600))
        return true
    }

    init(_ text: String, contentVersion: UInt64 = 0) {
        self.text = text
        self.contentVersion = contentVersion
    }
}

struct TabViewState {
    var scrollOffsetY: CGFloat?
    var selectedRange: NSRange = NSRange(location: 0, length: 0)
    var cursorLine: Int = 1
    var cursorColumn: Int = 1
}

struct EditorTab: Identifiable, Equatable {
    static let markdownPreviewKeyPrefix = "md-preview:"
    static let pinnedSearchKeyPrefix = "pinned-search:"
    static let terminalToolKey = "tool:terminal"
    var gitHistoryScope: GitHistoryScope?

    let id: UUID
    var url: URL?
    var virtualKey: String? = nil
    var title: String
    private var contentBox: TextBufferBox
    var savedContent: String
    var manualIndent = false
    var manualEnding = false
    var manualEncoding = false
    var hadUTF8BOM = false
    var pendingSavedHistory = false
    var isPinned = false
    var isPreview = false
    var isDirty: Bool
    var language: CodeLanguage
    var encoding: String.Encoding = .utf8
    var lineEnding: LineEnding = .lineFeed
    var indentStyle: IndentStyle = .spaces(4)
    var pendingJumpLine: Int?
    var pendingJumpColumn: Int?
    var pendingJumpLength: Int? = nil
    var externalReloadRevision: Int = 0
    var hasExternalConflict: Bool = false
    var isDeletedOnDisk: Bool = false
    var savedDiskSnapshot: FileDiskSnapshot? = nil
    var savedDiskContentHash: Data? = nil
    var isLargeFileMode: Bool = false
    var isStreamingReadOnly: Bool = false
    var streamingFileSizeBytes: Int64? = nil
    var isReadOnlyOnDisk = false

    mutating func refreshWriteAccess() {
        guard let url else { isReadOnlyOnDisk = false; return }
        isReadOnlyOnDisk = FileManager.default.fileExists(atPath: url.path)
            && !FileManager.default.isWritableFile(atPath: url.path)
    }

    var isMarkdownPreview: Bool {
        virtualKey?.hasPrefix(Self.markdownPreviewKeyPrefix) == true
    }

    var isPinnedSearchResult: Bool {
        virtualKey?.hasPrefix(Self.pinnedSearchKeyPrefix) == true
    }

    var isTerminalToolTab: Bool {
        virtualKey == Self.terminalToolKey
    }

    @MainActor
    var hasRecordedEdit: Bool { contentBox.nextHistoryCapture != nil }

    @MainActor
    var contentVersion: UInt64 {
        contentBox.contentVersion
    }

    @MainActor
    var content: String {
        get { contentBox.text }
        nonmutating set {
            if !DocumentPolicy.identical(contentBox.text, newValue) {
                contentBox.text = newValue
                contentBox.contentVersion &+= 1
            }
        }
    }

    @MainActor
    init(
        id: UUID,
        url: URL?,
        virtualKey: String? = nil,
        title: String,
        content: String,
        savedContent: String,
        language: CodeLanguage,
        encoding: String.Encoding = .utf8,
        lineEnding: LineEnding? = nil,
        indentStyle: IndentStyle? = nil,
        pendingJumpLine: Int? = nil,
        pendingJumpColumn: Int? = nil,
        pendingJumpLength: Int? = nil,
        externalReloadRevision: Int = 0,
        hasExternalConflict: Bool = false,
        isDeletedOnDisk: Bool = false,
        savedDiskSnapshot: FileDiskSnapshot? = nil,
        savedDiskContentHash: Data? = nil,
        isLargeFileMode: Bool? = nil,
        isStreamingReadOnly: Bool = false,
        streamingFileSizeBytes: Int64? = nil,
        isPreview: Bool = false
    ) {
        self.id = id
        self.url = url
        self.virtualKey = virtualKey
        self.title = title
        self.contentBox = TextBufferBox(content)
        self.savedContent = savedContent
        self.isDirty = (virtualKey == nil && !DocumentPolicy.identical(content, savedContent))
        self.language = language
        self.encoding = encoding
        self.lineEnding = lineEnding ?? LineEnding.detect(in: content)
        self.indentStyle = indentStyle ?? IndentStyle.detect(in: content)
        self.pendingJumpLine = pendingJumpLine
        self.pendingJumpColumn = pendingJumpColumn
        self.pendingJumpLength = pendingJumpLength
        self.externalReloadRevision = externalReloadRevision
        self.hasExternalConflict = hasExternalConflict
        self.isDeletedOnDisk = isDeletedOnDisk
        self.savedDiskSnapshot = savedDiskSnapshot
        self.savedDiskContentHash = savedDiskContentHash
        self.isLargeFileMode = isLargeFileMode ?? DocumentPolicy.requiresReducedMode(content)
        self.isStreamingReadOnly = isStreamingReadOnly
        self.streamingFileSizeBytes = streamingFileSizeBytes
        self.isPreview = isPreview && virtualKey == nil
        refreshWriteAccess()
    }

    /// Updates buffer text in place and returns whether `isDirty` changed.
    @MainActor
    mutating func updateBufferContent(_ newText: String, deferModeCheck: Bool = false,
                                      history: LocalFileHistory? = nil) -> Bool {
        guard !DocumentPolicy.identical(contentBox.text, newText) else { return false }
        let nowDirty = virtualKey == nil && (!isDirty || !DocumentPolicy.identical(newText, savedContent))
        if nowDirty, let history, let url, contentBox.beginHistoryInterval() {
            history.capture(contentBox.text, for: url)
        }
        if !deferModeCheck { isLargeFileMode = DocumentPolicy.requiresReducedMode(newText) }
        contentBox.text = newText
        contentBox.contentVersion &+= 1
        if nowDirty != isDirty {
            isDirty = nowDirty
            return true
        }
        return false
    }

    @MainActor
    mutating func replaceBufferAndMarkSaved(
        _ newText: String,
        diskSnapshot: FileDiskSnapshot? = nil,
        diskContentHash: Data? = nil,
        isDeletedOnDisk: Bool = false
    ) {
        contentBox.text = newText
        contentBox.contentVersion &+= 1
        isLargeFileMode = DocumentPolicy.requiresReducedMode(newText)
        refreshWriteAccess()
        savedContent = newText
        pendingSavedHistory = false
        isDirty = false
        hasExternalConflict = false
        self.isDeletedOnDisk = isDeletedOnDisk
        self.savedDiskSnapshot = diskSnapshot
        self.savedDiskContentHash = diskContentHash
    }

    static func == (lhs: EditorTab, rhs: EditorTab) -> Bool {
        lhs.id == rhs.id
            && lhs.url == rhs.url
            && lhs.virtualKey == rhs.virtualKey
            && lhs.gitHistoryScope == rhs.gitHistoryScope
            && lhs.title == rhs.title
            && lhs.isPinned == rhs.isPinned
            && lhs.isPreview == rhs.isPreview
            && lhs.indentStyle == rhs.indentStyle
            && lhs.lineEnding == rhs.lineEnding
            && lhs.isReadOnlyOnDisk == rhs.isReadOnlyOnDisk
            && lhs.isLargeFileMode == rhs.isLargeFileMode
            && lhs.encoding == rhs.encoding
            && lhs.hadUTF8BOM == rhs.hadUTF8BOM
            && lhs.isDirty == rhs.isDirty
            && lhs.language == rhs.language
            && lhs.externalReloadRevision == rhs.externalReloadRevision
            && lhs.pendingJumpLine == rhs.pendingJumpLine
            && lhs.pendingJumpColumn == rhs.pendingJumpColumn
            && lhs.pendingJumpLength == rhs.pendingJumpLength
            && lhs.hasExternalConflict == rhs.hasExternalConflict
            && lhs.isDeletedOnDisk == rhs.isDeletedOnDisk
    }
}

enum TabCloseResult: Equatable, Sendable {
    case closed
    case cancelled
    case saveFailed
    case notFound
}

enum EditorPane: String, Equatable, Hashable, Sendable {
    case primary
    case secondary
}

enum ToolPanelDockPosition: String, Codable, CaseIterable, Sendable {
    case bottom
    case right
}

struct SearchLineVerification: Equatable, Hashable, Sendable {
    let query: String?
    let caseSensitive: Bool?
    let wholeWord: Bool?
    let useRegex: Bool?
    /// Exact raw line content (excluding line terminator) observed at search time.
    let rawLineText: String
    /// Exact UTF-16 ranges of every match within `rawLineText`, in ascending non-overlapping order.
    let lineMatchRanges: [NSRange]
    /// Exact UTF-16 start offset of this line in the document when known (fallback / in-memory search).
    let documentLineStart: Int?

    func matchesSearchSemantics(query: String, options: WorkspaceSearchOptions) -> Bool {
        if let recordedQuery = self.query, !DocumentPolicy.identical(recordedQuery, query) {
            return false
        }
        if let caseSensitive, caseSensitive != options.caseSensitive { return false }
        if let wholeWord, wholeWord != options.wholeWord { return false }
        if let useRegex, useRegex != options.useRegex { return false }
        return true
    }
}

struct SearchMatch: Identifiable, Hashable, Sendable {
    let id: UUID
    let url: URL
    let relativePath: String
    let lineNumber: Int
    let column: Int
    let linePreview: String
    let matchCount: Int
    /// UTF-16 range inside `linePreview` of the first match (when available).
    let previewMatchRange: NSRange?
    let contextBefore: [String]
    let contextAfter: [String]
    /// True when matched against an unsaved in-memory editor buffer rather than disk.
    let isMemoryContent: Bool
    /// Search-time line baseline and exact match ranges used to verify replace consistency.
    let verification: SearchLineVerification?

    init(
        id: UUID = UUID(),
        url: URL,
        relativePath: String,
        lineNumber: Int,
        column: Int = 1,
        linePreview: String,
        matchCount: Int = 1,
        previewMatchRange: NSRange? = nil,
        contextBefore: [String] = [],
        contextAfter: [String] = [],
        isMemoryContent: Bool = false,
        verification: SearchLineVerification? = nil
    ) {
        self.id = id
        self.url = url
        self.relativePath = relativePath
        self.lineNumber = lineNumber
        self.column = max(1, column)
        self.linePreview = linePreview
        self.matchCount = max(1, matchCount)
        self.previewMatchRange = previewMatchRange
        self.contextBefore = contextBefore
        self.contextAfter = contextAfter
        self.isMemoryContent = isMemoryContent
        self.verification = verification
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: SearchMatch, rhs: SearchMatch) -> Bool {
        lhs.id == rhs.id
    }
}

enum SidebarMode: String, CaseIterable, Sendable {
    case explorer = "Explorer"
    case git = "Git"
    case search = "Search"
}

enum GitPanelTab: String, CaseIterable, Sendable {
    case changes = "Changes"
    case history = "History"
    case stash = "Stash"

    @MainActor
    var localizedTitle: String {
        switch self {
        case .changes: return L10n("git.tab.changes")
        case .history: return L10n("git.tab.history")
        case .stash: return L10n("git.tab.stash")
        }
    }
}

enum GitChangeFilter: String, CaseIterable, Sendable {
    case all = "Uncommitted"
    case staged = "Staged"
    case unstaged = "Unstaged"
    case untracked = "Untracked"
    case conflicts = "Conflicts"

    @MainActor
    var localizedTitle: String {
        switch self {
        case .all: return L10n("git.filter.all")
        case .staged: return L10n("git.filter.staged")
        case .unstaged: return L10n("git.filter.unstaged")
        case .untracked: return L10n("git.filter.untracked")
        case .conflicts: return L10n("git.filter.conflicts")
        }
    }
}

enum GitCommitActionMode: String, CaseIterable, Sendable {
    case commitTracked = "Commit Tracked"
    case commitStaged = "Commit Staged"
    case commitAll = "Commit All"
    case amend = "Commit Amend"

    @MainActor
    var localizedTitle: String {
        switch self {
        case .commitTracked: return L10n("git.commitMode.tracked")
        case .commitStaged: return L10n("git.commitMode.staged")
        case .commitAll: return L10n("git.commitMode.all")
        case .amend: return L10n("git.commitMode.amend")
        }
    }
}

struct GitChangedFileItem: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let relativePath: String
    let fileName: String
    let indexStatus: String
    let worktreeStatus: String
    let isStaged: Bool
    let hasUnstagedChanges: Bool
    let isUntracked: Bool
    let displayStatus: String
    var isConflicted: Bool = false
}

struct GitCommitLogItem: Identifiable, Equatable, Sendable {
    let id: String
    let hash: String
    let shortHash: String
    let subject: String
    let author: String
    let relativeDate: String
}

enum OverlayPanelMode: Equatable, Sendable {
    case none
    case projectSwitcher
    case worktreeSwitcher
    case branchSwitcher
    case quickOpen
    case commandPalette
    case symbolOutline
    case workspaceSymbols
    case navigationHistory
    case bookmarks
    case settings
}

struct PendingTabRestore: Sendable {
    let index: Int
    let record: PersistedTabRecord
    var pane: EditorPane? = nil
    var viewState: TabViewState {
        TabViewState(scrollOffsetY: record.scrollOffsetY.map { CGFloat($0) },
                     selectedRange: NSRange(location: 0, length: 0),
                     cursorLine: max(1, record.cursorLine), cursorColumn: max(1, record.cursorColumn))
    }
}

struct RestoredDocument: Sendable {
    let url: URL
    let text: String
    let encoding: String.Encoding
    let snapshot: FileDiskSnapshot
    let hash: Data
    let hadUTF8BOM: Bool
    let reduced: Bool
    let pinned: Bool
}

@MainActor
struct ProjectSessionSnapshot {
    var openTabs: [EditorTab]
    var activeTabID: UUID?
    var secondaryTabID: UUID?
    var isSplitEditorActive: Bool
    var tabViewStates: [UUID: TabViewState]
    var pendingRestore: [PendingTabRestore] = []
    /// In-memory only: preserves virtual Git Diff / File Comparison session contexts across project switches.
    /// Never written to disk or UserDefaults (`SessionPersistence`).
    var diffSessionsByKey: [String: GitDiffSessionContext] = [:]
    /// In-memory only: preserves pinned read-only global search result tabs across project switches.
    var pinnedSearchSessionsByKey: [String: PinnedSearchResultSession] = [:]
}

struct GitWorktreeItem: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let name: String
    let branch: String
    let commitShort: String
    let isCurrent: Bool
    let isDetached: Bool
}

struct GitBranchItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isCurrent: Bool
    let isCheckedOutElsewhere: Bool
    let isRemote: Bool
    let commitShort: String
    var upstream: String = ""
    var ahead: Int = 0
    var behind: Int = 0
}

struct ExternalOpenTarget: Equatable, Sendable {
    let url: URL
    let line: Int?
    let column: Int?

    init(url: URL, line: Int?, column: Int? = nil) {
        self.url = url
        self.line = line
        self.column = column
    }
}

// MARK: - NSColor Hex Helper

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}
