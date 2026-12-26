import Foundation

// MARK: - First-Class CLI Launch Parsing, Stdin Pipe, --wait Sentinel & Installer

struct CLILaunchOptions: Equatable, Sendable {
    var urls: [URL] = []
    var waitForClose: Bool = false
    var waitFilePath: String? = nil
    var readStdin: Bool = false
    var stdinFilePath: String? = nil
}

enum CLILaunchSupport {
    static func parse(
        _ arguments: [String],
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath
    ) -> CLILaunchOptions {
        var options = CLILaunchOptions()
        let fm = FileManager.default
        var idx = 0
        var stopFlags = false

        while idx < arguments.count {
            let arg = arguments[idx]
            idx += 1
            guard !arg.isEmpty else { continue }

            if !stopFlags {
                if arg == "--" {
                    stopFlags = true
                    continue
                }
                if arg == "--wait" || arg == "-w" {
                    options.waitForClose = true
                    continue
                }
                if arg.hasPrefix("--wait-file=") {
                    let path = String(arg.dropFirst("--wait-file=".count))
                    if !path.isEmpty {
                        options.waitForClose = true
                        options.waitFilePath = path
                    }
                    continue
                }
                if arg == "--wait-file", idx < arguments.count {
                    let path = arguments[idx]
                    idx += 1
                    if !path.isEmpty {
                        options.waitForClose = true
                        options.waitFilePath = path
                    }
                    continue
                }
                if arg.hasPrefix("--stdin-file=") {
                    let path = String(arg.dropFirst("--stdin-file=".count))
                    if !path.isEmpty {
                        options.readStdin = true
                        options.stdinFilePath = path
                    }
                    continue
                }
                if arg == "-" {
                    options.readStdin = true
                    continue
                }
            }

            let lower = arg.lowercased()
            if lower.hasPrefix("swiftflash://") || lower.hasPrefix("file://") {
                if let url = URL(string: arg) {
                    options.urls.append(url)
                } else if let encoded = arg.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
                          let url = URL(string: encoded) {
                    options.urls.append(url)
                }
                continue
            }

            let expandedPath: String
            if arg.hasPrefix("/") {
                expandedPath = arg
            } else {
                expandedPath = (currentDirectoryPath as NSString).appendingPathComponent(arg)
            }
            let fileURL = URL(fileURLWithPath: expandedPath).standardized
            let exists = fm.fileExists(atPath: fileURL.path)
            if !stopFlags && arg.hasPrefix("-") && !exists {
                continue
            }
            if exists {
                options.urls.append(fileURL)
                continue
            }

            // Support `path/to/file.swift:42` and `path/to/file.swift:42:10` CLI syntax.
            let resolved = WorkspaceState.resolvePathAndLineSuffix(fileURL.path)
            if resolved.line != nil, fm.fileExists(atPath: resolved.path) {
                var components = URLComponents()
                components.scheme = "swiftflash"
                components.host = "open"
                var items = [URLQueryItem(name: "path", value: resolved.path)]
                if let line = resolved.line {
                    items.append(URLQueryItem(name: "line", value: String(line)))
                }
                if let col = resolved.column {
                    items.append(URLQueryItem(name: "column", value: String(col)))
                }
                components.queryItems = items
                if let schemeURL = components.url {
                    options.urls.append(schemeURL)
                }
            }
        }

        return options
    }

    static func wrapperScript(
        appBundlePath: String = "/Applications/SwiftFlash.app",
        commandName: String = "swiftflash"
    ) -> String {
        let quotedBundle = ProjectTaskDetector.shellQuoted(appBundlePath)
        return """
        #!/usr/bin/env bash
        set -euo pipefail

        DEFAULT_APP_BUNDLE=\(quotedBundle)
        APP_BUNDLE="${SWIFTFLASH_APP_BUNDLE:-$DEFAULT_APP_BUNDLE}"
        if [ ! -d "$APP_BUNDLE" ]; then
          APP_BUNDLE="/Applications/SwiftFlash.app"
        fi
        if [ ! -d "$APP_BUNDLE" ]; then
          echo "SwiftFlash.app not found at $APP_BUNDLE" >&2
          exit 1
        fi

        if [ "$#" -eq 0 ]; then
          open -a "$APP_BUNDLE"
          exit 0
        fi

        WAIT_MODE=0
        WAIT_FILE=""
        STDIN_FILE=""
        RAW_PATHS=()
        STOP_FLAGS=0

        for raw in "$@"; do
          if [ "$STOP_FLAGS" -eq 0 ]; then
            if [ "$raw" = "--" ]; then
              STOP_FLAGS=1
              continue
            fi
            if [ "$raw" = "--wait" ] || [ "$raw" = "-w" ]; then
              WAIT_MODE=1
              continue
            fi
            if [ "$raw" = "-" ]; then
              STDIN_FILE="$(mktemp "${TMPDIR:-/tmp}/swiftflash-stdin.XXXXXX")"
              chmod 600 "$STDIN_FILE"
              cat > "$STDIN_FILE"
              continue
            fi
          fi
          RAW_PATHS+=("$raw")
        done

        ARGS=()
        for raw in "${RAW_PATHS[@]+"${RAW_PATHS[@]}"}"; do
          if [[ "$raw" == swiftflash://* ]] || [[ "$raw" == file://* ]]; then
            ARGS+=("$raw")
            continue
          fi
          base="$raw"
          line=""
          col=""
          if [ ! -e "$base" ] && [[ "$raw" =~ ^(.+):([0-9]+):([0-9]+)$ ]]; then
            if [ -e "${BASH_REMATCH[1]}" ]; then
              base="${BASH_REMATCH[1]}"
              line="${BASH_REMATCH[2]}"
              col="${BASH_REMATCH[3]}"
            fi
          elif [ ! -e "$base" ] && [[ "$raw" =~ ^(.+):([0-9]+)$ ]]; then
            if [ -e "${BASH_REMATCH[1]}" ]; then
              base="${BASH_REMATCH[1]}"
              line="${BASH_REMATCH[2]}"
            fi
          fi
          abs_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$base")"
          if [ -n "$line" ]; then
            encoded="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe="/"))' "$abs_path")"
            if [ -n "$col" ]; then
              ARGS+=("swiftflash://file${encoded}:${line}:${col}")
            else
              ARGS+=("swiftflash://file${encoded}:${line}")
            fi
          else
            ARGS+=("$abs_path")
          fi
        done

        if [ "$WAIT_MODE" -eq 1 ]; then
          WAIT_FILE="$(mktemp "${TMPDIR:-/tmp}/swiftflash-wait.XXXXXX")"
          rm -f "$WAIT_FILE"
          LAUNCH_ARGS=("--wait-file=${WAIT_FILE}")
          if [ -n "$STDIN_FILE" ]; then
            LAUNCH_ARGS+=("--stdin-file=${STDIN_FILE}")
          fi
          open -a "$APP_BUNDLE" --args "${LAUNCH_ARGS[@]}" "${ARGS[@]+"${ARGS[@]}"}"
          while [ ! -f "$WAIT_FILE" ]; do
            sleep 0.15
          done
          rm -f "$WAIT_FILE"
          if [ -n "$STDIN_FILE" ]; then
            rm -f "$STDIN_FILE"
          fi
          exit 0
        fi

        if [ -n "$STDIN_FILE" ]; then
          open -a "$APP_BUNDLE" --args "--stdin-file=${STDIN_FILE}" "${ARGS[@]+"${ARGS[@]}"}"
          exit 0
        fi

        open -a "$APP_BUNDLE" "${ARGS[@]+"${ARGS[@]}"}"
        """
    }

    static func installCLI(
        commandName: String = "swiftflash",
        appBundlePath: String? = nil,
        preferredBinDir: String = "/usr/local/bin"
    ) -> Result<String, Error> {
        let resolvedBundle = appBundlePath ?? (
            Bundle.main.bundleURL.pathExtension == "app"
                ? Bundle.main.bundleURL.path
                : "/Applications/SwiftFlash.app"
        )
        let script = wrapperScript(appBundlePath: resolvedBundle, commandName: commandName)
        let fm = FileManager.default
        let targetPath = (preferredBinDir as NSString).appendingPathComponent(commandName)

        // 1. Direct write if preferred directory (e.g. /usr/local/bin) is writable.
        if fm.isWritableFile(atPath: preferredBinDir) {
            do {
                try script.write(toFile: targetPath, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetPath)
                return .success(targetPath)
            } catch {
                return .failure(error)
            }
        }

        // 2. Fallback to ~/.local/bin if it exists and is already on PATH and writable.
        let userLocalBin = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        if envPath.split(separator: ":").contains(Substring(userLocalBin)),
           fm.isWritableFile(atPath: userLocalBin) {
            let userTarget = (userLocalBin as NSString).appendingPathComponent(commandName)
            do {
                try script.write(toFile: userTarget, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: userTarget)
                return .success(userTarget)
            } catch {
                // Fall through to elevated prompt below.
            }
        }

        // 3. Elevated macOS administrator prompt to install into /usr/local/bin.
        let tempURL = fm.temporaryDirectory.appendingPathComponent("swiftflash-cli-\(UUID().uuidString).sh")
        do {
            try script.write(to: tempURL, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: tempURL) }
            let shellCmd = "mkdir -p \(ProjectTaskDetector.shellQuoted(preferredBinDir)) && install -m 755 \(ProjectTaskDetector.shellQuoted(tempURL.path)) \(ProjectTaskDetector.shellQuoted(targetPath))"
            let escapedAppleScript = shellCmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let res = ProcessRunner.run(
                executablePath: "/usr/bin/osascript",
                arguments: ["-e", "do shell script \"\(escapedAppleScript)\" with administrator privileges"],
                timeoutSeconds: 60
            )
            if res.exitCode == 0 {
                return .success(targetPath)
            }
            let errMsg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(NSError(
                domain: "SwiftFlashCLI",
                code: Int(res.exitCode),
                userInfo: [NSLocalizedDescriptionKey: errMsg.isEmpty ? "Installation cancelled" : errMsg]
            ))
        } catch {
            return .failure(error)
        }
    }
}

@MainActor
final class CLIWaitTracker {
    static let shared = CLIWaitTracker()

    private var sentinelByTabID: [UUID: String] = [:]
    private var globalSentinels: [String] = []

    private init() {}

    func register(waitFilePath: String, for tabID: UUID) {
        sentinelByTabID[tabID] = waitFilePath
    }

    func registerGlobal(waitFilePath: String) {
        globalSentinels.append(waitFilePath)
    }

    func handleTabClosed(id: UUID) {
        guard let path = sentinelByTabID.removeValue(forKey: id) else { return }
        signal(path)
    }

    func signalAll() {
        for (_, path) in sentinelByTabID {
            signal(path)
        }
        sentinelByTabID.removeAll()
        for path in globalSentinels {
            signal(path)
        }
        globalSentinels.removeAll()
    }

    private func signal(_ path: String) {
        try? Data("done\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
