import Foundation

/// A snapshot is never a write authority for its source path.
struct RecoveryDraft: Codable, Sendable, Equatable {
    let title: String
    let path: String?
    let project: String?
    let text: String
    let language: String
    let encoding: UInt
    let date: Date
    var hadUTF8BOM: Bool? = nil
}

struct RecoveryStore: Sendable {
    let directory: URL
    let pid: Int32
    static let local = RecoveryStore(
        directory: (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("dev.swiftflash.ide/Recovery"),
        pid: ProcessInfo.processInfo.processIdentifier
    )

    func location(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(pid)-\(id.uuidString).draft")
    }

    func write(_ draft: RecoveryDraft, id: UUID) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let file = location(id)
        try JSONEncoder().encode(draft).write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func candidates() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard try directory.resourceValues(forKeys: keys).isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .filter { file in
                let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 1)
                guard file.pathExtension == "draft", parts.count == 2,
                      UUID(uuidString: String(parts[1])) != nil,
                      let owner = Int32(parts[0]), owner > 0, owner != pid,
                      kill(owner, 0) != 0, errno == ESRCH,
                      let info = try? file.resourceValues(forKeys: keys) else { return false }
                return info.isRegularFile == true && info.isSymbolicLink != true
            }.sorted { $0.path < $1.path }
    }

    static func read(_ file: URL) throws -> RecoveryDraft {
        try JSONDecoder().decode(RecoveryDraft.self, from: Data(contentsOf: file))
    }
}
