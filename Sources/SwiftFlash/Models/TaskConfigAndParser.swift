import AppKit
import CryptoKit
import Foundation

// MARK: - D2: .swiftflash/tasks.json Custom Task Config

struct CustomTaskFile: Codable, Sendable {
    let version: Int?
    let tasks: [CustomTaskDefinition]?
}

struct CustomTaskDefinition: Codable, Sendable {
    let label: String?
    let type: String?
    let command: String?
    let args: [String]?
    let cwd: String?
    let env: [String: String]?
    let group: String?
}

struct LoadedProjectTasksResult: Sendable {
    let tasks: [ProjectTask]
    let errors: [String]
}

enum CustomTaskLoader {
    private static let sensitiveEnvMarkers = [
        "TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "APIKEY",
        "PRIVATE_KEY", "ACCESS_KEY", "CREDENTIAL", "AUTH", "COOKIE", "SESSION"
    ]

    static func isSensitiveEnvKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        return sensitiveEnvMarkers.contains { upper.contains($0) }
    }

    static func redactedEnvDisplay(_ env: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (k, v) in env {
            result[k] = isSensitiveEnvKey(k) ? "••••••" : v
        }
        return result
    }

    static func substituteVariables(
        in raw: String,
        workspaceFolder: URL,
        activeFileURL: URL?
    ) -> String {
        var result = raw.replacingOccurrences(of: "${workspaceFolder}", with: workspaceFolder.standardized.path)
        if let file = activeFileURL?.standardized {
            result = result.replacingOccurrences(of: "${file}", with: file.path)
            result = result.replacingOccurrences(of: "${fileDirname}", with: file.deletingLastPathComponent().path)
            result = result.replacingOccurrences(of: "${fileBasename}", with: file.lastPathComponent)
            result = result.replacingOccurrences(of: "${fileBasenameNoExtension}", with: file.deletingPathExtension().lastPathComponent)
        }
        return result
    }

    static func loadCustomTasks(
        in workspaceRoot: URL,
        activeFileURL: URL? = nil
    ) -> LoadedProjectTasksResult {
        let configURL = workspaceRoot
            .appendingPathComponent(".swiftflash", isDirectory: true)
            .appendingPathComponent("tasks.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return LoadedProjectTasksResult(tasks: [], errors: [])
        }
        guard let info = try? configURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: configURL) else {
            return LoadedProjectTasksResult(tasks: [], errors: ["Failed to read .swiftflash/tasks.json"])
        }
        return parseCustomTasksJSON(data, workspaceRoot: workspaceRoot, activeFileURL: activeFileURL)
    }

    static func parseCustomTasksJSON(
        _ data: Data,
        workspaceRoot: URL,
        activeFileURL: URL? = nil
    ) -> LoadedProjectTasksResult {
        var tasks: [ProjectTask] = []
        var errors: [String] = []

        let decoded: CustomTaskFile
        do {
            decoded = try JSONDecoder().decode(CustomTaskFile.self, from: data)
        } catch {
            return LoadedProjectTasksResult(
                tasks: [],
                errors: ["Invalid .swiftflash/tasks.json: \(error.localizedDescription)"]
            )
        }

        if let ver = decoded.version, ver != 1 {
            return LoadedProjectTasksResult(tasks: [], errors: ["Unsupported tasks.json version \(ver) (expected 1)"])
        }

        guard let defs = decoded.tasks else {
            errors.append("Missing 'tasks' array in .swiftflash/tasks.json")
            return LoadedProjectTasksResult(tasks: [], errors: errors)
        }

        for (idx, def) in defs.enumerated() {
            let label = def.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !label.isEmpty else {
                errors.append("Task #\(idx + 1): missing 'label'")
                continue
            }
            let rawCommand = def.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawCommand.isEmpty else {
                errors.append("Task '\(label)': missing 'command'")
                continue
            }

            let rawType = (def.type ?? "process").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let usesShell: Bool
            switch rawType {
            case "process", "":
                usesShell = false
            case "shell":
                usesShell = true
            default:
                errors.append("Task '\(label)': invalid type '\(rawType)' (expected 'process' or 'shell')")
                continue
            }

            let kind: ProjectTaskKind
            switch (def.group ?? "custom").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "run": kind = .run
            case "build": kind = .build
            case "test": kind = .test
            case "custom", "": kind = .custom
            default:
                errors.append("Task '\(label)': unknown group '\(def.group ?? "")', defaulting to 'custom'")
                kind = .custom
            }

            let resolvedCmd = substituteVariables(in: rawCommand, workspaceFolder: workspaceRoot, activeFileURL: activeFileURL)
            let resolvedArgs = (def.args ?? []).map {
                substituteVariables(in: $0, workspaceFolder: workspaceRoot, activeFileURL: activeFileURL)
            }
            let resolvedCwd: URL
            if let rawCwd = def.cwd, !rawCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let substituted = substituteVariables(in: rawCwd, workspaceFolder: workspaceRoot, activeFileURL: activeFileURL)
                if substituted.hasPrefix("/") {
                    resolvedCwd = URL(fileURLWithPath: substituted).standardized
                } else {
                    resolvedCwd = workspaceRoot.appendingPathComponent(substituted).standardized
                }
            } else {
                resolvedCwd = workspaceRoot.standardized
            }

            var resolvedEnv: [String: String] = [:]
            if let env = def.env {
                for (k, v) in env {
                    resolvedEnv[k] = substituteVariables(in: v, workspaceFolder: workspaceRoot, activeFileURL: activeFileURL)
                }
            }

            let displayCmd: String
            if usesShell {
                displayCmd = resolvedCmd
            } else if resolvedArgs.isEmpty {
                displayCmd = resolvedCmd
            } else {
                let quotedArgs = resolvedArgs.map {
                    $0.contains(" ") || $0.contains("'") ? ProjectTaskDetector.shellQuoted($0) : $0
                }
                displayCmd = ([resolvedCmd] + quotedArgs).joined(separator: " ")
            }

            tasks.append(ProjectTask(
                id: "custom-\(idx)-\(label)",
                name: label,
                command: displayCmd,
                kind: kind,
                sourceLabel: ".swiftflash/tasks.json",
                executable: resolvedCmd,
                arguments: resolvedArgs,
                cwd: resolvedCwd,
                env: resolvedEnv,
                usesShell: usesShell,
                isCustom: true
            ))
        }

        return LoadedProjectTasksResult(tasks: tasks, errors: errors)
    }
}

// MARK: - Project Trust Store for Untrusted Custom Tasks

enum ProjectTaskTrustStore {
    private static let keyPrefix = "swiftflash.trustedTasks.v1."

    private static func key(for rootURL: URL) -> String {
        let digest = SHA256.hash(data: Data(rootURL.standardized.path.utf8))
        return keyPrefix + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func commandFingerprint(for task: ProjectTask) -> String {
        // Length-prefix each component to keep argument boundaries unambiguous.
        var hash = SHA256()
        func append(_ value: String) {
            hash.update(data: Data("\(value.utf8.count):".utf8))
            hash.update(data: Data(value.utf8))
        }
        append(task.usesShell ? "shell" : "proc")
        append(task.executable ?? "")
        append(task.command)
        append(task.cwd?.resolvingSymlinksInPath().path ?? "")
        append(String(task.arguments.count))
        task.arguments.forEach(append)
        for key in task.env.keys.sorted() {
            append(key)
            append(task.env[key] ?? "")
        }
        let digest = hash.finalize()
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func isTrusted(task: ProjectTask, in rootURL: URL, userDefaults: UserDefaults) -> Bool {
        guard task.isCustom else { return true }
        let saved = Set(userDefaults.stringArray(forKey: key(for: rootURL)) ?? [])
        return saved.contains(commandFingerprint(for: task))
    }

    static func markTrusted(task: ProjectTask, in rootURL: URL, userDefaults: UserDefaults) {
        var saved = Set(userDefaults.stringArray(forKey: key(for: rootURL)) ?? [])
        saved.insert(commandFingerprint(for: task))
        userDefaults.set(Array(saved), forKey: key(for: rootURL))
    }
}

// MARK: - D3: ANSI Escape Stripping & Output Severity Classification

enum TaskOutputSeverity: String, Equatable, Sendable {
    case stdout
    case stderr
    case warning
    case error
}

enum TaskOutputTextSanitizer {
    private static let ansiRegex = try! NSRegularExpression(
        pattern: #"\x1B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])"#
    )

    static func stripANSI(_ raw: String) -> String {
        let ns = raw as NSString
        let stripped = ansiRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
        return stripped.replacingOccurrences(of: "\r", with: "")
    }

    static func classifySeverity(text: String, isStderr: Bool) -> TaskOutputSeverity {
        let lower = text.lowercased()
        if lower.contains("error:") || lower.contains("fatal error:") || lower.contains("traceback (most recent call last)")
            || lower.contains("failed:") || lower.contains("panic:") || lower.contains("error[e") {
            return .error
        }
        if lower.contains("warning:") || lower.contains("warn:") {
            return .warning
        }
        return isStderr ? .stderr : .stdout
    }
}

// MARK: - Per-Project Default Task Selection Store

enum ProjectTaskPreferencesStore {
    private static let runKey = "swiftflash.defaultRunTasks.v1"
    private static let testKey = "swiftflash.defaultTestTasks.v1"

    static func loadDefaultRunTaskID(for rootURL: URL, userDefaults: UserDefaults) -> String? {
        let map = userDefaults.dictionary(forKey: runKey) as? [String: String] ?? [:]
        return map[rootURL.standardized.path]
    }

    static func saveDefaultRunTaskID(_ taskID: String?, for rootURL: URL, userDefaults: UserDefaults) {
        var map = userDefaults.dictionary(forKey: runKey) as? [String: String] ?? [:]
        map[rootURL.standardized.path] = taskID
        userDefaults.set(map, forKey: runKey)
    }

    static func loadDefaultTestTaskID(for rootURL: URL, userDefaults: UserDefaults) -> String? {
        let map = userDefaults.dictionary(forKey: testKey) as? [String: String] ?? [:]
        return map[rootURL.standardized.path]
    }

    static func saveDefaultTestTaskID(_ taskID: String?, for rootURL: URL, userDefaults: UserDefaults) {
        var map = userDefaults.dictionary(forKey: testKey) as? [String: String] ?? [:]
        map[rootURL.standardized.path] = taskID
        userDefaults.set(map, forKey: testKey)
    }
}
