import Foundation

// MARK: - Project Task Detection

enum ProjectTaskKind: String, Equatable, Sendable {
    case run
    case test
    case build
    case custom
}

struct ProjectTask: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let command: String
    let kind: ProjectTaskKind
    let sourceLabel: String
    var executable: String? = nil
    var arguments: [String] = []
    var cwd: URL? = nil
    var env: [String: String] = [:]
    var usesShell: Bool = true
    var isCustom: Bool = false
}

struct SwiftPMTargetInfo: Equatable, Sendable {
    let name: String
    let type: String // "executable", "test", "regular", etc.
}

struct SwiftTestTargetDescriptor: Equatable, Sendable {
    let lineIndex: Int // 0-based
    let suiteName: String?
    let testName: String

    var filterExpression: String {
        if let suiteName, !suiteName.isEmpty {
            return "\(suiteName)/\(testName)"
        }
        return testName
    }

    var command: String {
        "swift test --filter \(ProjectTaskDetector.shellQuoted(filterExpression))"
    }

    var displayName: String {
        if let suiteName, !suiteName.isEmpty {
            return "\(suiteName).\(testName)"
        }
        return testName
    }
}

enum ProjectTaskDetector {
    static func parseSwiftPMDumpPackageJSON(_ data: Data) -> [SwiftPMTargetInfo] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTargets = obj["targets"] as? [[String: Any]] else {
            return []
        }
        var targets: [SwiftPMTargetInfo] = []
        for item in rawTargets {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let type = item["type"] as? String else {
                continue
            }
            if type == "executable" || type == "test" {
                targets.append(SwiftPMTargetInfo(name: name, type: type))
            }
        }
        return targets
    }

    static func tasks(fromSwiftPMTargets targets: [SwiftPMTargetInfo]) -> [ProjectTask] {
        var result: [ProjectTask] = []
        for target in targets {
            let safeArg = isSafeBareShellToken(target.name) ? target.name : shellQuoted(target.name)
            if target.type == "executable" {
                result.append(ProjectTask(
                    id: "spm-exec-\(target.name)",
                    name: "swift run \(target.name)",
                    command: "swift run \(safeArg)",
                    kind: .run,
                    sourceLabel: "SwiftPM Executable"
                ))
            } else if target.type == "test" {
                result.append(ProjectTask(
                    id: "spm-test-\(target.name)",
                    name: "swift test --filter \(target.name)",
                    command: "swift test --filter \(safeArg)",
                    kind: .test,
                    sourceLabel: "SwiftPM Test"
                ))
            }
        }
        return result
    }

    static func dumpSwiftPMTargets(in rootURL: URL) -> [SwiftPMTargetInfo] {
        guard FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("Package.swift").path),
              let swiftPath = LSPManager.findExecutableInCommonPaths("swift") else {
            return []
        }
        let res = ProcessRunner.run(
            executablePath: swiftPath,
            arguments: ["package", "dump-package"],
            currentDirectoryURL: rootURL,
            timeoutSeconds: 10
        )
        guard res.exitCode == 0, !res.stdoutData.isEmpty else { return [] }
        return parseSwiftPMDumpPackageJSON(res.stdoutData)
    }

    /// Detects XCTest (`func test...` inside an `XCTestCase` class) and Swift Testing (`@Test func ...`)
    /// functions along with their 0-based line numbers for Gutter run icons & Command Palette execution.
    private static let swiftTypeDeclRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:public|internal|private|fileprivate|open|final|indirect)\s+)*(?:class|struct|actor)\s+([A-Za-z_][A-Za-z0-9_]*)\b(.*)$"#
    )
    private static let swiftFuncDeclRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|open|static|class|override|nonisolated|mutating)\s+)*func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\("#
    )

    static func detectSwiftTests(in content: String, symbols: [LSPDocumentSymbol] = []) -> [SwiftTestTargetDescriptor] {
        _ = symbols
        let lines = content.components(separatedBy: "\n")
        var results: [SwiftTestTargetDescriptor] = []

        struct TypeScope {
            let name: String
            let isXCTestCase: Bool
            let entryDepth: Int
        }

        let typeDeclRegex: NSRegularExpression? = Self.swiftTypeDeclRegex
        let funcDeclRegex: NSRegularExpression? = Self.swiftFuncDeclRegex

        var braceDepth = 0
        var scopeStack: [TypeScope] = []
        var pendingAtTest = false
        var pendingAtTestLinesAgo = 0

        for (idx, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let nsLine = rawLine as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if trimmed.hasPrefix("@Test") && (trimmed == "@Test" || trimmed.hasPrefix("@Test(") || trimmed.hasPrefix("@Test ")) {
                pendingAtTest = true
                pendingAtTestLinesAgo = 0
            } else if pendingAtTest {
                pendingAtTestLinesAgo += 1
                if pendingAtTestLinesAgo > 3 && !trimmed.isEmpty && !trimmed.hasPrefix("@") {
                    pendingAtTest = false
                }
            }

            if let m = typeDeclRegex?.firstMatch(in: rawLine, range: fullRange),
               m.range(at: 1).location != NSNotFound {
                let name = nsLine.substring(with: m.range(at: 1))
                let rest = m.range(at: 2).location != NSNotFound ? nsLine.substring(with: m.range(at: 2)) : ""
                let isXC = rest.contains("XCTestCase") || name.hasSuffix("Tests")
                scopeStack.append(TypeScope(name: name, isXCTestCase: isXC, entryDepth: braceDepth))
            }

            if let m = funcDeclRegex?.firstMatch(in: rawLine, range: fullRange),
               m.range(at: 1).location != NSNotFound {
                let funcName = nsLine.substring(with: m.range(at: 1))
                let inlineAtTest = trimmed.contains("@Test")
                let currentScope = scopeStack.last
                if pendingAtTest || inlineAtTest {
                    results.append(SwiftTestTargetDescriptor(
                        lineIndex: idx,
                        suiteName: currentScope?.name,
                        testName: funcName
                    ))
                    pendingAtTest = false
                } else if let currentScope, currentScope.isXCTestCase, funcName.hasPrefix("test"), funcName.count > 4 {
                    results.append(SwiftTestTargetDescriptor(
                        lineIndex: idx,
                        suiteName: currentScope.name,
                        testName: funcName
                    ))
                }
            }

            // Track brace depth (ignoring simple string/line-comment tails)
            var inString = false
            var escaped = false
            let chars = Array(rawLine)
            var ci = 0
            while ci < chars.count {
                let ch = chars[ci]
                if escaped {
                    escaped = false
                    ci += 1
                    continue
                }
                if ch == "\\" && inString {
                    escaped = true
                    ci += 1
                    continue
                }
                if ch == "\"" {
                    inString.toggle()
                    ci += 1
                    continue
                }
                if !inString {
                    if ch == "/" && ci + 1 < chars.count && chars[ci + 1] == "/" {
                        break
                    }
                    if ch == "{" {
                        braceDepth += 1
                    } else if ch == "}" {
                        braceDepth = max(0, braceDepth - 1)
                        while let last = scopeStack.last, braceDepth <= last.entryDepth {
                            scopeStack.removeLast()
                        }
                    }
                }
                ci += 1
            }
        }

        return results
    }

    static func fileHasSwiftShebang(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 256),
              let text = String(data: head, encoding: .utf8) else {
            return false
        }
        return CodeLanguage.isSwiftShebang(in: text)
    }

    static func detectTasks(
        in rootURL: URL,
        activeFileURL: URL? = nil,
        swiftPMTargets: [SwiftPMTargetInfo] = []
    ) -> [ProjectTask] {
        let fm = FileManager.default
        var tasks: [ProjectTask] = []

        // 1. Swift Package Manager
        if fm.fileExists(atPath: rootURL.appendingPathComponent("Package.swift").path) {
            let targetTasks = Self.tasks(fromSwiftPMTargets: swiftPMTargets)
            tasks.append(contentsOf: targetTasks)
            tasks.append(ProjectTask(id: "spm-run", name: "swift run", command: "swift run", kind: .run, sourceLabel: "SwiftPM"))
            tasks.append(ProjectTask(id: "spm-test", name: "swift test", command: "swift test", kind: .test, sourceLabel: "SwiftPM"))
            tasks.append(ProjectTask(id: "spm-build", name: "swift build", command: "swift build", kind: .build, sourceLabel: "SwiftPM"))
        }

        // 2. Rust Cargo
        if fm.fileExists(atPath: rootURL.appendingPathComponent("Cargo.toml").path) {
            tasks.append(ProjectTask(id: "cargo-run", name: "cargo run", command: "cargo run", kind: .run, sourceLabel: "Cargo"))
            tasks.append(ProjectTask(id: "cargo-test", name: "cargo test", command: "cargo test", kind: .test, sourceLabel: "Cargo"))
            tasks.append(ProjectTask(id: "cargo-build", name: "cargo build", command: "cargo build", kind: .build, sourceLabel: "Cargo"))
        }

        // 3. Node.js / package.json
        let pkgJSONURL = rootURL.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: pkgJSONURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = obj["scripts"] as? [String: String] {
            let runner: String
            if fm.fileExists(atPath: rootURL.appendingPathComponent("pnpm-lock.yaml").path) {
                runner = "pnpm"
            } else if fm.fileExists(atPath: rootURL.appendingPathComponent("yarn.lock").path) {
                runner = "yarn"
            } else {
                runner = "npm run"
            }

            let orderedKeys = ["dev", "start", "test", "build", "lint"]
            let sortedScripts = scripts.keys.sorted { lhs, rhs in
                let li = orderedKeys.firstIndex(of: lhs) ?? Int.max
                let ri = orderedKeys.firstIndex(of: rhs) ?? Int.max
                if li != ri { return li < ri }
                return lhs < rhs
            }
            for scriptName in sortedScripts.prefix(6) {
                let kind: ProjectTaskKind
                if scriptName == "test" {
                    kind = .test
                } else if scriptName == "build" {
                    kind = .build
                } else {
                    kind = .run
                }
                let displayName = runner == "npm run" && scriptName == "test" ? "npm test" : "\(runner) \(scriptName)"
                let safeArg = isSafeBareShellToken(scriptName) ? scriptName : shellQuoted(scriptName)
                let cmd = runner == "npm run" && scriptName == "test" ? "npm test" : "\(runner) \(safeArg)"
                tasks.append(ProjectTask(
                    id: "node-\(scriptName)",
                    name: displayName,
                    command: cmd,
                    kind: kind,
                    sourceLabel: "package.json"
                ))
            }
        }

        // 4. Go Module
        if fm.fileExists(atPath: rootURL.appendingPathComponent("go.mod").path) {
            tasks.append(ProjectTask(id: "go-run", name: "go run .", command: "go run .", kind: .run, sourceLabel: "Go"))
            tasks.append(ProjectTask(id: "go-test", name: "go test ./...", command: "go test ./...", kind: .test, sourceLabel: "Go"))
            tasks.append(ProjectTask(id: "go-build", name: "go build ./...", command: "go build ./...", kind: .build, sourceLabel: "Go"))
        }

        // 5. Python
        let hasPyproject = fm.fileExists(atPath: rootURL.appendingPathComponent("pyproject.toml").path)
        let hasPytestIni = fm.fileExists(atPath: rootURL.appendingPathComponent("pytest.ini").path)
        let hasRequirements = fm.fileExists(atPath: rootURL.appendingPathComponent("requirements.txt").path)
        if hasPyproject || hasPytestIni || hasRequirements {
            tasks.append(ProjectTask(id: "py-test", name: "pytest", command: "pytest", kind: .test, sourceLabel: "Python"))
        }

        // 6. Makefile common targets
        let makefileURL = rootURL.appendingPathComponent("Makefile")
        if let makeText = try? String(contentsOf: makefileURL, encoding: .utf8) {
            for target in ["run", "test", "build"] {
                if makeText.range(of: "(?m)^\(target):", options: .regularExpression) != nil {
                    let kind: ProjectTaskKind = target == "test" ? .test : (target == "build" ? .build : .run)
                    tasks.append(ProjectTask(
                        id: "make-\(target)",
                        name: "make \(target)",
                        command: "make \(target)",
                        kind: kind,
                        sourceLabel: "Makefile"
                    ))
                }
            }
        }

        // 7. Active single-file execution option
        if let fileURL = activeFileURL {
            let escaped = shellQuoted(fileURL.path)
            switch fileURL.pathExtension.lowercased() {
            case "py":
                tasks.append(ProjectTask(
                    id: "file-python",
                    name: "python3 \(fileURL.lastPathComponent)",
                    command: "python3 \(escaped)",
                    kind: .run,
                    sourceLabel: fileURL.lastPathComponent
                ))
            case "swift":
                tasks.append(ProjectTask(
                    id: "file-swift",
                    name: "swift \(fileURL.lastPathComponent)",
                    command: "swift \(escaped)",
                    kind: .run,
                    sourceLabel: fileURL.lastPathComponent
                ))
            case "js", "mjs":
                tasks.append(ProjectTask(
                    id: "file-node",
                    name: "node \(fileURL.lastPathComponent)",
                    command: "node \(escaped)",
                    kind: .run,
                    sourceLabel: fileURL.lastPathComponent
                ))
            case "sh", "zsh", "bash":
                tasks.append(ProjectTask(
                    id: "file-shell",
                    name: "bash \(fileURL.lastPathComponent)",
                    command: "bash \(escaped)",
                    kind: .run,
                    sourceLabel: fileURL.lastPathComponent
                ))
            default:
                if fileHasSwiftShebang(fileURL) {
                    tasks.append(ProjectTask(
                        id: "file-swift-shebang",
                        name: "swift \(fileURL.lastPathComponent)",
                        command: "swift \(escaped)",
                        kind: .run,
                        sourceLabel: "Swift Script"
                    ))
                }
            }
        }

        return tasks
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isSafeBareShellToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        return token.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57)     // 0-9
                || (s.value >= 65 && s.value <= 90)  // A-Z
                || (s.value >= 97 && s.value <= 122) // a-z
                || s == "_" || s == "-" || s == "." || s == ":"
        }
    }
}

// MARK: - Compiler / Runtime Output Location Parser

struct ParsedOutputLocation: Equatable, Sendable {
    let url: URL
    let line: Int
    let column: Int?
}

enum OutputLocationParser {
    private struct PatternEntry: @unchecked Sendable {
        let regex: NSRegularExpression
        let fileGroup: Int
        let lineGroup: Int
        let colGroup: Int?
    }

    private static let patterns: [PatternEntry] = {
        var list: [PatternEntry] = []
        // 1. Python traceback: File "/path with spaces/中文.py", line 42
        if let r = try? NSRegularExpression(pattern: #"File "([^"]+)", line (\d+)"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: nil))
        }
        // 2. Node.js stack frame: at foo (/path/to/file.js:12:5) or at /path/to/file.ts:12:5
        if let r = try? NSRegularExpression(pattern: #"\(([^()]+):(\d+):(\d+)\)"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: 3))
        }
        // 3. Rust arrow: --> src/my file.rs:12:5
        if let r = try? NSRegularExpression(pattern: #"-->\s*(.+?):(\d+):(\d+)"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: 3))
        }
        // 4. TypeScript/MSBuild: src/my app.ts(12,5)
        if let r = try? NSRegularExpression(pattern: #"([^\(]+?)\((\d+),(\d+)\)"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: 3))
        }
        // 5. Generic path:line:col or path:line (supports spaces, CJK, and colons inside paths via lazy right-anchored match)
        if let r = try? NSRegularExpression(pattern: #"(?:^|\s)((?:/|\./|[A-Za-z0-9_\p{Han}]).*?):(\d+)(?::(\d+))?(?::|\s|$)"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: 3))
        }
        // 6. Strict compact path fallback
        if let r = try? NSRegularExpression(pattern: #"([A-Za-z0-9_./\-\p{Han}]+\.[A-Za-z0-9]+):(\d+)(?::(\d+))?"#) {
            list.append(PatternEntry(regex: r, fileGroup: 1, lineGroup: 2, colGroup: 3))
        }
        return list
    }()

    static func parseLocation(from rawLine: String, workspaceRoot: URL) -> ParsedOutputLocation? {
        let stripped = TaskOutputTextSanitizer.stripANSI(rawLine)
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nsLine = trimmed as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)

        for entry in patterns {
            let matches = entry.regex.matches(in: trimmed, range: fullRange)
            for match in matches {
                let rawPath = nsLine.substring(with: match.range(at: entry.fileGroup)).trimmingCharacters(in: .whitespaces)
                guard !rawPath.isEmpty else { continue }
                let lineStr = nsLine.substring(with: match.range(at: entry.lineGroup))
                guard let lineNum = Int(lineStr), lineNum > 0 else { continue }

                var colNum: Int? = nil
                if let cGroup = entry.colGroup,
                   cGroup < match.numberOfRanges,
                   match.range(at: cGroup).location != NSNotFound {
                    colNum = Int(nsLine.substring(with: match.range(at: cGroup)))
                }

                // Try candidate as-is and progressively trimmed left prefixes (handles "error: path:1:2" or prose prefixes).
                let candidates = candidatePaths(from: rawPath)
                for candidate in candidates {
                    let candidateURL: URL
                    if candidate.hasPrefix("/") {
                        candidateURL = URL(fileURLWithPath: candidate).standardized
                    } else {
                        candidateURL = workspaceRoot.appendingPathComponent(candidate).standardized
                    }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir), !isDir.boolValue {
                        return ParsedOutputLocation(url: candidateURL, line: lineNum, column: colNum)
                    }
                }
            }
        }
        return nil
    }

    private static func candidatePaths(from raw: String) -> [String] {
        var list = [raw]
        if let slashIdx = raw.firstIndex(of: "/") {
            let fromSlash = String(raw[slashIdx...])
            if fromSlash != raw {
                list.append(fromSlash)
            }
        }
        let parts = raw.split(separator: " ").map(String.init)
        if parts.count > 1 {
            for start in 1..<parts.count {
                list.append(parts[start...].joined(separator: " "))
            }
        }
        return list
    }
}

// MARK: - Task Runner State

struct TaskOutputLine: Identifiable, Equatable, Sendable {
    let id = UUID()
    let text: String
    let isError: Bool
    let severity: TaskOutputSeverity
    let location: ParsedOutputLocation?

    init(
        text: String,
        isError: Bool,
        severity: TaskOutputSeverity? = nil,
        location: ParsedOutputLocation?
    ) {
        self.text = text
        self.isError = isError
        self.severity = severity ?? TaskOutputTextSanitizer.classifySeverity(text: text, isStderr: isError)
        self.location = location
    }
}

@MainActor
final class TaskRunnerState: ObservableObject {
    nonisolated static let maxOutputLines = 2500

    @Published var detectedTasks: [ProjectTask] = []
    @Published var selectedTaskID: String?
    @Published var defaultRunTaskID: String?
    @Published var defaultTestTaskID: String?
    @Published var lastRunTask: ProjectTask?
    @Published var configErrors: [String] = []
    @Published var isRunning: Bool = false
    @Published var activeTaskName: String = ""
    @Published var activeTaskCwd: String = ""
    @Published var activeTaskStartTime: Date? = nil
    @Published var lastExitCode: Int32?
    @Published var outputLines: [TaskOutputLine] = []
    @Published var isOutputTruncated: Bool = false
    @Published var autoScrollEnabled: Bool = true
    @Published var outputSearchQuery: String = ""
    @Published private(set) var outputRevision: Int = 0

    var onTaskDiagnosticDetected: ((ParsedOutputLocation, String, LSPDiagnosticSeverity) -> Void)?
    var onClearTaskDiagnostics: (() -> Void)?

    private var activeProcess: Process?
    private var activeRunToken: UUID?
    private var swiftPMTargetsCache: [String: [SwiftPMTargetInfo]] = [:]
    private var manifestSnapshot: FileDiskSnapshot?
    private var swiftPMDumpTask: Task<Void, Never>?
    private var swiftPMDumpGeneration: UInt64 = 0
    private var activeRefreshRootKey: String = ""
    private var activeRefreshFilePath: String? = nil

    var selectedTask: ProjectTask? {
        if let selectedTaskID, let found = detectedTasks.first(where: { $0.id == selectedTaskID }) {
            return found
        }
        return detectedTasks.first
    }

    func refreshTasks(in rootURL: URL, activeFileURL: URL?, hasWorkspaceOpen: Bool, userDefaults: UserDefaults = .standard) {
        guard hasWorkspaceOpen else {
            swiftPMDumpTask?.cancel()
            swiftPMDumpTask = nil
            swiftPMDumpGeneration &+= 1
            activeRefreshRootKey = ""
            activeRefreshFilePath = nil
            detectedTasks = []
            configErrors = []
            selectedTaskID = nil
            defaultRunTaskID = nil
            defaultTestTaskID = nil
            return
        }
        let rootKey = rootURL.standardized.path
        let filePath = activeFileURL?.standardized.path
        let manifest = FileDiskSnapshot.capture(at: rootURL.appendingPathComponent("Package.swift"))
        if activeRefreshRootKey != rootKey || manifest != manifestSnapshot {
            manifestSnapshot = manifest
            swiftPMTargetsCache.removeAll()
            swiftPMDumpTask?.cancel()
            swiftPMDumpTask = nil
            swiftPMDumpGeneration &+= 1
            defaultRunTaskID = ProjectTaskPreferencesStore.loadDefaultRunTaskID(for: rootURL, userDefaults: userDefaults)
            defaultTestTaskID = ProjectTaskPreferencesStore.loadDefaultTestTaskID(for: rootURL, userDefaults: userDefaults)
        }
        activeRefreshRootKey = rootKey
        activeRefreshFilePath = filePath

        let cachedTargets = swiftPMTargetsCache[rootKey] ?? []
        let autoTasks = ProjectTaskDetector.detectTasks(
            in: rootURL,
            activeFileURL: activeFileURL,
            swiftPMTargets: cachedTargets
        )
        let customResult = CustomTaskLoader.loadCustomTasks(in: rootURL, activeFileURL: activeFileURL)
        configErrors = customResult.errors
        let tasks = customResult.tasks + autoTasks
        detectedTasks = tasks
        if let current = selectedTaskID, tasks.contains(where: { $0.id == current }) {
            // Keep existing selection
        } else if let defRun = defaultRunTaskID, tasks.contains(where: { $0.id == defRun }) {
            selectedTaskID = defRun
        } else {
            selectedTaskID = tasks.first(where: { $0.kind == .run })?.id ?? tasks.first?.id
        }

        if manifest != nil && swiftPMTargetsCache[rootKey] == nil && swiftPMDumpTask == nil {
            swiftPMDumpGeneration &+= 1
            let expectedGen = swiftPMDumpGeneration
            let capturedRoot = rootURL.standardized
            swiftPMDumpTask = Task.detached(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                let dumped = ProjectTaskDetector.dumpSwiftPMTargets(in: capturedRoot)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self,
                          self.activeRefreshRootKey == rootKey,
                          self.swiftPMDumpGeneration == expectedGen else { return }
                    self.swiftPMDumpTask = nil
                    self.swiftPMTargetsCache[rootKey] = dumped
                    guard !dumped.isEmpty else { return }
                    let currentFileURL = self.activeRefreshFilePath.map { URL(fileURLWithPath: $0).standardized }
                    let autoMerged = ProjectTaskDetector.detectTasks(
                        in: capturedRoot,
                        activeFileURL: currentFileURL,
                        swiftPMTargets: dumped
                    )
                    let customLatest = CustomTaskLoader.loadCustomTasks(in: capturedRoot, activeFileURL: currentFileURL)
                    self.configErrors = customLatest.errors
                    let merged = customLatest.tasks + autoMerged
                    self.detectedTasks = merged
                    if let current = self.selectedTaskID, merged.contains(where: { $0.id == current }) {
                        return
                    }
                    self.selectedTaskID = merged.first(where: { $0.kind == .run })?.id ?? merged.first?.id
                }
            }
        }
    }

    func setDefaultTask(_ task: ProjectTask, forKind kind: ProjectTaskKind, in rootURL: URL, userDefaults: UserDefaults = .standard) {
        if kind == .run {
            defaultRunTaskID = task.id
            selectedTaskID = task.id
            ProjectTaskPreferencesStore.saveDefaultRunTaskID(task.id, for: rootURL, userDefaults: userDefaults)
        } else if kind == .test {
            defaultTestTaskID = task.id
            ProjectTaskPreferencesStore.saveDefaultTestTaskID(task.id, for: rootURL, userDefaults: userDefaults)
        }
    }

    func defaultTask(for kind: ProjectTaskKind) -> ProjectTask? {
        let preferred = kind == .test ? defaultTestTaskID : (kind == .run ? defaultRunTaskID : nil)
        if let preferred, let match = detectedTasks.first(where: { $0.id == preferred && (kind != .test || $0.kind == .test) }) { return match }
        if kind == .run, let selectedTask { return selectedTask }
        return detectedTasks.first { $0.kind == kind }
    }

    @discardableResult
    func runDefault(kind: ProjectTaskKind, in workspaceRoot: URL, activeFileURL: URL?) -> Bool {
        guard let task = defaultTask(for: kind), !task.isCustom else { return false }
        run(task: task, in: workspaceRoot)
        return true
    }

    func resetProject() {
        stop()
        clear()
        lastRunTask = nil
        activeTaskName = ""
        activeTaskCwd = ""
        activeTaskStartTime = nil
        outputSearchQuery = ""
        selectedTaskID = nil
        swiftPMDumpTask?.cancel()
        swiftPMDumpTask = nil
        swiftPMDumpGeneration &+= 1
        activeRefreshRootKey = ""
        activeRefreshFilePath = nil
        manifestSnapshot = nil
        swiftPMTargetsCache.removeAll()
    }

    func rerunLastTask(in workspaceRoot: URL) -> Bool {
        guard let task = lastRunTask ?? selectedTask, !task.isCustom else { return false }
        run(task: task, in: workspaceRoot)
        return true
    }

    func run(task: ProjectTask, in workspaceRoot: URL) {
        if isRunning {
            stop()
        }

        let runToken = UUID()
        activeRunToken = runToken
        selectedTaskID = task.id
        lastRunTask = task
        isRunning = true
        isOutputTruncated = false
        activeTaskName = task.name
        let effectiveCwd = (task.cwd ?? workspaceRoot).standardized
        activeTaskCwd = effectiveCwd.path
        activeTaskStartTime = Date()
        lastExitCode = nil
        onClearTaskDiagnostics?()
        outputLines = [
            TaskOutputLine(text: "$ \(task.command)", isError: false, severity: .stdout, location: nil)
        ]
        outputRevision &+= 1

        let root = effectiveCwd
        let capturedTask = task
        Task.detached(priority: .userInitiated) { [weak self] in
            let owner: @Sendable () -> TaskRunnerState? = { [weak self] in self }
            let proc = Process()
            if capturedTask.usesShell {
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-l", "-c", capturedTask.command]
            } else {
                let rawExec = capturedTask.executable ?? capturedTask.command
                let execPath: String
                if rawExec.hasPrefix("/") {
                    execPath = rawExec
                } else {
                    execPath = LSPManager.findExecutableInCommonPaths(rawExec) ?? "/usr/bin/env"
                }
                proc.executableURL = URL(fileURLWithPath: execPath)
                if execPath == "/usr/bin/env" && !rawExec.hasPrefix("/") {
                    proc.arguments = [rawExec] + capturedTask.arguments
                } else {
                    proc.arguments = capturedTask.arguments
                }
            }
            proc.currentDirectoryURL = root
            proc.environment = ToolchainEnvironment.augmentedEnvironment(extraVariables: capturedTask.env)

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            final class BatchStreamState: @unchecked Sendable {
                private let lock = NSLock()
                private var outDecoder = IncrementalLineDecoder()
                private var errDecoder = IncrementalLineDecoder()
                private var pendingUILines: [TaskOutputLine] = []
                private var flushScheduled = false
                private var truncated = false

                func didTruncate() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return truncated
                }

                func consume(_ data: Data, isError: Bool, root: URL, scheduleFlush: @escaping @Sendable () -> Void) {
                    lock.lock()
                    let rawLines = isError ? errDecoder.append(data) : outDecoder.append(data)
                    lock.unlock()
                    guard !rawLines.isEmpty else { return }
                    let parsed = rawLines.map { raw in
                        let clean = TaskOutputTextSanitizer.stripANSI(raw)
                        return TaskOutputLine(
                            text: clean,
                            isError: isError,
                            severity: TaskOutputTextSanitizer.classifySeverity(text: clean, isStderr: isError),
                            location: OutputLocationParser.parseLocation(from: clean, workspaceRoot: root)
                        )
                    }
                    lock.lock()
                    pendingUILines.append(contentsOf: parsed)
                    if pendingUILines.count > TaskRunnerState.maxOutputLines {
                        truncated = true
                        pendingUILines.removeFirst(pendingUILines.count - TaskRunnerState.maxOutputLines)
                    }
                    let shouldSchedule = !flushScheduled
                    if shouldSchedule { flushScheduled = true }
                    lock.unlock()
                    if shouldSchedule {
                        scheduleFlush()
                    }
                }

                func takePendingLines() -> [TaskOutputLine] {
                    lock.lock()
                    let batch = pendingUILines
                    pendingUILines.removeAll(keepingCapacity: true)
                    flushScheduled = false
                    lock.unlock()
                    return batch
                }

                func flushRemaining(root: URL) -> [TaskOutputLine] {
                    lock.lock()
                    let outTail = outDecoder.flush()
                    let errTail = errDecoder.flush()
                    var batch = pendingUILines
                    pendingUILines.removeAll(keepingCapacity: false)
                    flushScheduled = false
                    lock.unlock()

                    for raw in outTail {
                        let clean = TaskOutputTextSanitizer.stripANSI(raw)
                        batch.append(TaskOutputLine(
                            text: clean,
                            isError: false,
                            severity: TaskOutputTextSanitizer.classifySeverity(text: clean, isStderr: false),
                            location: OutputLocationParser.parseLocation(from: clean, workspaceRoot: root)
                        ))
                    }
                    for raw in errTail {
                        let clean = TaskOutputTextSanitizer.stripANSI(raw)
                        batch.append(TaskOutputLine(
                            text: clean,
                            isError: true,
                            severity: TaskOutputTextSanitizer.classifySeverity(text: clean, isStderr: true),
                            location: OutputLocationParser.parseLocation(from: clean, workspaceRoot: root)
                        ))
                    }
                    return batch
                }
            }

            let streamState = BatchStreamState()
            let scheduleBatchedFlush: @Sendable () -> Void = {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.04) {
                    Task { @MainActor in
                        // Drain on the consumer so only one main-queue flush can be pending.
                        guard let runner = owner(), runner.activeRunToken == runToken else { return }
                        let batch = streamState.takePendingLines()
                        if streamState.didTruncate() { runner.isOutputTruncated = true }
                        runner.appendLines(batch, for: runToken)
                    }
                }
            }

            let shouldProceed = await MainActor.run { () -> Bool in
                guard let strongSelf = owner(), strongSelf.activeRunToken == runToken else {
                    return false
                }
                strongSelf.activeProcess = proc
                return true
            }
            guard shouldProceed else { return }

            let outReadHandle = outPipe.fileHandleForReading
            let errReadHandle = errPipe.fileHandleForReading

            let launchError: Error? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let readGroup = DispatchGroup()
                    do {
                        try proc.run()
                        // Stop can win between token validation and Process.run().
                        Task { @MainActor in
                            if owner()?.activeRunToken != runToken, proc.isRunning {
                                ProcessRunner.terminateProcessTree(rootPID: proc.processIdentifier)
                            }
                        }
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()

                        readGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            defer { readGroup.leave() }
                            while let chunk = try? outReadHandle.read(upToCount: 16_384), !chunk.isEmpty {
                                streamState.consume(chunk, isError: false, root: root, scheduleFlush: scheduleBatchedFlush)
                            }
                        }

                        readGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            defer { readGroup.leave() }
                            while let chunk = try? errReadHandle.read(upToCount: 16_384), !chunk.isEmpty {
                                streamState.consume(chunk, isError: true, root: root, scheduleFlush: scheduleBatchedFlush)
                            }
                        }

                        proc.waitUntilExit()
                        _ = readGroup.wait(timeout: .now() + 2.0)
                        continuation.resume(returning: nil)
                    } catch {
                        continuation.resume(returning: error)
                    }
                }
            }

            if let launchError {
                try? outReadHandle.close()
                try? errReadHandle.close()
                let errLine = TaskOutputLine(text: launchError.localizedDescription, isError: true, location: nil)
                await MainActor.run {
                    guard let strongSelf = owner(), strongSelf.activeRunToken == runToken else { return }
                    strongSelf.isRunning = false
                    strongSelf.activeProcess = nil
                    strongSelf.lastExitCode = -1
                    strongSelf.appendLines([errLine], for: runToken)
                }
                return
            }

            try? outReadHandle.close()
            try? errReadHandle.close()

            let finalBatch = streamState.flushRemaining(root: root)
            if !finalBatch.isEmpty {
                await MainActor.run {
                    owner()?.appendLines(finalBatch, for: runToken)
                }
            }

            let status = proc.terminationStatus
            await MainActor.run {
                guard let strongSelf = owner(), strongSelf.activeRunToken == runToken else { return }
                strongSelf.isRunning = false
                strongSelf.activeProcess = nil
                if streamState.didTruncate() { strongSelf.isOutputTruncated = true }
                strongSelf.lastExitCode = status
                strongSelf.appendLines(
                    [TaskOutputLine(
                        text: L10n("runner.exitCodeFormat", Int(status)),
                        isError: status != 0,
                        location: nil
                    )],
                    for: runToken
                )
            }
        }
    }

    func stop() {
        activeRunToken = nil
        if let proc = activeProcess, proc.isRunning {
            ProcessRunner.terminateProcessTree(rootPID: proc.processIdentifier)
        }
        activeProcess = nil
        isRunning = false
    }

    func clear() {
        outputLines.removeAll()
        isOutputTruncated = false
        lastExitCode = nil
        onClearTaskDiagnostics?()
        outputRevision &+= 1
    }

    func showExternalOutput(
        title: String,
        stdout: String,
        stderr: String,
        exitCode: Int32,
        workspaceRoot: URL
    ) {
        var appended: [TaskOutputLine] = [
            TaskOutputLine(text: "▸ \(title)", isError: false, location: nil)
        ]

        if !stdout.isEmpty {
            let lines = stdout.components(separatedBy: .newlines)
            let trimmed = lines.last == "" ? Array(lines.dropLast()) : lines
            for line in trimmed {
                appended.append(
                    TaskOutputLine(
                        text: line,
                        isError: false,
                        location: OutputLocationParser.parseLocation(from: line, workspaceRoot: workspaceRoot)
                    )
                )
            }
        }

        if !stderr.isEmpty {
            let lines = stderr.components(separatedBy: .newlines)
            let trimmed = lines.last == "" ? Array(lines.dropLast()) : lines
            for line in trimmed {
                appended.append(
                    TaskOutputLine(
                        text: line,
                        isError: true,
                        location: OutputLocationParser.parseLocation(from: line, workspaceRoot: workspaceRoot)
                    )
                )
            }
        }

        appended.append(
            TaskOutputLine(
                text: L10n("runner.exitCodeFormat", Int(exitCode)),
                isError: exitCode != 0,
                location: nil
            )
        )

        outputLines.append(contentsOf: appended)
        if outputLines.count > 2500 {
            outputLines.removeFirst(outputLines.count - 2500)
        }
        lastExitCode = exitCode
        outputRevision &+= 1
    }

    private func appendLines(_ newLines: [TaskOutputLine], for runToken: UUID) {
        guard activeRunToken == runToken, !newLines.isEmpty else { return }
        for line in newLines {
            if let loc = line.location, (line.severity == .error || line.severity == .warning) {
                onTaskDiagnosticDetected?(loc, line.text, line.severity == .error ? .error : .warning)
            }
        }
        outputLines.append(contentsOf: newLines)
        if outputLines.count > Self.maxOutputLines {
            outputLines.removeFirst(outputLines.count - Self.maxOutputLines)
            isOutputTruncated = true
        }
        outputRevision &+= 1
    }
}
