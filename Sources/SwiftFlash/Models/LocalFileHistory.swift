import Foundation
import CryptoKit

/// Only the serial writer touches the index. Snapshot contents stay on disk until selected.
final class LocalFileHistory: @unchecked Sendable {
    static let shared = LocalFileHistory(directory: RecoveryStore.local.directory
        .deletingLastPathComponent().appendingPathComponent("History", isDirectory: true))

    struct Entry: Identifiable, Sendable {
        let id: String
        let date: Date
        let size: Int
    }

    private let directory: URL
    private let budget: Int
    private let writer = DispatchQueue(label: "dev.swiftflash.history", qos: .utility)
    private var entries: [Entry] = []
    private var used = 0
    private var loaded = false

    init(directory: URL, budget: Int = 200 * 1024 * 1024) {
        self.directory = directory
        self.budget = budget
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func key(for url: URL) -> String? {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        for path in [url, target] {
            guard path.isFileURL, !CommitMessageGenerator.isSensitiveUntrackedPath(path.path),
                  !path.pathComponents.contains(where: { [".ssh", ".aws", ".gnupg", ".kube"].contains($0.lowercased()) })
            else { return nil }
        }
        guard !target.path.hasPrefix(directory.resolvingSymlinksInPath().path + "/"),
              (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 <= DocumentPolicy.byteLimit
        else { return nil }
        return Self.digest(Data(target.path.utf8)) + "."
    }

    private func metadata(_ file: URL) throws -> Entry? {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
            .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let date = info.contentModificationDate,
              let bytes = info.fileSize, bytes <= DocumentPolicy.byteLimit else { return nil }
        return Entry(id: file.lastPathComponent, date: date, size: max(4096, bytes, info.totalFileAllocatedSize ?? 0))
    }

    private func prepare() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            loaded = false
        }
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if !loaded {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            entries = try files.filter {
                $0.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}\.[0-9a-f]{64}\.snapshot/) != nil
            }.compactMap(metadata).sorted { $0.date < $1.date }
            used = entries.reduce(0) { $0 + $1.size }
            loaded = true
        }
        try trim()
    }

    private func trim() throws {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        var count = 0
        for entry in entries {
            guard used > budget || entry.date < cutoff else { break }
            try remove(entry)
            count += 1
        }
        entries.removeFirst(count)
    }

    private func remove(_ entry: Entry) throws {
        let file = directory.appendingPathComponent(entry.id)
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            loaded = false
            throw error
        }
        used -= entry.size
    }

    func capture(_ text: String, for url: URL) {
        writer.async { [self] in
            guard text.utf8.count <= DocumentPolicy.byteLimit, let key = key(for: url) else { return }
            do {
                try prepare()
                let data = Data(text.utf8)
                let name = key + Self.digest(data) + ".snapshot"
                guard !entries.contains(where: { $0.id == name }) else { return }
                let file = directory.appendingPathComponent(name)
                try data.write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                guard let entry = try metadata(file) else { throw CocoaError(.fileWriteUnknown) }
                entries.append(entry)
                used += entry.size
                let older = entries.indices.filter { entries[$0].id.hasPrefix(key) }.dropLast(20)
                for index in older.reversed() {
                    try remove(entries[index])
                    entries.remove(at: index)
                }
                try trim()
            } catch {
                loaded = false
                NSLog("SwiftFlash local history write failed (%ld)", (error as NSError).code)
            }
        }
    }

    func versions(for url: URL) async throws -> [Entry] {
        try await withCheckedThrowingContinuation { continuation in
            writer.async { [self] in
                continuation.resume(with: Result {
                    guard let key = key(for: url) else { throw CocoaError(.fileReadNoPermission) }
                    try prepare()
                    return entries.reversed().filter { $0.id.hasPrefix(key) }
                })
            }
        }
    }

    func read(_ entry: Entry, for url: URL) throws -> String {
        let file = directory.appendingPathComponent(entry.id)
        guard let key = key(for: url), entry.id.hasPrefix(key), file.lastPathComponent == entry.id,
              try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              try metadata(file) != nil else { throw CocoaError(.fileReadNoPermission) }
        let data = try Data(contentsOf: file)
        guard key + Self.digest(data) + ".snapshot" == entry.id else { throw CocoaError(.fileReadCorruptFile) }
        return String(decoding: data, as: UTF8.self)
    }

    struct Preview: Sendable {
        let id: String
        let text: String
        let lines: [String]
        let identical: Bool
        let truncated: Bool
    }

    func preview(_ entry: Entry, for target: HistoryTarget) async throws -> Preview {
        let text = try read(entry, for: target.url)
        if DocumentPolicy.identical(text, target.text) {
            return Preview(id: entry.id, text: text, lines: [], identical: true, truncated: false)
        }
        let limit = 256 * 1024
        let result = ProcessRunner.run(executablePath: "/usr/bin/diff",
            arguments: ["-u", "-L", "current", "-L", "snapshot", "-", directory.appendingPathComponent(entry.id).path],
            stdinData: Data(target.text.utf8), maxStdoutBytes: limit, timeoutSeconds: 3)
        guard result.exitCode == 1 else { throw CocoaError(.fileReadUnknown) }
        let output = String(decoding: result.stdoutData.prefix(limit), as: UTF8.self)
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst(2)
        var truncated = result.stdoutData.count > limit || lines.count > 2000
        let visible = lines.prefix(2000).map { line in
            guard line.utf8.count > 4096 else { return String(line) }
            truncated = true
            return String(decoding: line.utf8.prefix(4096), as: UTF8.self) + "…"
        }
        return Preview(id: entry.id, text: text, lines: visible, identical: false, truncated: truncated)
    }

    func flush() { writer.sync {} }
}

struct HistoryTarget: Identifiable, Sendable {
    let id: UUID
    let url: URL
    let text: String
}

extension WorkspaceState {
    func captureClosingHistory(_ tabs: [EditorTab]) {
        for tab in tabs where tab.pendingSavedHistory {
            if let url = tab.url { fileHistory?.capture(tab.savedContent, for: url) }
        }
    }

    func showFileHistory(for tab: EditorTab?) {
        guard let tab, let url = tab.url, tab.virtualKey == nil, fileHistory != nil else { return }
        if focusedTabID != tab.id {
            let pane: EditorPane = isSplitEditorActive && secondaryTabID == tab.id ? .secondary : .primary
            selectTab(id: tab.id, in: pane)
        }
        historyTab = HistoryTarget(id: tab.id, url: url, text: tab.content)
    }

    func restoreHistory(_ text: String, to target: HistoryTarget) -> Bool {
        guard !isTornDown, let tab = focusedTab, tab.id == target.id, tab.url == target.url,
              tab.virtualKey == nil, !tab.isReadOnlyOnDisk, !tab.isDeletedOnDisk, !tab.hasExternalConflict,
              DocumentPolicy.identical(tab.content, target.text), !DocumentPolicy.identical(tab.content, text)
        else { return false }
        fileHistory?.capture(tab.content, for: target.url)
        if handlers(for: focusedEditorPane)?.applySaveCleanup?(tab.id, text) != true {
            updateTabContent(tabID: tab.id, newContent: text, sourcePane: focusedEditorPane)
            if let index = openTabs.firstIndex(where: { $0.id == tab.id }) {
                openTabs[index].externalReloadRevision += 1
            }
        }
        return DocumentPolicy.identical(tab.content, text)
    }
}
