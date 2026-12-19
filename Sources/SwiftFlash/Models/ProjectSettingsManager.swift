import AppKit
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
