import CryptoKit
import Foundation

// MARK: - Plugin Storage Paths

enum PluginStorage {
    static var pluginsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("SwiftFlash", isDirectory: true)
            .appendingPathComponent("Plugins", isDirectory: true)
            .standardizedFileURL
    }

    static func validatedPluginDirectory(id: String) -> URL? {
        guard PluginManager.isValidPluginID(id) else { return nil }
        let root = pluginsDirectory.standardizedFileURL
        let candidate = root.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else { return nil }
        return candidate
    }

    static func validatedRelativeFile(_ relativePath: String, inside directory: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(base.path + "/") else { return nil }
        return candidate
    }
}

// MARK: - Plugin Manifest & Registry Models

enum PluginType: String, Codable, Sendable {
    case language
    case theme
    case syntax
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PluginType(rawValue: raw) ?? .unknown
    }
}

struct LocalizationContribution: Codable, Equatable, Sendable {
    let languageCode: String
    let nativeName: String
    let stringsFile: String
}

struct ThemeContribution: Codable, Equatable, Sendable {
    let displayName: String
    let themeFile: String
    let isDark: Bool?
}

struct PluginContributions: Codable, Equatable, Sendable {
    let localization: LocalizationContribution?
    let theme: ThemeContribution?
    let languagesFile: String?
    let snippetsFile: String?

    init(
        localization: LocalizationContribution? = nil,
        theme: ThemeContribution? = nil,
        languagesFile: String? = nil,
        snippetsFile: String? = nil
    ) {
        self.localization = localization
        self.theme = theme
        self.languagesFile = languagesFile
        self.snippetsFile = snippetsFile
    }
}

struct PluginManifest: Codable, Identifiable, Equatable, Sendable {
    let schemaVersion: Int
    let id: String
    let name: String
    let englishName: String?
    let version: String
    let type: PluginType
    let author: String?
    let description: String?
    let minAppVersion: String?
    let contributes: PluginContributions?
}

struct RemotePluginEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let englishName: String?
    let description: String?
    let version: String
    let author: String?
    let type: PluginType
    let languageCode: String?
    let nativeName: String?
    let minAppVersion: String?
    let archiveURL: String
    let manifestURL: String?
    let sha256: String?
}

struct PluginRegistryIndex: Codable, Sendable {
    let schemaVersion: Int
    let updatedAt: String?
    let plugins: [RemotePluginEntry]
}

struct InstalledPlugin: Identifiable, Equatable, Sendable {
    let id: String
    let manifest: PluginManifest
    let installURL: URL
}

// MARK: - PluginManager

@MainActor
final class PluginManager: ObservableObject {
    static let shared = PluginManager()

    static let officialRegistryURL = "https://raw.githubusercontent.com/funny-dog/swiftflash-plugins/refs/heads/main/index.json"
    private static let disabledPluginIDsKey = "swiftflash.plugins.disabledIDs.v1"

    private let registryURL: URL
    private let userDefaults: UserDefaults
    private let pluginsRootDirectory: URL

    @Published private(set) var remotePlugins: [RemotePluginEntry] = []
    @Published private(set) var installedPlugins: [InstalledPlugin] = []
    @Published private(set) var disabledPluginIDs: Set<String> = []
    @Published private(set) var pluginErrors: [String: String] = [:]
    @Published private(set) var isFetchingRegistry: Bool = false
    @Published private(set) var installingPluginIDs: Set<String> = []
    @Published var registryError: String?

    private convenience init() {
        self.init(
            pluginsDirectory: PluginStorage.pluginsDirectory,
            userDefaults: .standard
        )
    }

    /// Designated initializer allowing isolated UserDefaults and plugin root directory in tests.
    init(pluginsDirectory: URL, userDefaults: UserDefaults, registryURLOverride: URL? = nil) {
        self.pluginsRootDirectory = pluginsDirectory.standardizedFileURL
        self.userDefaults = userDefaults
        if let registryURLOverride {
            self.registryURL = registryURLOverride
        } else {
            let envOverride = ProcessInfo.processInfo.environment["SWIFTFLASH_PLUGIN_REGISTRY_URL"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let envOverride, !envOverride.isEmpty, let overrideURL = URL(string: envOverride) {
                self.registryURL = overrideURL
            } else {
                self.registryURL = URL(string: Self.officialRegistryURL)!
            }
        }
        if let saved = userDefaults.stringArray(forKey: Self.disabledPluginIDsKey) {
            self.disabledPluginIDs = Set(saved)
        }

        try? FileManager.default.createDirectory(
            at: self.pluginsRootDirectory,
            withIntermediateDirectories: true
        )
        reloadInstalledPlugins()
    }

    /// Strict allowlist for plugin identifiers to prevent path traversal (`..`, `/`, etc.).
    nonisolated static func isValidPluginID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.contains(".."), !id.hasPrefix("."), !id.hasSuffix(".") else {
            return false
        }
        return id.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)     // 0-9
                || (scalar.value >= 65 && scalar.value <= 90)  // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    /// Validates simple semantic version strings (`X.Y.Z` with optional `-prerelease`).
    nonisolated static func isValidVersion(_ version: String) -> Bool {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        let base = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        let parts = base.split(separator: ".")
        guard parts.count >= 2, parts.count <= 4 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { ch in ch.isASCII && ch.isNumber } }
    }

    /// Compares semantic versions (`-1` if lhs < rhs, `0` if equal, `1` if lhs > rhs).
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        func nums(_ v: String) -> [Int] {
            let base = v.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            return base.split(separator: ".").compactMap { Int($0) }
        }
        let a = nums(lhs)
        let b = nums(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av < bv { return -1 }
            if av > bv { return 1 }
        }
        return 0
    }

    func isPluginEnabled(id: String) -> Bool {
        !disabledPluginIDs.contains(id)
    }

    func hasUpdateAvailable(for plugin: InstalledPlugin) -> RemotePluginEntry? {
        guard let remote = remotePlugins.first(where: { $0.id == plugin.id }),
              Self.isValidVersion(remote.version),
              Self.compareVersions(remote.version, plugin.manifest.version) > 0 else {
            return nil
        }
        return remote
    }

    var installedLanguagePlugins: [InstalledPlugin] {
        installedPlugins.filter { $0.manifest.type == .language && isPluginEnabled(id: $0.id) }
    }

    var allInstalledLanguagePlugins: [InstalledPlugin] {
        installedPlugins.filter { $0.manifest.type == .language }
    }

    var remoteLanguagePlugins: [RemotePluginEntry] {
        remotePlugins.filter { $0.type == .language }
    }

    var installedThemePlugins: [InstalledPlugin] {
        installedPlugins.filter { $0.manifest.type == .theme && isPluginEnabled(id: $0.id) }
    }

    var allInstalledThemePlugins: [InstalledPlugin] {
        installedPlugins.filter { $0.manifest.type == .theme }
    }

    var remoteThemePlugins: [RemotePluginEntry] {
        remotePlugins.filter { $0.type == .theme }
    }

    func installedPlugin(id: String) -> InstalledPlugin? {
        installedPlugins.first { $0.id == id }
    }

    func setPluginEnabled(id: String, enabled: Bool) {
        if enabled {
            disabledPluginIDs.remove(id)
        } else {
            disabledPluginIDs.insert(id)
        }
        userDefaults.set(Array(disabledPluginIDs).sorted(), forKey: Self.disabledPluginIDsKey)

        // Safely fall back when disabling the currently active language or theme plugin.
        if !enabled {
            if LocalizationManager.shared.selectedLanguagePluginID == id {
                LocalizationManager.shared.selectLanguagePlugin(id: LocalizationManager.builtInEnglishID)
            }
            if ThemeManager.shared.activeThemePluginID == id {
                ThemeManager.shared.activeThemePluginID = nil
            }
        }
        ThemeManager.shared.reloadInstalledThemePlugins()
        syncDeclarativeLanguageContributions()
    }

    func reloadInstalledPlugins() {
        let fm = FileManager.default
        let root = pluginsRootDirectory
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        guard let dirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            installedPlugins = []
            syncDeclarativeLanguageContributions()
            return
        }

        var loaded: [InstalledPlugin] = []
        var seenIDs = Set<String>()
        var errors: [String: String] = [:]
        let decoder = JSONDecoder()

        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL) else {
                errors[dir.lastPathComponent] = "Missing manifest.json"
                continue
            }
            guard let manifest = try? decoder.decode(PluginManifest.self, from: data) else {
                errors[dir.lastPathComponent] = "Invalid manifest.json"
                continue
            }
            guard Self.isValidPluginID(manifest.id), dir.lastPathComponent == manifest.id else {
                errors[dir.lastPathComponent] = "Invalid plugin ID: \(manifest.id)"
                continue
            }
            guard Self.isValidVersion(manifest.version) else {
                errors[manifest.id] = "Invalid plugin version: \(manifest.version)"
                continue
            }
            guard seenIDs.insert(manifest.id).inserted else {
                errors[manifest.id] = "Duplicate plugin ID ignored: \(dir.lastPathComponent)"
                continue
            }
            loaded.append(InstalledPlugin(id: manifest.id, manifest: manifest, installURL: dir))
        }
        installedPlugins = loaded.sorted { $0.manifest.name < $1.manifest.name }
        pluginErrors = errors
        syncDeclarativeLanguageContributions()
    }

    /// Loads declarative `languagesFile` and `snippetsFile` from enabled plugins.
    /// Individual malformed files are isolated as plugin errors without affecting other plugins.
    func syncDeclarativeLanguageContributions() {
        var collectedLanguages: [CustomLanguageConfig] = []
        var collectedSnippets: [String: [DeclarativeSnippet]] = [:]
        let decoder = JSONDecoder()
        var newErrors = pluginErrors

        for plugin in installedPlugins where isPluginEnabled(id: plugin.id) {
            if let langRel = plugin.manifest.contributes?.languagesFile, !langRel.isEmpty {
                guard let langURL = PluginStorage.validatedRelativeFile(langRel, inside: plugin.installURL),
                      let data = try? Data(contentsOf: langURL) else {
                    newErrors[plugin.id] = "Invalid languagesFile path: \(langRel)"
                    continue
                }
                if let schema = try? decoder.decode(CustomLanguagesFileSchema.self, from: data) {
                    collectedLanguages.append(contentsOf: schema.languages.filter { !$0.id.isEmpty })
                    if let snips = schema.snippets {
                        for (langID, list) in snips {
                            collectedSnippets[langID.lowercased(), default: []].append(contentsOf: list.filter { !$0.prefix.isEmpty })
                        }
                    }
                } else {
                    newErrors[plugin.id] = "Malformed languages JSON in \(langRel)"
                }
            }
            if let snipRel = plugin.manifest.contributes?.snippetsFile, !snipRel.isEmpty {
                guard let snipURL = PluginStorage.validatedRelativeFile(snipRel, inside: plugin.installURL),
                      let data = try? Data(contentsOf: snipURL) else {
                    newErrors[plugin.id] = "Invalid snippetsFile path: \(snipRel)"
                    continue
                }
                if let map = try? decoder.decode([String: [DeclarativeSnippet]].self, from: data) {
                    for (langID, list) in map {
                        collectedSnippets[langID.lowercased(), default: []].append(contentsOf: list.filter { !$0.prefix.isEmpty })
                    }
                } else {
                    newErrors[plugin.id] = "Malformed snippets JSON in \(snipRel)"
                }
            }
        }
        pluginErrors = newErrors
        CustomLanguageRegistry.shared.setPluginContributions(
            languages: collectedLanguages,
            snippetsByLanguage: collectedSnippets
        )
    }

    /// Offline/test-friendly local archive install or upgrade with full validation and atomic rollback.
    /// If upgrade fails, the previous installed version and its enabled state remain untouched.
    @discardableResult
    func installPluginArchiveData(
        _ archiveData: Data,
        expectedID: String,
        expectedSHA256: String? = nil,
        activateIfLanguage: Bool = false
    ) -> Result<PluginManifest, PluginError> {
        guard Self.isValidPluginID(expectedID) else {
            let err = PluginError.invalidPluginPackage("Invalid plugin ID: \(expectedID)")
            pluginErrors[expectedID] = err.localizedDescription
            return .failure(err)
        }
        if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected.isEmpty {
            let actual = SHA256.hash(data: archiveData).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                let err = PluginError.checksumMismatch(expected: expected, actual: actual)
                pluginErrors[expectedID] = err.localizedDescription
                return .failure(err)
            }
        }

        let wasEnabled = isPluginEnabled(id: expectedID)
        do {
            let manifest = try Self.stageAndInstallZip(
                data: archiveData,
                expectedID: expectedID,
                pluginsRoot: pluginsRootDirectory
            )
            let shouldActivateLanguage = activateIfLanguage && manifest.type == .language
            pluginErrors.removeValue(forKey: expectedID)
            if shouldActivateLanguage && disabledPluginIDs.remove(expectedID) != nil {
                userDefaults.set(Array(disabledPluginIDs).sorted(), forKey: Self.disabledPluginIDsKey)
            }
            reloadInstalledPlugins()
            if shouldActivateLanguage {
                LocalizationManager.shared.selectLanguagePlugin(id: manifest.id)
            } else if manifest.type == .theme && wasEnabled {
                ThemeManager.shared.reloadInstalledThemePlugins()
            }
            return .success(manifest)
        } catch let err as PluginError {
            pluginErrors[expectedID] = err.localizedDescription
            return .failure(err)
        } catch {
            let err = PluginError.invalidPluginPackage(error.localizedDescription)
            pluginErrors[expectedID] = err.localizedDescription
            return .failure(err)
        }
    }

    func fetchRemoteRegistry() async {
        isFetchingRegistry = true
        registryError = nil
        defer { isFetchingRegistry = false }

        do {
            let data = try await downloadData(from: registryURL)
            let decoded = try JSONDecoder().decode(PluginRegistryIndex.self, from: data)
            remotePlugins = decoded.plugins.filter { Self.isValidPluginID($0.id) }
        } catch let err as PluginError {
            registryError = err.localizedDescription
        } catch {
            registryError = error.localizedDescription
        }
    }

    @discardableResult
    func installPlugin(_ entry: RemotePluginEntry, activateIfLanguage: Bool = true) async -> Bool {
        guard Self.isValidPluginID(entry.id) else {
            registryError = PluginError.invalidPluginPackage("Invalid plugin ID: \(entry.id)").localizedDescription
            return false
        }
        guard !installingPluginIDs.contains(entry.id) else { return false }
        installingPluginIDs.insert(entry.id)
        registryError = nil
        defer { installingPluginIDs.remove(entry.id) }

        do {
            guard let archiveURL = URL(string: entry.archiveURL, relativeTo: registryURL)?.absoluteURL else {
                throw PluginError.invalidURL(entry.archiveURL)
            }

            let expectedSHA = entry.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard !expectedSHA.isEmpty else {
                throw PluginError.missingChecksum(entry.id)
            }

            let archiveData = try await downloadData(from: archiveURL)
            let actualSHA = SHA256.hash(data: archiveData).map { String(format: "%02x", $0) }.joined()
            guard actualSHA == expectedSHA else {
                throw PluginError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
            }

            let expectedID = entry.id
            let targetRoot = pluginsRootDirectory
            let wasEnabled = isPluginEnabled(id: expectedID)
            let manifest = try await Task.detached(priority: .userInitiated) {
                try Self.stageAndInstallZip(data: archiveData, expectedID: expectedID, pluginsRoot: targetRoot)
            }.value
            let shouldActivateLanguage = activateIfLanguage && manifest.type == .language
            pluginErrors.removeValue(forKey: expectedID)
            if shouldActivateLanguage && disabledPluginIDs.remove(expectedID) != nil {
                userDefaults.set(Array(disabledPluginIDs).sorted(), forKey: Self.disabledPluginIDsKey)
            }
            reloadInstalledPlugins()

            if shouldActivateLanguage {
                LocalizationManager.shared.selectLanguagePlugin(id: manifest.id)
            } else if manifest.type == .theme && wasEnabled {
                ThemeManager.shared.reloadInstalledThemePlugins()
                ThemeManager.shared.selectPluginTheme(pluginID: manifest.id)
            }
            return true
        } catch let err as PluginError {
            registryError = err.localizedDescription
            pluginErrors[entry.id] = err.localizedDescription
            return false
        } catch {
            registryError = error.localizedDescription
            pluginErrors[entry.id] = error.localizedDescription
            return false
        }
    }

    func uninstallPlugin(id: String) {
        guard Self.isValidPluginID(id) else { return }
        let root = pluginsRootDirectory.standardizedFileURL
        let targetDir = root.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        guard targetDir.path.hasPrefix(root.path + "/") else { return }
        try? FileManager.default.removeItem(at: targetDir)
        disabledPluginIDs.remove(id)
        pluginErrors.removeValue(forKey: id)
        userDefaults.set(Array(disabledPluginIDs).sorted(), forKey: Self.disabledPluginIDsKey)
        reloadInstalledPlugins()

        if LocalizationManager.shared.selectedLanguagePluginID == id {
            LocalizationManager.shared.selectLanguagePlugin(id: LocalizationManager.builtInEnglishID)
        }
        ThemeManager.shared.reloadInstalledThemePlugins()
    }

    // MARK: - Networking

    private nonisolated static let maxDownloadBytes = 20 * 1024 * 1024
    private nonisolated static let maxExtractedFiles = 2_000
    private nonisolated static let maxExtractedBytes = 50 * 1024 * 1024

    private final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if request.url?.scheme?.lowercased() == "https" {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private func downloadData(from url: URL) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else {
            throw PluginError.invalidURL(url.absoluteString)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        let delegate = HTTPSOnlyRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw PluginError.httpStatus(http.statusCode, url.lastPathComponent)
            }
            if http.expectedContentLength > Int64(Self.maxDownloadBytes) {
                throw PluginError.invalidPluginPackage("Plugin archive exceeds size limit")
            }
        }
        var data = Data()
        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            data.append(byte)
            if data.count > Self.maxDownloadBytes {
                throw PluginError.invalidPluginPackage("Plugin archive exceeds size limit")
            }
        }
        return data
    }

    private nonisolated static func validateZipArchiveBeforeExtraction(zipURL: URL) throws {
        // Inspect archive entries using Python's stdlib zipfile to reject symlinks, traversal, and zip bombs before ditto writes to disk.
        let script = """
        import sys, zipfile
        path, max_files, max_bytes = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
        with zipfile.ZipFile(path) as zf:
            infos = zf.infolist()
            if len(infos) > max_files:
                print("Too many archive entries", file=sys.stderr)
                sys.exit(2)
            total = 0
            for info in infos:
                name = info.filename
                if name.startswith("/") or "\\\\" in name or ".." in name.split("/"):
                    print(f"Unsafe entry path: {name}", file=sys.stderr)
                    sys.exit(3)
                mode = (info.external_attr >> 16) & 0o170000
                if mode == 0o120000:
                    print(f"Symlink entry disallowed: {name}", file=sys.stderr)
                    sys.exit(4)
                total += info.file_size
                if total > max_bytes:
                    print("Archive uncompressed size exceeds limit", file=sys.stderr)
                    sys.exit(5)
        """
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/python3",
            arguments: ["-c", script, zipURL.path, "\(maxExtractedFiles)", "\(maxExtractedBytes)"],
            timeoutSeconds: 15
        )
        guard res.exitCode == 0 else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PluginError.invalidPluginPackage(reason.isEmpty ? "Archive validation failed" : reason)
        }
    }

    nonisolated static func validateNoEscapingSymlinks(in directory: URL) -> Bool {
        let fm = FileManager.default
        let resolvedRoot = directory.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return false
        }
        for case let itemURL as URL in enumerator {
            let resolvedItem = itemURL.resolvingSymlinksInPath().standardizedFileURL
            if resolvedItem.path != resolvedRoot.path && !resolvedItem.path.hasPrefix(rootPrefix) {
                return false
            }
        }
        return true
    }

    // MARK: - Extraction & Validation

    private nonisolated static func stageAndInstallZip(
        data: Data,
        expectedID: String,
        pluginsRoot: URL = PluginStorage.pluginsDirectory
    ) throws -> PluginManifest {
        guard isValidPluginID(expectedID) else {
            throw PluginError.invalidPluginPackage("Invalid plugin ID: \(expectedID)")
        }
        let normalizedRoot = pluginsRoot.standardizedFileURL
        let destDir = normalizedRoot.appendingPathComponent(expectedID, isDirectory: true).standardizedFileURL
        guard destDir.path.hasPrefix(normalizedRoot.path + "/") else {
            throw PluginError.invalidPluginPackage("Invalid plugin directory path")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("swiftflash-plugin-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let zipURL = tempRoot.appendingPathComponent("plugin.zip")
        try data.write(to: zipURL)
        try Self.validateZipArchiveBeforeExtraction(zipURL: zipURL)

        let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let extractRes = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", zipURL.path, extractDir.path],
            timeoutSeconds: 60
        )
        guard extractRes.exitCode == 0 else {
            throw PluginError.unzipFailed(extractRes.stderr)
        }
        guard Self.validateNoEscapingSymlinks(in: extractDir) else {
            throw PluginError.invalidPluginPackage("Archive contains symlink escaping plugin directory")
        }

        // Locate manifest.json either at root or inside a single nested folder
        let pluginSourceDir: URL
        let directManifest = extractDir.appendingPathComponent("manifest.json")
        if fm.fileExists(atPath: directManifest.path) {
            pluginSourceDir = extractDir
        } else if let children = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
                  children.count == 1,
                  fm.fileExists(atPath: children[0].appendingPathComponent("manifest.json").path) {
            pluginSourceDir = children[0]
        } else {
            throw PluginError.invalidPluginPackage("manifest.json not found")
        }

        let manifestData = try Data(contentsOf: pluginSourceDir.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        guard manifest.id == expectedID, isValidPluginID(manifest.id) else {
            throw PluginError.invalidPluginPackage("Plugin ID mismatch: \(manifest.id)")
        }
        guard isValidVersion(manifest.version) else {
            throw PluginError.invalidPluginPackage("Invalid plugin version: \(manifest.version)")
        }

        if manifest.type == .language {
            guard let loc = manifest.contributes?.localization else {
                throw PluginError.invalidPluginPackage("Missing localization contribution")
            }
            guard let stringsURL = PluginStorage.validatedRelativeFile(loc.stringsFile, inside: pluginSourceDir) else {
                throw PluginError.invalidPluginPackage("Invalid stringsFile path: \(loc.stringsFile)")
            }
            guard let stringsData = try? Data(contentsOf: stringsURL),
                  (try? JSONDecoder().decode([String: String].self, from: stringsData)) != nil else {
                throw PluginError.invalidPluginPackage("Invalid \(loc.stringsFile)")
            }
        } else if manifest.type == .theme {
            guard let theme = manifest.contributes?.theme else {
                throw PluginError.invalidPluginPackage("Missing theme contribution")
            }
            guard let themeURL = PluginStorage.validatedRelativeFile(theme.themeFile, inside: pluginSourceDir) else {
                throw PluginError.invalidPluginPackage("Invalid themeFile path: \(theme.themeFile)")
            }
            guard let themeData = try? Data(contentsOf: themeURL),
                  (try? JSONDecoder().decode(CustomThemeJSONSchema.self, from: themeData)) != nil else {
                throw PluginError.invalidPluginPackage("Invalid \(theme.themeFile)")
            }
        }

        // Validate optional declarative languages/snippets contributions before swapping.
        if let langRel = manifest.contributes?.languagesFile, !langRel.isEmpty {
            guard let langURL = PluginStorage.validatedRelativeFile(langRel, inside: pluginSourceDir),
                  let langData = try? Data(contentsOf: langURL),
                  (try? JSONDecoder().decode(CustomLanguagesFileSchema.self, from: langData)) != nil else {
                throw PluginError.invalidPluginPackage("Invalid \(langRel)")
            }
        }
        if let snipRel = manifest.contributes?.snippetsFile, !snipRel.isEmpty {
            guard let snipURL = PluginStorage.validatedRelativeFile(snipRel, inside: pluginSourceDir),
                  let snipData = try? Data(contentsOf: snipURL),
                  (try? JSONDecoder().decode([String: [DeclarativeSnippet]].self, from: snipData)) != nil else {
                throw PluginError.invalidPluginPackage("Invalid \(snipRel)")
            }
        }

        // Atomic backup swap so an upgrade failure preserves the previous installed version intact.
        try fm.createDirectory(at: normalizedRoot, withIntermediateDirectories: true)
        // Keep the previous install outside temporary extraction cleanup. A failed
        // rollback must leave a recoverable copy on the original volume.
        let backupDir = normalizedRoot.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        var movedOld = false
        if fm.fileExists(atPath: destDir.path) {
            try fm.moveItem(at: destDir, to: backupDir)
            movedOld = true
        }
        do {
            try fm.moveItem(at: pluginSourceDir, to: destDir)
        } catch {
            if movedOld && !fm.fileExists(atPath: destDir.path) {
                try? fm.moveItem(at: backupDir, to: destDir)
            }
            throw error
        }
        if movedOld { try? fm.removeItem(at: backupDir) }
        return manifest
    }
}

enum PluginError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int, String)
    case missingChecksum(String)
    case checksumMismatch(expected: String, actual: String)
    case unzipFailed(String)
    case invalidPluginPackage(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid URL: \(url)"
        case .httpStatus(let code, let file):
            return "HTTP \(code) while downloading \(file)"
        case .missingChecksum(let id):
            return "Plugin package \(id) is missing required SHA-256 checksum"
        case .checksumMismatch:
            return "Plugin package SHA-256 verification failed"
        case .unzipFailed(let msg):
            return "Failed to extract plugin archive: \(msg)"
        case .invalidPluginPackage(let reason):
            return "Invalid plugin package: \(reason)"
        }
    }
}
