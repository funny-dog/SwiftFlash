import AppKit
import Foundation

// MARK: - CotEditor-style Zero-Runtime User Scripts

enum UserScriptOutputMode: String, Equatable, Sendable {
    case replaceSelection = "ReplaceSelection"
    case replaceAllText = "ReplaceAllText"
    case appendToOutputPanel = "AppendToOutputPanel"
    case discard = "Discard"
}

struct UserScriptItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let url: URL
    let outputMode: UserScriptOutputMode
}

struct UserScriptExecutionResult: Equatable, Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

enum UserScriptRunner {
    private static let supportedExtensions: Set<String> = [
        "sh", "zsh", "bash", "swift", "py", "rb", "js"
    ]

    /// Standard user scripts folder: `~/Library/Application Support/SwiftFlash/Scripts`.
    static var scriptsDirectoryURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("SwiftFlash", isDirectory: true)
            .appendingPathComponent("Scripts", isDirectory: true)
    }

    /// Parses CotEditor-style header directives such as:
    /// `# %%%{SwiftFlashOutput=ReplaceSelection}%%%`
    /// `// %%%{SwiftFlashOutput=AppendToOutputPanel}%%%`
    static func parseOutputMode(from scriptText: String) -> UserScriptOutputMode {
        let lines = scriptText.split(whereSeparator: \.isNewline).prefix(32)
        for line in lines {
            guard let startRange = line.range(of: "%%%{SwiftFlashOutput=", options: [.caseInsensitive]),
                  let endRange = line.range(of: "}%%%", range: startRange.upperBound..<line.endIndex) else {
                continue
            }
            let rawValue = line[startRange.upperBound..<endRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch rawValue {
            case "replaceselection":
                return .replaceSelection
            case "replacealltext":
                return .replaceAllText
            case "appendtooutputpanel":
                return .appendToOutputPanel
            case "discard":
                return .discard
            default:
                continue
            }
        }
        return .appendToOutputPanel
    }

    /// Scans `directory` on demand with zero background processes and zero resident cache.
    static func discoverScripts(in directory: URL = scriptsDirectoryURL) -> [UserScriptItem] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [UserScriptItem] = []
        for entry in entries {
            let stdURL = entry.standardized
            var entryIsDir: ObjCBool = false
            guard fm.fileExists(atPath: stdURL.path, isDirectory: &entryIsDir), !entryIsDir.boolValue else {
                continue
            }
            let ext = stdURL.pathExtension.lowercased()
            let isExecutable = fm.isExecutableFile(atPath: stdURL.path)
            guard isExecutable || supportedExtensions.contains(ext) else {
                continue
            }

            let headerText = readHeaderPrefix(of: stdURL, maxBytes: 4096)
            let outputMode = parseOutputMode(from: headerText)
            let displayName = displayName(for: stdURL)
            items.append(
                UserScriptItem(
                    id: stdURL.path,
                    name: displayName,
                    url: stdURL,
                    outputMode: outputMode
                )
            )
        }

        return items.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Creates the scripts directory if needed and reveals it in Finder.
    @MainActor
    static func openScriptsFolder(in directory: URL = scriptsDirectoryURL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(directory)
    }

    /// Runs `script` synchronously on a background thread using `ProcessRunner`, passing
    /// `inputText` on stdin and SwiftFlash context variables in the process environment.
    static func execute(
        script: UserScriptItem,
        inputText: String,
        filePath: String?,
        workspaceRoot: URL,
        cursorLine: Int,
        timeoutSeconds: TimeInterval = 30
    ) -> UserScriptExecutionResult {
        let env = ToolchainEnvironment.augmentedEnvironment(extraVariables: [
            "SWIFTFLASH_FILEPATH": filePath ?? "",
            "SWIFTFLASH_WORKSPACE": workspaceRoot.standardized.path,
            "SWIFTFLASH_LINE": String(max(1, cursorLine))
        ])

        let (executable, arguments) = launchCommand(for: script.url)
        let workingDir: URL? = {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: workspaceRoot.path, isDirectory: &isDir), isDir.boolValue {
                return workspaceRoot
            }
            return script.url.deletingLastPathComponent()
        }()

        let runResult = ProcessRunner.run(
            executablePath: executable,
            arguments: arguments,
            currentDirectoryURL: workingDir,
            environment: env,
            stdinData: Data(inputText.utf8),
            maxStdoutBytes: 8 * 1024 * 1024,
            timeoutSeconds: timeoutSeconds
        )

        return UserScriptExecutionResult(
            exitCode: runResult.exitCode,
            stdout: runResult.stdout,
            stderr: runResult.stderr,
            timedOut: runResult.timedOut
        )
    }

    private static func launchCommand(for scriptURL: URL) -> (executable: String, arguments: [String]) {
        let path = scriptURL.path
        if FileManager.default.isExecutableFile(atPath: path) {
            return (path, [])
        }
        switch scriptURL.pathExtension.lowercased() {
        case "swift":
            return ("/usr/bin/env", ["swift", path])
        case "py":
            return ("/usr/bin/env", ["python3", path])
        case "rb":
            return ("/usr/bin/env", ["ruby", path])
        case "js":
            return ("/usr/bin/env", ["node", path])
        case "zsh":
            return ("/bin/zsh", [path])
        default:
            return ("/bin/bash", [path])
        }
    }

    private static func displayName(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? url.lastPathComponent : stem
    }

    private static func readHeaderPrefix(of url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
