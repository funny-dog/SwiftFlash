import Foundation

// MARK: - Problems Panel Filtering & Grouping

enum ProblemScopeFilter: String, CaseIterable, Sendable {
    case workspace
    case currentFile
}

enum ProblemSeverityFilter: String, CaseIterable, Sendable {
    case all
    case errors
    case warnings
    case infoAndHints

    func matches(_ severity: LSPDiagnosticSeverity) -> Bool {
        switch self {
        case .all: return true
        case .errors: return severity == .error
        case .warnings: return severity == .warning
        case .infoAndHints: return severity == .information || severity == .hint
        }
    }
}

struct DiagnosticFileGroup: Identifiable, Equatable, Sendable {
    var id: String { fileURL.standardized.path }
    let fileURL: URL
    let relativePath: String
    let entries: [WorkspaceDiagnosticEntry]

    var errorCount: Int {
        entries.reduce(0) { $0 + ($1.diagnostic.severity == .error ? 1 : 0) }
    }

    var warningCount: Int {
        entries.reduce(0) { $0 + ($1.diagnostic.severity == .warning ? 1 : 0) }
    }
}

enum DiagnosticsFilterEngine {
    static func filter(
        entries: [WorkspaceDiagnosticEntry],
        scope: ProblemScopeFilter,
        activeFileURL: URL?,
        severity: ProblemSeverityFilter,
        keyword: String
    ) -> [WorkspaceDiagnosticEntry] {
        let activePath = activeFileURL?.standardized.path
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return entries.filter { entry in
            if scope == .currentFile {
                guard let activePath, entry.fileURL.standardized.path == activePath else {
                    return false
                }
            }
            if !severity.matches(entry.diagnostic.severity) {
                return false
            }
            if !trimmed.isEmpty {
                let d = entry.diagnostic
                let hit = d.message.lowercased().contains(trimmed)
                    || entry.relativePath.lowercased().contains(trimmed)
                    || (d.source?.lowercased().contains(trimmed) ?? false)
                    || (d.code?.lowercased().contains(trimmed) ?? false)
                if !hit { return false }
            }
            return true
        }
    }

    static func groupByFile(_ entries: [WorkspaceDiagnosticEntry]) -> [DiagnosticFileGroup] {
        var map: [String: (url: URL, rel: String, list: [WorkspaceDiagnosticEntry])] = [:]
        for entry in entries {
            let key = entry.fileURL.standardized.path
            if var existing = map[key] {
                existing.list.append(entry)
                map[key] = existing
            } else {
                map[key] = (entry.fileURL, entry.relativePath, [entry])
            }
        }
        return map.values.map { item in
            let sortedEntries = item.list.sorted { lhs, rhs in
                if lhs.diagnostic.severity.rawValue != rhs.diagnostic.severity.rawValue {
                    return lhs.diagnostic.severity.rawValue < rhs.diagnostic.severity.rawValue
                }
                if lhs.diagnostic.range.start.line != rhs.diagnostic.range.start.line {
                    return lhs.diagnostic.range.start.line < rhs.diagnostic.range.start.line
                }
                return lhs.diagnostic.range.start.character < rhs.diagnostic.range.start.character
            }
            return DiagnosticFileGroup(fileURL: item.url, relativePath: item.rel, entries: sortedEntries)
        }
        .sorted { lhs, rhs in
            if (lhs.errorCount > 0) != (rhs.errorCount > 0) {
                return lhs.errorCount > 0
            }
            return lhs.relativePath.localizedCaseInsensitiveCompare(rhs.relativePath) == .orderedAscending
        }
    }
}

// MARK: - Grouped References & Navigation Locations

struct ReferenceFileGroup: Identifiable, Equatable, Sendable {
    var id: String { fileURL.standardized.path }
    let fileURL: URL
    let relativePath: String
    let entries: [WorkspaceReferenceEntry]
}

enum ReferencesGroupingEngine {
    static func groupByFile(_ entries: [WorkspaceReferenceEntry]) -> [ReferenceFileGroup] {
        var map: [String: (url: URL, rel: String, list: [WorkspaceReferenceEntry])] = [:]
        for entry in entries {
            let key = entry.fileURL.standardized.path
            if var existing = map[key] {
                existing.list.append(entry)
                map[key] = existing
            } else {
                map[key] = (entry.fileURL, entry.relativePath, [entry])
            }
        }
        return map.values.map { item in
            let sorted = item.list.sorted { lhs, rhs in
                if lhs.line != rhs.line { return lhs.line < rhs.line }
                return lhs.column < rhs.column
            }
            return ReferenceFileGroup(fileURL: item.url, relativePath: item.rel, entries: sorted)
        }
        .sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
    }
}

struct NavigationPreviewItem: Identifiable, Equatable, Sendable {
    var id: String { "\(fileURL.path):\(line):\(column)" }
    let fileURL: URL
    let relativePath: String
    let line: Int        // 1-based
    let column: Int      // 1-based
    let previewLine: String
    let contextLines: [String]
    let contextStartLine: Int
}

struct MultiLocationPickerState: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let kind: LSPNavigationKind
    let items: [NavigationPreviewItem]
    let originatingPane: EditorPane
    let originatingURL: URL?
    let originatingLine: Int
    let originatingColumn: Int
    let isPeekMode: Bool
    var source: NavigationResultSource = .lsp
}
