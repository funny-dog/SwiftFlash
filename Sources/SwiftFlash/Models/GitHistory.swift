import Foundation

struct HistoryCommit: Identifiable, Equatable, Sendable {
    let id: String
    let parents: [String]
    let author: String
    let date: Date
    let refs: String
    let subject: String
    var shortID: String { String(id.prefix(8)) }
}

struct HistoryLane: Equatable {
    struct Edge: Equatable {
        let from: Int
        let to: Int
    }
    let column: Int
    let incoming: Int
    let outgoing: [Edge]

    // Each live column names a parent we have not visited yet. Carry the frontier across pages.
    static func build(_ commits: [HistoryCommit], filtered: Bool) -> [HistoryLane] {
        var pending: [String] = []
        return commits.map { commit in
            if filtered { return HistoryLane(column: 0, incoming: 0, outgoing: []) }
            let column = pending.firstIndex(of: commit.id) ?? pending.count
            let before = pending
            if column < pending.count { pending.remove(at: column) }
            var index = column
            for parent in commit.parents where !pending.contains(parent) {
                pending.insert(parent, at: index)
                index += 1
            }
            let positions = Dictionary(uniqueKeysWithValues: pending.enumerated().map { ($1, $0) })
            var edges: [Edge] = []
            for (i, hash) in before.enumerated() where i != column {
                if let next = positions[hash] { edges.append(Edge(from: i, to: next)) }
            }
            for parent in commit.parents {
                if let next = positions[parent] { edges.append(Edge(from: column, to: next)) }
            }
            return HistoryLane(column: column, incoming: before.count, outgoing: edges)
        }
    }
}

enum GitHistoryScope: Equatable, Sendable {
    case repository
    case file(String)
    case commit(String)
    case selection(path: String, source: UUID, version: UInt64, range: NSRange)
}

enum HistoryFilter: String, CaseIterable, Sendable {
    case message, hash, author, path
}

enum HistoryFailure: String, Error {
    case unavailable, empty, untracked, binary, unmapped, limit, invalidHash, failed, stale, selectText
    var key: String { "git.timeline." + rawValue }
}

actor GitHistoryService {
    let repo: URL
    init(repo: URL) { self.repo = repo }

    static let pageSize = 80
    static let maxCommits = 2000
    static let maxBytes = 4 * 1024 * 1024

    private func run(_ args: [String], input: Data? = nil,
                     failure: HistoryFailure = .failed) throws -> ProcessRunResult {
        try Task.checkCancellation()
        let result = GitService.runGit(args, in: repo, literalPathspecs: true, stdinData: input,
                                       maxStdoutBytes: Self.maxBytes, timeoutSeconds: 10)
        try Task.checkCancellation()
        guard !result.timedOut else { throw HistoryFailure.failed }
        guard result.exitCode == 0 else { throw failure }
        guard result.stdoutData.count <= Self.maxBytes else { throw HistoryFailure.limit }
        return result
    }

    private func head() throws -> String {
        try run(["rev-parse", "--verify", "HEAD"], failure: .empty).stdout.trimmingCharacters(in: .newlines)
    }

    private func checkedBlob(_ path: String, at revision: String) throws -> Data {
        let data = try run(["cat-file", "blob", "\(revision):\(path)"], failure: .untracked).stdoutData
        guard !data.contains(0) else { throw HistoryFailure.binary }
        return data
    }

    // Git counts LF, while AppKit selections are half-open UTF-16 ranges.
    static func selectedLines(in text: String, range: NSRange) throws -> ClosedRange<Int> {
        let string = text as NSString
        guard range.length > 0, range.location >= 0, range.location < string.length,
              range.length <= string.length - range.location else { throw HistoryFailure.selectText }
        var start = 1, end = 1
        for (i, unit) in text.utf16.prefix(NSMaxRange(range) - 1).enumerated() where unit == 10 {
            if i < range.location { start += 1 }
            end += 1
        }
        return start...end
    }

    // Only map unchanged, unambiguous lines anchored at the start or end of the file.
    static func mappedRange(in text: String, head: Data, selection: NSRange) throws -> ClosedRange<Int> {
        let lines = try selectedLines(in: text, range: selection)
        guard text.utf8.count <= maxBytes else { throw HistoryFailure.limit }
        func split(_ data: Data) -> [Data.SubSequence] {
            data.split(separator: 10, omittingEmptySubsequences: false).map {
                $0.last == 13 ? $0.dropLast() : $0
            }
        }
        let old = split(head), current = split(Data(text.utf8))
        if old == current { return lines }
        let count = min(old.count, current.count)
        var prefix = 0, suffix = 0
        while prefix < count && old[prefix] == current[prefix] { prefix += 1 }
        while suffix < count && old[old.count - 1 - suffix] == current[current.count - 1 - suffix] { suffix += 1 }
        let fromStart = lines.upperBound <= prefix
        let fromEnd = lines.lowerBound > current.count - suffix
        guard fromStart || fromEnd else { throw HistoryFailure.unmapped }
        let delta = old.count - current.count
        if delta != 0 {
            // Repeated lines at an insertion/deletion boundary have no reliable ownership.
            let overlap = prefix + suffix - min(old.count, current.count)
            if overlap > 0 && (fromStart && lines.upperBound > prefix - overlap ||
                               fromEnd && lines.lowerBound <= current.count - suffix + overlap) {
                throw HistoryFailure.unmapped
            }
        }
        let offset = fromStart ? 0 : delta
        return (lines.lowerBound + offset)...(lines.upperBound + offset)
    }

    struct Page: Sendable {
        let head: String
        let commits: [HistoryCommit]
        let hasMore: Bool
        let selection: ClosedRange<Int>?
    }

    func page(scope: GitHistoryScope, text: String? = nil, filter: HistoryFilter = .message,
              query: String = "", skip: Int = 0, limit: Int = pageSize, expectedHead: String? = nil) async throws -> Page {
        let revision = try head()
        if let expectedHead, expectedHead != revision { throw HistoryFailure.stale }
        let count = min(max(1, limit), Self.pageSize)
        var args = ["log", "--no-color", "--no-show-signature", "--no-patch", "--decorate=short",
                    "--format=%H%x00%P%x00%an%x00%at%x00%D%x00%s", "-z", "--skip=\(skip)", "-n", "\(count + 1)"]
        var file: String?
        var selection: ClosedRange<Int>?
        switch scope {
        case .repository:
            if !query.isEmpty && filter == .hash {
                guard (4...64).contains(query.count), query.utf8.allSatisfy({ $0.isASCIIHex }) else {
                    throw HistoryFailure.invalidHash
                }
                let hash = try run(["rev-parse", "--verify", "\(query)^{commit}"], failure: .invalidHash)
                    .stdout.trimmingCharacters(in: .newlines)
                args += ["--no-walk", hash]
            } else {
                args += ["--all", "--topo-order", "HEAD"]
                if !query.isEmpty {
                    switch filter {
                    case .message: args += ["-i", "--fixed-strings", "--grep=\(query)"]
                    case .author: args += ["-i", "--fixed-strings", "--author=\(query)"]
                    case .path: file = query
                    case .hash: break
                    }
                }
            }
        case .file(let path):
            args += ["--follow", revision]
            file = path
        case .commit(let id):
            guard Self.isObjectID(id) else { throw HistoryFailure.invalidHash }
            args += ["--no-walk", id]
        case .selection(let path, _, _, let range):
            guard let text else { throw HistoryFailure.unmapped }
            let blob = try checkedBlob(path, at: revision)
            let span = try Self.mappedRange(in: text, head: blob, selection: range)
            selection = span
            args += ["-L\(span.lowerBound),\(span.upperBound):\(path)", revision]
        }
        if let file { args += ["--", file] }
        let data = try run(args).stdoutData
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        var result: [HistoryCommit] = []
        for i in stride(from: 0, to: fields.count - 1, by: 6) {
            guard i + 5 < fields.count else { throw HistoryFailure.failed }
            func field(_ n: Int) -> String { String(decoding: fields[i+n], as: UTF8.self) }
            let id = field(0)
            guard Self.isObjectID(id), let timestamp = TimeInterval(field(3)) else { throw HistoryFailure.failed }
            result.append(HistoryCommit(id: id, parents: field(1).split(separator: " ").map(String.init),
                author: field(2), date: Date(timeIntervalSince1970: timestamp), refs: field(4), subject: field(5)))
        }
        guard try head() == revision else { throw HistoryFailure.stale }
        return Page(head: revision, commits: Array(result.prefix(count)), hasMore: result.count > count, selection: selection)
    }

    private static func isObjectID(_ id: String) -> Bool {
        (id.count == 40 || id.count == 64) && id.utf8.allSatisfy(\.isASCIIHex)
    }

    private func show(_ id: String, options: [String], path: String? = nil) throws -> ProcessRunResult {
        guard Self.isObjectID(id) else { throw HistoryFailure.invalidHash }
        var args = ["-c", "core.quotePath=false", "show", "--no-color", "--no-show-signature", "--format=", "--first-parent",
                    "--root", "--no-renames", "--no-ext-diff", "--no-textconv"] + options + [id]
        if let path { args += ["--", path] }
        return try run(args)
    }

    func files(_ id: String) async throws -> [String] {
        try show(id, options: ["--name-only", "-z"]).stdoutData.split(separator: 0).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    func diff(_ id: String, path: String) async throws -> GitParsedDiffDocument {
        let output = try show(id, options: ["-p"], path: path)
        return GitService.parseSideBySideDiff(output.stdout, relativePath: path)
    }

    func blame(path: String, text: String, line: Int) async throws -> HistoryCommit? {
        guard line > 0, text.utf8.count <= Self.maxBytes else { throw HistoryFailure.limit }
        let revision = try head()
        _ = try checkedBlob(path, at: revision)
        let content = Data(text.utf8)
        guard !content.contains(0) else { throw HistoryFailure.binary }
        guard line <= content.lazy.filter({ $0 == 10 }).count + (content.last == 10 ? 0 : 1) else { return nil }
        let output = try run(["blame", "--line-porcelain", "--contents", "-", "-L\(line),\(line)", "--", path],
                             input: content).stdout
        guard try head() == revision else { throw HistoryFailure.stale }
        let rows = output.split(separator: "\n")
        guard let id = rows.first?.split(separator: " ").first.map(String.init), Self.isObjectID(id) else {
            throw HistoryFailure.failed
        }
        if id.allSatisfy({ $0 == "0" }) { return nil }
        func field(_ key: String) -> String {
            rows.first(where: { $0.hasPrefix(key) }).map { String($0.dropFirst(key.count)) } ?? ""
        }
        return HistoryCommit(id: id, parents: [], author: field("author "),
            date: Date(timeIntervalSince1970: TimeInterval(field("author-time ")) ?? 0),
            refs: "", subject: field("summary "))
    }
}

private extension UInt8 {
    var isASCIIHex: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}
