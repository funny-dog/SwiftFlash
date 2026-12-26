import AppKit
import CryptoKit
import Foundation
import CoreFoundation

// MARK: - E3: Safe Non-Executable Project Settings (.swiftflash/settings.json)

struct ProjectSettings: Equatable, Sendable {
    var useTabs: Bool? = nil
    var tabWidth: Int? = nil
    var wordWrap: Bool? = nil
    var trimTrailingWhitespace: Bool? = nil
    var insertFinalNewline: Bool? = nil
    var explorerExclude: String? = nil
    var searchExclude: String? = nil
    var formatOnSave: Bool? = nil

    var isEmpty: Bool {
        useTabs == nil && tabWidth == nil && wordWrap == nil
            && trimTrailingWhitespace == nil && insertFinalNewline == nil
            && explorerExclude == nil && searchExclude == nil && formatOnSave == nil
    }
}

struct ProjectSettingsLoadResult: Equatable, Sendable {
    let settings: ProjectSettings
    let errors: [String]
}

enum ProjectSettingsLoader {
    private static let allowedKeys: Set<String> = [
        "indentStyle", "tabWidth", "wordWrap",
        "trimTrailingWhitespace", "insertFinalNewline",
        "explorerExclude", "searchExclude", "formatOnSave"
    ]

    static func parse(_ data: Data) -> ProjectSettingsLoadResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ProjectSettingsLoadResult(
                settings: ProjectSettings(),
                errors: ["Invalid .swiftflash/settings.json: expected a JSON object"]
            )
        }
        var settings = ProjectSettings()
        var errors: [String] = []

        for (key, value) in obj.sorted(by: { $0.key < $1.key }) {
            guard allowedKeys.contains(key) else {
                errors.append("Ignored unsupported or restricted project setting '\(key)'")
                continue
            }
            let isBoolean = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
            switch key {
            case "indentStyle":
                if let str = value as? String {
                    let norm = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if norm == "tab" || norm == "tabs" {
                        settings.useTabs = true
                    } else if norm == "space" || norm == "spaces" {
                        settings.useTabs = false
                    } else {
                        errors.append("Invalid 'indentStyle': expected 'spaces' or 'tabs'")
                    }
                } else {
                    errors.append("Invalid 'indentStyle': expected string")
                }
            case "tabWidth":
                if !isBoolean, let num = value as? Int, (1...32).contains(num) {
                    settings.tabWidth = num
                } else {
                    errors.append("Invalid 'tabWidth': expected integer between 1 and 32")
                }
            case "wordWrap":
                if isBoolean, let b = value as? Bool { settings.wordWrap = b }
                else { errors.append("Invalid 'wordWrap': expected boolean") }
            case "trimTrailingWhitespace":
                if isBoolean, let b = value as? Bool { settings.trimTrailingWhitespace = b }
                else { errors.append("Invalid 'trimTrailingWhitespace': expected boolean") }
            case "insertFinalNewline":
                if isBoolean, let b = value as? Bool { settings.insertFinalNewline = b }
                else { errors.append("Invalid 'insertFinalNewline': expected boolean") }
            case "formatOnSave":
                if isBoolean, let b = value as? Bool { settings.formatOnSave = b }
                else { errors.append("Invalid 'formatOnSave': expected boolean") }
            case "explorerExclude":
                if let s = normalizeGlobSetting(value) { settings.explorerExclude = s }
                else { errors.append("Invalid 'explorerExclude': expected string or array of strings") }
            case "searchExclude":
                if let s = normalizeGlobSetting(value) { settings.searchExclude = s }
                else { errors.append("Invalid 'searchExclude': expected string or array of strings") }
            default:
                break
            }
        }
        return ProjectSettingsLoadResult(settings: settings, errors: errors)
    }

    private static func normalizeGlobSetting(_ value: Any) -> String? {
        if let str = value as? String {
            return str
        }
        if let arr = value as? [Any] {
            var parts: [String] = []
            for item in arr {
                guard let s = item as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            }
            return parts.joined(separator: ",")
        }
        return nil
    }
}

struct ProjectSettingsCache {
    private var cachedURL: URL?
    private var cachedSnapshot: FileDiskSnapshot?
    private var cachedResult = ProjectSettingsLoadResult(settings: ProjectSettings(), errors: [])

    mutating func invalidate() {
        cachedURL = nil
        cachedSnapshot = nil
        cachedResult = ProjectSettingsLoadResult(settings: ProjectSettings(), errors: [])
    }

    mutating func load(for workspaceRoot: URL) -> ProjectSettingsLoadResult {
        let url = workspaceRoot
            .appendingPathComponent(".swiftflash", isDirectory: true)
            .appendingPathComponent("settings.json")
            .standardized
        guard FileManager.default.fileExists(atPath: url.path) else {
            cachedURL = url
            cachedSnapshot = nil
            cachedResult = ProjectSettingsLoadResult(settings: ProjectSettings(), errors: [])
            return cachedResult
        }
        let snapshot = FileDiskSnapshot.capture(at: url)
        if cachedURL == url, cachedSnapshot == snapshot {
            return cachedResult
        }
        guard (snapshot?.fileSize ?? 0) <= 262_144,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: url) else {
            cachedURL = url
            cachedSnapshot = snapshot
            cachedResult = ProjectSettingsLoadResult(
                settings: ProjectSettings(),
                errors: ["Failed to read .swiftflash/settings.json"]
            )
            return cachedResult
        }
        let parsed = ProjectSettingsLoader.parse(data)
        cachedURL = url
        cachedSnapshot = snapshot
        cachedResult = parsed
        return parsed
    }

    func hasDiskChange(for workspaceRoot: URL) -> Bool {
        let url = workspaceRoot
            .appendingPathComponent(".swiftflash", isDirectory: true)
            .appendingPathComponent("settings.json")
            .standardized
        return FileDiskSnapshot.capture(at: url) != cachedSnapshot
    }
}

// MARK: - E1: Recent & Pinned Projects Helpers

extension WorkspaceState {
    private static let pinnedProjectsKey = "swiftflash.pinnedProjects.v1"
    private static let recentProjectsListKey = "swiftflash.recentProjects"

    var pinnedProjectPaths: Set<String> {
        get {
            Set(userDefaults.stringArray(forKey: Self.pinnedProjectsKey) ?? [])
        }
        set {
            userDefaults.set(Array(newValue).sorted(), forKey: Self.pinnedProjectsKey)
            objectWillChange.send()
        }
    }

    func isProjectPinned(_ url: URL) -> Bool {
        pinnedProjectPaths.contains(url.standardized.path)
    }

    func togglePinProject(_ url: URL) {
        let path = url.standardized.path
        var current = pinnedProjectPaths
        if current.contains(path) {
            current.remove(path)
        } else {
            current.insert(path)
        }
        pinnedProjectPaths = current
    }

    func removeRecentProject(_ url: URL) {
        let path = url.standardized.path
        recentProjects.removeAll { $0.standardized.path == path }
        var pinned = pinnedProjectPaths
        pinned.remove(path)
        pinnedProjectPaths = pinned
        userDefaults.set(recentProjects.map { $0.standardized.path }, forKey: Self.recentProjectsListKey)
    }

    func clearRecentProjects(keepPinned: Bool = true) {
        if keepPinned {
            let pinned = pinnedProjectPaths
            recentProjects.removeAll { !pinned.contains($0.standardized.path) }
        } else {
            recentProjects.removeAll()
            pinnedProjectPaths = []
        }
        userDefaults.set(recentProjects.map { $0.standardized.path }, forKey: Self.recentProjectsListKey)
    }

    func sortedRecentProjects(_ projects: [URL]) -> [URL] {
        let pinned = pinnedProjectPaths
        let pinnedItems = projects.filter { pinned.contains($0.standardized.path) }
        let unpinnedItems = projects.filter { !pinned.contains($0.standardized.path) }
        return pinnedItems + unpinnedItems
    }

    func displayNameForProject(_ url: URL, among all: [URL]) -> String {
        let name = url.lastPathComponent
        let hasDuplicate = all.contains {
            $0.standardized.path != url.standardized.path && $0.lastPathComponent == name
        }
        if hasDuplicate {
            let parent = url.deletingLastPathComponent().lastPathComponent
            return parent.isEmpty ? name : "\(name) — \(parent)"
        }
        return name
    }

    // MARK: - E3: Effective Project Settings Accessors

    var effectiveExplorerFilter: ExplorerFilter {
        let globalPrefs = preferences
        guard hasWorkspaceOpen else { return globalPrefs.filter }
        let proj = projectSettings
        let combinedExclude: String = {
            if let projEx = proj.explorerExclude, !projEx.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if globalPrefs.excluded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return projEx
                }
                return "\(globalPrefs.excluded),\(projEx)"
            }
            return globalPrefs.excluded
        }()
        return ExplorerFilter(showHidden: globalPrefs.showHidden, excluded: combinedExclude)
    }

    var effectiveSearchExcludeGlob: String {
        guard hasWorkspaceOpen else { return "" }
        return projectSettings.searchExclude ?? ""
    }

    var effectiveWordWrap: Bool {
        if hasWorkspaceOpen, let projWrap = projectSettings.wordWrap {
            return projWrap
        }
        return preferences.wrap
    }

    var effectiveFormatOnSave: Bool {
        if hasWorkspaceOpen, let projFmt = projectSettings.formatOnSave {
            return projFmt
        }
        return isProductionDefaults ? ThemeManager.shared.formatOnSave : false
    }

    var projectSettings: ProjectSettings {
        guard hasWorkspaceOpen else { return ProjectSettings() }
        return projectSettingsCache.load(for: rootURL).settings
    }

    var projectSettingsErrors: [String] {
        guard hasWorkspaceOpen else { return [] }
        return projectSettingsCache.load(for: rootURL).errors
    }

    func reloadProjectSettings() {
        projectSettingsCache.invalidate()
        guard hasWorkspaceOpen else { return }
        let result = projectSettingsCache.load(for: rootURL)
        if let firstErr = result.errors.first {
            statusMessage = firstErr
        }
        refreshEditingRules()
    }
}

// MARK: - File & Folder Color Tags (.swiftflash/file-tags.json)

enum FileTagColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case red
    case yellow
    case white

    var id: String { rawValue }

    var defaultEnglishName: String {
        switch self {
        case .red: return "Red"
        case .yellow: return "Yellow"
        case .white: return "White"
        }
    }

    @MainActor
    var defaultDisplayName: String {
        switch self {
        case .red: return L10n("fileTag.color.red")
        case .yellow: return L10n("fileTag.color.yellow")
        case .white: return L10n("fileTag.color.white")
        }
    }

    func fillNSColor(isDark: Bool) -> NSColor {
        switch self {
        case .red:
            return isDark ? NSColor(hex: 0xFF6B6B) : NSColor(hex: 0xE5484D)
        case .yellow:
            return isDark ? NSColor(hex: 0xFFD447) : NSColor(hex: 0xC47400)
        case .white:
            return isDark ? NSColor(hex: 0xB89BFF) : NSColor(hex: 0x6E40C9)
        }
    }

    func strokeNSColor(isDark: Bool) -> NSColor {
        switch self {
        case .red:
            return isDark ? NSColor(hex: 0xFF6B6B).withAlphaComponent(0.35) : NSColor(hex: 0xB91C1C).withAlphaComponent(0.28)
        case .yellow:
            return isDark ? NSColor(hex: 0xFFD447).withAlphaComponent(0.35) : NSColor(hex: 0x8F5200).withAlphaComponent(0.30)
        case .white:
            return isDark ? NSColor(hex: 0xB89BFF).withAlphaComponent(0.35) : NSColor(hex: 0x552BA8).withAlphaComponent(0.28)
        }
    }

    func textNSColor(isDark: Bool, isSelected: Bool) -> NSColor {
        switch self {
        case .red:
            if isDark {
                return isSelected ? NSColor(hex: 0xFF9999) : NSColor(hex: 0xFF6B6B)
            } else {
                return isSelected ? NSColor(hex: 0x92141B) : NSColor(hex: 0xB71C1C)
            }
        case .yellow:
            if isDark {
                return isSelected ? NSColor(hex: 0xFFE07D) : NSColor(hex: 0xFFD447)
            } else {
                return isSelected ? NSColor(hex: 0x8C4E00) : NSColor(hex: 0xB56700)
            }
        case .white:
            if isDark {
                return isSelected ? NSColor(hex: 0xD2BEFF) : NSColor(hex: 0xB89BFF)
            } else {
                return isSelected ? NSColor(hex: 0x552BA8) : NSColor(hex: 0x6E40C9)
            }
        }
    }

    @MainActor
    func menuSwatchImage(size: CGFloat = 10) -> NSImage {
        let isDark = ZedTheme.isDark
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        let rect = NSRect(x: 1, y: 1, width: size - 2, height: size - 2)
        let path = NSBezierPath(ovalIn: rect)
        fillNSColor(isDark: isDark).setFill()
        path.fill()
        strokeNSColor(isDark: isDark).setStroke()
        path.lineWidth = self == .white ? 1.0 : 0.75
        path.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    static func fromToken(_ raw: String, customLabels: [FileTagColor: String] = [:]) -> FileTagColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // Match custom labels first so users can import using their configured names.
        for color in Self.allCases {
            if let custom = customLabels[color]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty,
               custom.lowercased() == lowered {
                return color
            }
        }

        switch lowered {
        case "red", "r", "红", "红色", "精通", "mastered", "master", "expert", "high", "p0":
            return .red
        case "yellow", "y", "amber", "gold", "黄", "黄色", "熟悉", "familiar", "intermediate", "medium", "p1":
            return .yellow
        case "white", "w", "白", "白色", "了解", "aware", "basic", "beginner", "low", "p2":
            return .white
        default:
            return nil
        }
    }
}

enum FileTagFilter: Equatable, Hashable, Sendable {
    case all
    case color(FileTagColor)
    case untagged

    var isActive: Bool {
        self != .all
    }
}

struct ProjectFileTags: Equatable, Sendable {
    static let currentVersion = 1

    var version: Int = currentVersion
    var labels: [FileTagColor: String] = [:]
    var tags: [String: FileTagColor] = [:]

    var isEmpty: Bool {
        labels.isEmpty && tags.isEmpty
    }

    func tag(forRelativePath relPath: String) -> FileTagColor? {
        guard let normalized = ProjectFileTagsLoader.normalizeRelativePath(relPath) else { return nil }
        return tags[normalized]
    }

    func customLabel(for color: FileTagColor) -> String? {
        guard let raw = labels[color]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    @MainActor
    func displayName(for color: FileTagColor) -> String {
        customLabel(for: color) ?? color.defaultDisplayName
    }

    func count(for color: FileTagColor) -> Int {
        tags.values.reduce(0) { $0 + ($1 == color ? 1 : 0) }
    }

    /// Returns normalized relative paths matching `color` plus every ancestor directory prefix.
    func visiblePaths(matching color: FileTagColor) -> Set<String> {
        var visible = Set<String>()
        for (path, tag) in tags where tag == color {
            visible.insert(path)
            var current = path
            while let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
                if current.isEmpty { break }
                if !visible.insert(current).inserted { break }
            }
        }
        return visible
    }

    /// Returns ancestor directory relative paths for all entries matching `color`.
    func ancestorDirectoryPaths(matching color: FileTagColor) -> Set<String> {
        var ancestors = Set<String>()
        for (path, tag) in tags where tag == color {
            var current = path
            while let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
                if current.isEmpty { break }
                if !ancestors.insert(current).inserted { break }
            }
        }
        return ancestors
    }
}

struct FileTagImportResult: Equatable, Sendable {
    var labels: [FileTagColor: String] = [:]
    var tags: [String: FileTagColor] = [:]
    var clearedPaths: [String] = []
    var skippedCount: Int = 0
    var errors: [String] = []
}

enum ProjectFileTagsLoader {
    static let fileName = "file-tags.json"
    static let maxFileSizeBytes = 2 * 1024 * 1024

    static var defaultStorageDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("dev.swiftflash.ide", isDirectory: true)
            .appendingPathComponent("FileTags", isDirectory: true)
            .standardized
    }

    static func projectKey(for workspaceRoot: URL) -> String {
        let canonical = workspaceRoot.resolvingSymlinksInPath().standardized.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func fileURL(for workspaceRoot: URL, in storageDirectory: URL = defaultStorageDirectory) -> URL {
        storageDirectory
            .appendingPathComponent("\(projectKey(for: workspaceRoot)).json")
            .standardized
    }

    static func legacyFileURL(for workspaceRoot: URL) -> URL {
        workspaceRoot
            .appendingPathComponent(".swiftflash", isDirectory: true)
            .appendingPathComponent(fileName)
            .standardized
    }

    static func normalizeRelativePath(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        path = path.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") {
            path.removeFirst(2)
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        guard !path.isEmpty, !path.hasPrefix("/") else { return nil }

        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        var cleaned: [Substring] = []
        cleaned.reserveCapacity(parts.count)
        for part in parts {
            if part.isEmpty || part == "." { continue }
            if part == ".." { return nil }
            cleaned.append(part)
        }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.joined(separator: "/")
    }

    static func parse(_ data: Data) -> (fileTags: ProjectFileTags, errors: [String]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (ProjectFileTags(), ["Invalid .swiftflash/file-tags.json: expected a JSON object"])
        }
        var result = ProjectFileTags()
        var errors: [String] = []

        if let rawLabels = obj["labels"] as? [String: Any] {
            for (k, v) in rawLabels {
                guard let color = FileTagColor(rawValue: k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                      let name = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    continue
                }
                result.labels[color] = name
            }
        }

        if let rawTags = obj["tags"] as? [String: Any] {
            for (rawPath, rawVal) in rawTags {
                guard let path = normalizeRelativePath(rawPath) else {
                    errors.append("Skipped invalid tag path '\(rawPath)'")
                    continue
                }
                if let str = rawVal as? String,
                   let color = FileTagColor.fromToken(str, customLabels: result.labels) {
                    result.tags[path] = color
                } else {
                    errors.append("Skipped invalid tag value for '\(path)'")
                }
            }
        }

        return (result, errors)
    }

    /// Parses multiple JSON formats for batch import:
    /// 1. Native `{ "version": 1, "labels": { ... }, "tags": { "path": "red" } }`
    /// 2. Flat map `{ "Sources/Foo.swift": "red", "Sources/Bar.swift": "精通" }`
    /// 3. Array of entries `[ { "path": "...", "tag": "..." } ]` (also supports `file`/`relativePath`/`color`/`level`/`mastery`,
    ///    or wrapper object with `items`/`files`/`entries` array).
    static func parseImportJSON(_ data: Data, existingLabels: [FileTagColor: String] = [:]) -> FileTagImportResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            return FileTagImportResult(errors: ["Invalid JSON file"])
        }
        var result = FileTagImportResult()
        var effectiveLabels = existingLabels

        func handleEntry(rawPath: String, rawValue: Any?) {
            guard let path = normalizeRelativePath(rawPath) else {
                result.skippedCount += 1
                return
            }
            if rawValue == nil || rawValue is NSNull {
                result.clearedPaths.append(path)
                return
            }
            guard let str = rawValue as? String else {
                result.skippedCount += 1
                return
            }
            let lowered = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered.isEmpty || lowered == "none" || lowered == "clear" || lowered == "untagged" || lowered == "无" {
                result.clearedPaths.append(path)
                return
            }
            if let color = FileTagColor.fromToken(str, customLabels: effectiveLabels) {
                result.tags[path] = color
            } else {
                result.skippedCount += 1
            }
        }

        func handleArray(_ arr: [Any]) {
            for element in arr {
                guard let item = element as? [String: Any] else {
                    result.skippedCount += 1
                    continue
                }
                let pathCandidate = (item["path"] as? String)
                    ?? (item["relativePath"] as? String)
                    ?? (item["relative_path"] as? String)
                    ?? (item["file"] as? String)
                    ?? (item["filePath"] as? String)
                guard let rawPath = pathCandidate else {
                    result.skippedCount += 1
                    continue
                }
                let valueCandidate: Any?
                if item.keys.contains("tag") {
                    valueCandidate = item["tag"]
                } else if item.keys.contains("color") {
                    valueCandidate = item["color"]
                } else if item.keys.contains("level") {
                    valueCandidate = item["level"]
                } else if item.keys.contains("mastery") {
                    valueCandidate = item["mastery"]
                } else if item.keys.contains("label") {
                    valueCandidate = item["label"]
                } else {
                    valueCandidate = nil
                }
                handleEntry(rawPath: rawPath, rawValue: valueCandidate)
            }
        }

        if let arr = json as? [Any] {
            handleArray(arr)
            return result
        }

        guard let dict = json as? [String: Any] else {
            return FileTagImportResult(errors: ["Expected a JSON object or array"])
        }

        if let rawLabels = dict["labels"] as? [String: Any] {
            for (k, v) in rawLabels {
                if let color = FileTagColor(rawValue: k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                   let name = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    result.labels[color] = name
                    effectiveLabels[color] = name
                }
            }
        }

        if let rawTags = dict["tags"] as? [String: Any] {
            for (rawPath, rawVal) in rawTags.sorted(by: { $0.key < $1.key }) {
                handleEntry(rawPath: rawPath, rawValue: rawVal)
            }
            return result
        }

        for listKey in ["items", "files", "entries", "records"] {
            if let arr = dict[listKey] as? [Any] {
                handleArray(arr)
                return result
            }
        }

        // Flat map format: { "Sources/A.swift": "red" }
        let metadataKeys: Set<String> = ["version", "labels", "schema", "description", "title", "note", "notes"]
        for (rawPath, rawVal) in dict.sorted(by: { $0.key < $1.key }) {
            if metadataKeys.contains(rawPath.lowercased()) { continue }
            handleEntry(rawPath: rawPath, rawValue: rawVal)
        }
        return result
    }

    static func encode(_ fileTags: ProjectFileTags, projectPath: String? = nil) -> Data? {
        var labelsDict: [String: String] = [:]
        for color in FileTagColor.allCases {
            if let custom = fileTags.customLabel(for: color) {
                labelsDict[color.rawValue] = custom
            }
        }
        var tagsDict: [String: String] = [:]
        for (path, color) in fileTags.tags {
            if let normalized = normalizeRelativePath(path) {
                tagsDict[normalized] = color.rawValue
            }
        }
        var payload: [String: Any] = [
            "version": ProjectFileTags.currentVersion,
            "labels": labelsDict,
            "tags": tagsDict
        ]
        if let projectPath, !projectPath.isEmpty {
            payload["projectPath"] = projectPath
        }
        return try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }
}

enum ProjectFileTagsMigrationStatus: Equatable, Sendable {
    case none
    case migratedAndRemovedLegacy
    case migratedWithTrackedLegacy
    case failed
}

struct ProjectFileTagsLoadOutcome: Equatable, Sendable {
    let fileTags: ProjectFileTags
    let errors: [String]
    let migrationStatus: ProjectFileTagsMigrationStatus
}

struct ProjectFileTagsCache {
    var storageDirectory: URL
    private var cachedURL: URL?
    private var cachedSnapshot: FileDiskSnapshot?
    private var cachedTags = ProjectFileTags()
    private var cachedErrors: [String] = []
    private var cachedMigrationStatus: ProjectFileTagsMigrationStatus = .none

    init(storageDirectory: URL = ProjectFileTagsLoader.defaultStorageDirectory) {
        self.storageDirectory = storageDirectory
    }

    func storageURL(for workspaceRoot: URL) -> URL {
        ProjectFileTagsLoader.fileURL(for: workspaceRoot, in: storageDirectory)
    }

    mutating func invalidate() {
        cachedURL = nil
        cachedSnapshot = nil
        cachedTags = ProjectFileTags()
        cachedErrors = []
        cachedMigrationStatus = .none
    }

    mutating func load(for workspaceRoot: URL) -> ProjectFileTagsLoadOutcome {
        let localURL = storageURL(for: workspaceRoot)
        let legacyURL = ProjectFileTagsLoader.legacyFileURL(for: workspaceRoot)
        let fm = FileManager.default
        let localExists = fm.fileExists(atPath: localURL.path)
        let legacyExists = fm.fileExists(atPath: legacyURL.path)

        if !localExists && legacyExists {
            return migrateLegacyFile(from: legacyURL, to: localURL, workspaceRoot: workspaceRoot)
        }

        guard localExists else {
            cachedURL = localURL
            cachedSnapshot = nil
            cachedTags = ProjectFileTags()
            cachedErrors = []
            cachedMigrationStatus = .none
            return ProjectFileTagsLoadOutcome(fileTags: cachedTags, errors: cachedErrors, migrationStatus: .none)
        }

        let snapshot = FileDiskSnapshot.capture(at: localURL)
        if cachedURL == localURL, cachedSnapshot == snapshot {
            return ProjectFileTagsLoadOutcome(
                fileTags: cachedTags,
                errors: cachedErrors,
                migrationStatus: cachedMigrationStatus
            )
        }

        let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard (snapshot?.fileSize ?? 0) <= ProjectFileTagsLoader.maxFileSizeBytes,
              values?.isRegularFile == true,
              values?.isSymbolicLink != true,
              let data = try? Data(contentsOf: localURL) else {
            cachedURL = localURL
            cachedSnapshot = snapshot
            cachedTags = ProjectFileTags()
            cachedErrors = ["Failed to read local file tags"]
            cachedMigrationStatus = .none
            return ProjectFileTagsLoadOutcome(fileTags: cachedTags, errors: cachedErrors, migrationStatus: .none)
        }
        let parsed = ProjectFileTagsLoader.parse(data)
        cachedURL = localURL
        cachedSnapshot = snapshot
        cachedTags = parsed.fileTags
        cachedErrors = parsed.errors
        cachedMigrationStatus = .none

        // If a legacy untracked copy still exists after a prior successful local save, remove it to prevent accidental commits.
        if legacyExists && !Self.isLegacyFileTrackedByGit(workspaceRoot: workspaceRoot) {
            Self.removeLegacyFileAndEmptyParent(legacyURL)
        }

        return ProjectFileTagsLoadOutcome(fileTags: parsed.fileTags, errors: parsed.errors, migrationStatus: .none)
    }

    private mutating func migrateLegacyFile(
        from legacyURL: URL,
        to localURL: URL,
        workspaceRoot: URL
    ) -> ProjectFileTagsLoadOutcome {
        let legacySnapshot = FileDiskSnapshot.capture(at: legacyURL)
        let values = try? legacyURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard (legacySnapshot?.fileSize ?? 0) <= ProjectFileTagsLoader.maxFileSizeBytes,
              values?.isRegularFile == true,
              values?.isSymbolicLink != true,
              let data = try? Data(contentsOf: legacyURL) else {
            cachedURL = localURL
            cachedSnapshot = nil
            cachedTags = ProjectFileTags()
            cachedErrors = ["Failed to read legacy .swiftflash/file-tags.json"]
            cachedMigrationStatus = .failed
            return ProjectFileTagsLoadOutcome(fileTags: ProjectFileTags(), errors: cachedErrors, migrationStatus: .failed)
        }

        let parsed = ProjectFileTagsLoader.parse(data)
        guard !parsed.fileTags.isEmpty || parsed.errors.isEmpty else {
            cachedURL = localURL
            cachedSnapshot = nil
            cachedTags = ProjectFileTags()
            cachedErrors = parsed.errors
            cachedMigrationStatus = .failed
            return ProjectFileTagsLoadOutcome(fileTags: ProjectFileTags(), errors: parsed.errors, migrationStatus: .failed)
        }

        // Empty valid legacy file: clean it up safely if untracked.
        if parsed.fileTags.isEmpty {
            let tracked = Self.isLegacyFileTrackedByGit(workspaceRoot: workspaceRoot)
            if !tracked {
                Self.removeLegacyFileAndEmptyParent(legacyURL)
            }
            cachedURL = localURL
            cachedSnapshot = nil
            cachedTags = ProjectFileTags()
            cachedErrors = parsed.errors
            cachedMigrationStatus = tracked ? .migratedWithTrackedLegacy : .migratedAndRemovedLegacy
            return ProjectFileTagsLoadOutcome(fileTags: cachedTags, errors: cachedErrors, migrationStatus: cachedMigrationStatus)
        }

        guard save(parsed.fileTags, for: workspaceRoot),
              let verifiedData = try? Data(contentsOf: localURL) else {
            cachedURL = localURL
            cachedSnapshot = nil
            cachedTags = parsed.fileTags
            cachedErrors = parsed.errors + ["Failed to migrate file tags to Application Support"]
            cachedMigrationStatus = .failed
            return ProjectFileTagsLoadOutcome(fileTags: parsed.fileTags, errors: cachedErrors, migrationStatus: .failed)
        }

        // Verify written local copy matches migrated tags before touching legacy file.
        let verified = ProjectFileTagsLoader.parse(verifiedData).fileTags
        guard verified == parsed.fileTags else {
            cachedMigrationStatus = .failed
            return ProjectFileTagsLoadOutcome(
                fileTags: parsed.fileTags,
                errors: parsed.errors + ["Verification failed after migrating file tags"],
                migrationStatus: .failed
            )
        }

        let isTracked = Self.isLegacyFileTrackedByGit(workspaceRoot: workspaceRoot)
        if !isTracked {
            Self.removeLegacyFileAndEmptyParent(legacyURL)
        }
        let status: ProjectFileTagsMigrationStatus = isTracked ? .migratedWithTrackedLegacy : .migratedAndRemovedLegacy
        cachedMigrationStatus = status
        return ProjectFileTagsLoadOutcome(fileTags: parsed.fileTags, errors: parsed.errors, migrationStatus: status)
    }

    private static func isLegacyFileTrackedByGit(workspaceRoot: URL) -> Bool {
        let relLegacy = ".swiftflash/\(ProjectFileTagsLoader.fileName)"
        // Only run git when inside a repository; otherwise treat as untracked.
        let checkTop = GitService.runGit(["--no-optional-locks", "rev-parse", "--is-inside-work-tree"], in: workspaceRoot, timeoutSeconds: 4)
        guard checkTop.exitCode == 0 else { return false }
        let res = GitService.runGit(["--no-optional-locks", "ls-files", "--cached", "--error-unmatch", "--", relLegacy], in: workspaceRoot, timeoutSeconds: 4)
        return res.exitCode == 0
    }

    private static func removeLegacyFileAndEmptyParent(_ legacyURL: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: legacyURL)
        let parentDir = legacyURL.deletingLastPathComponent()
        if let contents = try? fm.contentsOfDirectory(atPath: parentDir.path), contents.isEmpty {
            try? fm.removeItem(at: parentDir)
        }
    }

    @discardableResult
    mutating func save(_ fileTags: ProjectFileTags, for workspaceRoot: URL) -> Bool {
        let url = storageURL(for: workspaceRoot)
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        if fileTags.isEmpty {
            if fm.fileExists(atPath: url.path) {
                do {
                    try fm.removeItem(at: url)
                } catch {
                    return false
                }
            }
            cachedURL = url
            cachedSnapshot = nil
            cachedTags = ProjectFileTags()
            cachedErrors = []
            cachedMigrationStatus = .none
            return true
        }
        let canonicalRoot = workspaceRoot.resolvingSymlinksInPath().standardized.path
        guard let data = ProjectFileTagsLoader.encode(fileTags, projectPath: canonicalRoot) else { return false }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                return false
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            if fm.fileExists(atPath: url.path),
               (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return false
            }
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            cachedURL = url
            cachedSnapshot = FileDiskSnapshot.capture(at: url)
            cachedTags = fileTags
            cachedErrors = []
            cachedMigrationStatus = .none
            return true
        } catch {
            return false
        }
    }

    func hasDiskChange(for workspaceRoot: URL) -> Bool {
        let url = storageURL(for: workspaceRoot)
        if FileDiskSnapshot.capture(at: url) != cachedSnapshot {
            return true
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            let legacyURL = ProjectFileTagsLoader.legacyFileURL(for: workspaceRoot)
            return FileManager.default.fileExists(atPath: legacyURL.path)
        }
        return false
    }
}

extension WorkspaceState {
    func normalizedWorkspaceRelativePath(for url: URL) -> String? {
        guard hasWorkspaceOpen else { return nil }
        let rootStd = rootURL.standardized.path
        let targetStd = url.standardized.path
        if targetStd.hasPrefix(rootStd + "/") {
            return ProjectFileTagsLoader.normalizeRelativePath(String(targetStd.dropFirst(rootStd.count + 1)))
        }
        let rootResolved = rootURL.resolvingSymlinksInPath().standardized.path
        let targetResolved = url.resolvingSymlinksInPath().standardized.path
        if targetResolved.hasPrefix(rootResolved + "/") {
            return ProjectFileTagsLoader.normalizeRelativePath(String(targetResolved.dropFirst(rootResolved.count + 1)))
        }
        return nil
    }

    func reloadFileTags(resetFilter: Bool = false) {
        if resetFilter {
            fileTagFilter = .all
        }
        fileTagsCache.invalidate()
        guard hasWorkspaceOpen else {
            fileTags = ProjectFileTags()
            return
        }
        let loaded = fileTagsCache.load(for: rootURL)
        fileTags = loaded.fileTags
        switch loaded.migrationStatus {
        case .migratedAndRemovedLegacy:
            statusMessage = L10n("fileTag.status.migratedRemoved")
        case .migratedWithTrackedLegacy:
            statusMessage = L10n("fileTag.status.migratedTracked")
        case .none, .failed:
            break
        }
    }

    func fileTag(for url: URL) -> FileTagColor? {
        guard let rel = normalizedWorkspaceRelativePath(for: url) else { return nil }
        return fileTags.tags[rel]
    }

    func displayName(for color: FileTagColor) -> String {
        fileTags.displayName(for: color)
    }

    func setFileTag(_ color: FileTagColor?, for urls: [URL]) {
        guard hasWorkspaceOpen else { return }
        var updated = fileTags
        var changed = false
        for url in urls {
            guard let rel = normalizedWorkspaceRelativePath(for: url) else { continue }
            if let color {
                if updated.tags[rel] != color {
                    updated.tags[rel] = color
                    changed = true
                }
            } else {
                if updated.tags.removeValue(forKey: rel) != nil {
                    changed = true
                }
            }
        }
        guard changed else { return }
        if fileTagsCache.save(updated, for: rootURL) {
            fileTags = updated
            if let color {
                statusMessage = L10n("fileTag.status.setFormat", updated.displayName(for: color), urls.count)
            } else {
                statusMessage = L10n("fileTag.status.clearedFormat", urls.count)
            }
        } else {
            statusMessage = L10n("fileTag.status.saveFailed")
        }
    }

    func setFileTagLabels(_ labels: [FileTagColor: String]) {
        guard hasWorkspaceOpen else { return }
        var updated = fileTags
        var cleaned: [FileTagColor: String] = [:]
        for color in FileTagColor.allCases {
            if let trimmed = labels[color]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                cleaned[color] = trimmed
            }
        }
        guard updated.labels != cleaned else { return }
        updated.labels = cleaned
        if fileTagsCache.save(updated, for: rootURL) {
            fileTags = updated
            statusMessage = L10n("fileTag.status.labelsSaved")
        } else {
            statusMessage = L10n("fileTag.status.saveFailed")
        }
    }

    func setFileTagFilter(_ filter: FileTagFilter) {
        fileTagFilter = filter
        if case .color(let color) = filter {
            let ancestors = fileTags.ancestorDirectoryPaths(matching: color)
            if !ancestors.isEmpty {
                let urls = ancestors.map { rootURL.appendingPathComponent($0, isDirectory: true) }
                for url in urls {
                    expandDirectory(at: url)
                }
            }
        }
    }

    func relocateFileTags(from oldURL: URL, to newURL: URL, isDirectory: Bool) {
        guard hasWorkspaceOpen, !fileTags.tags.isEmpty else { return }
        guard let oldRel = normalizedWorkspaceRelativePath(for: oldURL) else { return }
        let newRel = normalizedWorkspaceRelativePath(for: newURL)
        var updated = fileTags
        var changed = false
        var remapped: [String: FileTagColor] = [:]
        let prefix = oldRel + "/"

        for (key, color) in fileTags.tags {
            if key == oldRel {
                changed = true
                if let newRel {
                    remapped[newRel] = color
                }
            } else if isDirectory && key.hasPrefix(prefix) {
                changed = true
                if let newRel {
                    let suffix = String(key.dropFirst(oldRel.count))
                    remapped[newRel + suffix] = color
                }
            } else {
                remapped[key] = color
            }
        }
        guard changed else { return }
        updated.tags = remapped
        if fileTagsCache.save(updated, for: rootURL) {
            fileTags = updated
        }
    }

    func removeFileTags(at deletedURL: URL, isDirectory: Bool) {
        guard hasWorkspaceOpen, !fileTags.tags.isEmpty else { return }
        guard let deletedRel = normalizedWorkspaceRelativePath(for: deletedURL) else { return }
        var updated = fileTags
        let prefix = deletedRel + "/"
        var changed = false
        for key in Array(updated.tags.keys) {
            if key == deletedRel || (isDirectory && key.hasPrefix(prefix)) {
                updated.tags.removeValue(forKey: key)
                changed = true
            }
        }
        guard changed else { return }
        if fileTagsCache.save(updated, for: rootURL) {
            fileTags = updated
        }
    }

    @discardableResult
    func importFileTags(from data: Data, replaceExisting: Bool = false) -> FileTagImportResult {
        guard hasWorkspaceOpen else {
            return FileTagImportResult(errors: ["No workspace open"])
        }
        let parsed = ProjectFileTagsLoader.parseImportJSON(data, existingLabels: fileTags.labels)
        guard parsed.errors.isEmpty else {
            statusMessage = L10n("fileTag.status.importFailedFormat", parsed.errors.first ?? "")
            return parsed
        }
        var updated = replaceExisting ? ProjectFileTags() : fileTags
        for (color, name) in parsed.labels {
            updated.labels[color] = name
        }
        for path in parsed.clearedPaths {
            updated.tags.removeValue(forKey: path)
        }
        for (path, color) in parsed.tags {
            updated.tags[path] = color
        }
        if fileTagsCache.save(updated, for: rootURL) {
            fileTags = updated
            let importedCount = parsed.tags.count
            if parsed.skippedCount > 0 {
                statusMessage = L10n("fileTag.status.importedWithSkippedFormat", importedCount, parsed.skippedCount)
            } else {
                statusMessage = L10n("fileTag.status.importedFormat", importedCount)
            }
        } else {
            statusMessage = L10n("fileTag.status.saveFailed")
        }
        return parsed
    }

    func presentImportFileTagsPanel() {
        guard hasWorkspaceOpen else { return }
        let panel = NSOpenPanel()
        panel.title = L10n("fileTag.import.panelTitle")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, (values.fileSize ?? 0) <= ProjectFileTagsLoader.maxFileSizeBytes else {
                statusMessage = L10n("fileTag.status.importFailedFormat", L10n("status.invalidPath"))
                return
            }
            let data = try Data(contentsOf: url)
            importFileTags(from: data, replaceExisting: false)
        } catch {
            statusMessage = L10n("fileTag.status.importFailedFormat", error.localizedDescription)
        }
    }
}
