import CryptoKit
import Foundation

// MARK: - LSP Storage

enum LSPStorage {
    static var rootDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("SwiftFlash", isDirectory: true)
            .appendingPathComponent("LSP", isDirectory: true)
            .standardizedFileURL
    }

    static func serverDirectory(id: String) -> URL {
        rootDirectory.appendingPathComponent(id, isDirectory: true)
    }
}

// MARK: - LSPManager

@MainActor
final class LSPManager: ObservableObject {
    static let shared = LSPManager()

    @Published private(set) var statuses: [String: LSPServerStatus] = [:]
    @Published private(set) var activeServerIDs: Set<String> = []
    @Published private(set) var runtimeStatesBySession: [String: LSPRuntimeState] = [:]
    @Published private(set) var isScanningStatuses: Bool = false
    @Published var lastErrorMessage: String?

    private var sessions: [String: LSPServerConnection] = [:]
    private var startingTasks: [String: Task<LSPServerConnection?, Never>] = [:]
    private var disabledServerKeys: Set<String> = []
    private var restartFailureCounts: [String: Int] = [:]
    private var lastExitSummaries: [String: String] = [:]
    private var lastRecentStderrBySession: [String: [String]] = [:]
    private var intentionalStopKeys: Set<String> = []
    /// Tracks open document metadata per `(workspaceKey, documentKey)` so multiple workspaces
    /// opening the same file never overwrite each other's restore metadata.
    private var openDocumentMetadataByWorkspace: [String: [String: (url: URL, language: CodeLanguage, workspaceRoot: URL)]] = [:]
    /// Tracks content per `(documentKey, ownerID)` so diverging buffers across windows are detected safely.
    private var ownerBufferContents: [String: [UUID: String]] = [:]
    private var ownerBufferSequence: [String: [UUID: UInt64]] = [:]
    private var bufferUpdateClock: UInt64 = 0
    private static let maxAutoRestarts = 2
    private static let disabledServersDefaultsKey = "swiftflash.lsp.disabledServersByWorkspace.v1"

    /// Per-session document version & last synced content maps so terminating one LSP
    /// never corrupts version tracking of other active language servers.
    private var openDocumentVersionsBySession: [String: [String: Int]] = [:]
    private var lastSentDocumentContentsBySession: [String: [String: String]] = [:]
    private var pendingIncrementalChangesBySession: [String: [String: [LSPContentChangeEvent]]] = [:]
    private var latestDocumentContentsByWorkspace: [String: [String: String]] = [:]
    private var latestDocumentContents: [String: String] = [:]
    private var pendingChangeTasks: [String: Task<Void, Never>] = [:]
    private var openDocumentOwners: [String: Set<UUID>] = [:]
    private var openDocumentOwnersByWorkspace: [String: [String: Set<UUID>]] = [:]
    private var openDocumentManualRefCounts: [String: Int] = [:]
    private var activeWorkspaceOwners: [String: Set<UUID>] = [:]
    private var publishedDiagnosticURLsBySession: [String: Set<URL>] = [:]
    private var sessionWorkspaceRoots: [String: URL] = [:]

    private var hasScannedInitialStatuses = false
    private var refreshTask: Task<Void, Never>?

    static let diagnosticsDidUpdateNotification = Notification.Name("dev.swiftflash.lsp.diagnosticsDidUpdate")
    static let serverBecameReadyNotification = Notification.Name("dev.swiftflash.lsp.serverBecameReady")
    static let applyWorkspaceEditNotification = Notification.Name("dev.swiftflash.lsp.applyWorkspaceEdit")

    var onDiagnosticsReceived: ((URL, [LSPDiagnostic]) -> Void)?
    var onServerBecameReady: (() -> Void)?

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.disabledServersDefaultsKey) {
            disabledServerKeys = Set(saved)
        }
    }

    // MARK: - Server Discovery & Status

    func refreshStatuses() {
        Task { [weak self] in
            await self?.refreshStatusesAsync()
        }
    }

    func ensureStatusesScanned() async {
        guard !hasScannedInitialStatuses else { return }
        await refreshStatusesAsync()
    }

    func refreshStatusesAsync() async {
        if let existing = refreshTask {
            await existing.value
            return
        }

        isScanningStatuses = true

        let task = Task<Void, Never> { [weak self] in
            let probed = await Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: LSPStorage.rootDirectory, withIntermediateDirectories: true)
                return Self.probeAllStatuses()
            }.value

            guard let self else { return }
            let previouslyReady = Set(self.statuses.filter { $0.value.isReady }.keys)
            var updated = self.statuses
            for def in LSPServerCatalog.all + CustomLanguageRegistry.shared.allCustomLSPDefinitions() {
                if case .installing = self.statuses[def.id] {
                    continue
                }
                updated[def.id] = probed[def.id] ?? .notInstalled
            }
            self.statuses = updated
            self.hasScannedInitialStatuses = true
            self.isScanningStatuses = false
            self.refreshTask = nil

            let newlyReady = Set(updated.filter { $0.value.isReady }.keys).subtracting(previouslyReady)
            if !newlyReady.isEmpty {
                self.onServerBecameReady?()
                NotificationCenter.default.post(name: Self.serverBecameReadyNotification, object: self)
            }
        }

        refreshTask = task
        await task.value
    }

    func status(for serverID: String) -> LSPServerStatus {
        statuses[serverID] ?? .notInstalled
    }

    func hasActiveServer(id: String, workspaceRoot: URL) -> Bool {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        return sessions[key]?.isInitialized == true
    }

    func runtimeState(forServerID id: String, workspaceRoot: URL) -> LSPRuntimeState {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        if disabledServerKeys.contains(key) {
            return .disabled
        }
        if let conn = sessions[key], conn.isInitialized {
            return .ready
        }
        if let explicit = runtimeStatesBySession[key] {
            if case .ready = explicit, sessions[key]?.isInitialized != true {
                return .notInstalled
            }
            return explicit
        }
        return status(for: id).isReady ? .starting : .notInstalled
    }

    /// Distinguishes installed-but-idle vs truly not installed vs starting/ready/disabled/failed.
    func detailedStatus(forServerID id: String, workspaceRoot: URL) -> (runtime: LSPRuntimeState, installStatus: LSPServerStatus, capabilities: LSPServerCapabilities?) {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        let install = status(for: id)
        if disabledServerKeys.contains(key) {
            return (.disabled, install, nil)
        }
        if let conn = sessions[key], conn.isInitialized {
            return (.ready, install, conn.capabilities)
        }
        if let state = runtimeStatesBySession[key] {
            return (state, install, nil)
        }
        if !install.isReady {
            return (.notInstalled, install, nil)
        }
        return (.starting, install, nil)
    }

    func isServerEnabled(id: String, workspaceRoot: URL) -> Bool {
        !disabledServerKeys.contains(sessionKey(serverID: id, workspaceRoot: workspaceRoot))
    }

    func setServerEnabled(id: String, enabled: Bool, workspaceRoot: URL) {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        if enabled {
            disabledServerKeys.remove(key)
            restartFailureCounts[key] = 0
            if case .disabled = runtimeStatesBySession[key] {
                runtimeStatesBySession.removeValue(forKey: key)
            }
        } else {
            disabledServerKeys.insert(key)
            intentionalStopKeys.insert(key)
            stopServer(id: id, workspaceRoot: workspaceRoot)
            runtimeStatesBySession[key] = .disabled
        }
        UserDefaults.standard.set(Array(disabledServerKeys).sorted(), forKey: Self.disabledServersDefaultsKey)
    }

    func startServer(id: String, workspaceRoot: URL) async {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        disabledServerKeys.remove(key)
        UserDefaults.standard.set(Array(disabledServerKeys).sorted(), forKey: Self.disabledServersDefaultsKey)
        restartFailureCounts[key] = 0
        guard let def = LSPServerCatalog.definition(forID: id) else { return }
        _ = await connection(for: def, workspaceRoot: workspaceRoot)
        await restoreOpenDocuments(forServerID: id, workspaceRoot: workspaceRoot)
    }

    func stopServer(id: String, workspaceRoot: URL) {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        intentionalStopKeys.insert(key)
        startingTasks[key]?.cancel()
        startingTasks.removeValue(forKey: key)
        if let conn = sessions[key] {
            lastRecentStderrBySession[key] = conn.sanitizedRecentStderr
            conn.shutdownNow()
        }
        clearDiagnostics(forSessionKey: key)
        clearSessionState(forSessionKey: key)
        activeServerIDs = Set(sessions.values.map(\.serverID))
        if disabledServerKeys.contains(key) {
            runtimeStatesBySession[key] = .disabled
        } else {
            runtimeStatesBySession.removeValue(forKey: key)
        }
    }

    func restartServer(id: String, workspaceRoot: URL) async {
        let key = sessionKey(serverID: id, workspaceRoot: workspaceRoot)
        stopServer(id: id, workspaceRoot: workspaceRoot)
        restartFailureCounts[key] = 0
        intentionalStopKeys.remove(key)
        await startServer(id: id, workspaceRoot: workspaceRoot)
    }

    func capabilities(for language: CodeLanguage, url: URL?, workspaceRoot: URL) -> LSPServerCapabilities? {
        guard let def = serverDefinition(for: language, url: url) else { return nil }
        let key = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[key], conn.isInitialized else { return nil }
        return conn.capabilities
    }

    func completionTriggerCharacters(for language: CodeLanguage, url: URL?, workspaceRoot: URL) -> [String] {
        capabilities(for: language, url: url, workspaceRoot: workspaceRoot)?.completionTriggerCharacters ?? []
    }

    func sanitizedDiagnosticsReport(for serverID: String, workspaceRoot: URL) -> String {
        let key = sessionKey(serverID: serverID, workspaceRoot: workspaceRoot)
        let install = status(for: serverID)
        let runtime = runtimeState(forServerID: serverID, workspaceRoot: workspaceRoot)
        let def = LSPServerCatalog.definition(forID: serverID)
        let conn = sessions[key]
        var lines: [String] = []
        lines.append("Server: \(def?.displayName ?? serverID) (\(serverID))")
        lines.append("Install Status: \(install.executablePath != nil ? "available" : "missing")")
        lines.append("Runtime State: \(String(describing: runtime))")
        if let conn {
            lines.append("Session ID: \(conn.sessionID.uuidString)")
            lines.append("Sync Kind: \(conn.textDocumentSyncKind)")
            let c = conn.capabilities
            lines.append("Capabilities: completion=\(c.completionProvider) resolve=\(c.completionResolveProvider) hover=\(c.hoverProvider) sig=\(c.signatureHelpProvider) def=\(c.definitionProvider) decl=\(c.declarationProvider) typeDef=\(c.typeDefinitionProvider) impl=\(c.implementationProvider) refs=\(c.referencesProvider) docHighlight=\(c.documentHighlightProvider) fmt=\(c.documentFormattingProvider) rangeFmt=\(c.documentRangeFormattingProvider) rename=\(c.renameProvider) prepareRename=\(c.renamePrepareProvider)")
            if let code = conn.lastExitCode {
                lines.append("Last Exit Code: \(code)")
            }
        }
        if let summary = lastExitSummaries[key] {
            lines.append("Last Exit: \(LSPTextUtilities.sanitizeLogMessage(summary))")
        }
        let stderrLines = conn?.sanitizedRecentStderr ?? lastRecentStderrBySession[key] ?? []
        if !stderrLines.isEmpty {
            lines.append("Recent stderr (sanitized):")
            lines.append(contentsOf: stderrLines.map { "  \($0)" })
        }
        return lines.joined(separator: "\n")
    }

    func recordOwnerBufferContent(url: URL, ownerID: UUID, content: String) {
        let dKey = documentKey(url: url)
        bufferUpdateClock &+= 1
        ownerBufferContents[dKey, default: [:]][ownerID] = content
        ownerBufferSequence[dKey, default: [:]][ownerID] = bufferUpdateClock
    }

    func hasDivergingBuffers(for url: URL) -> Bool {
        let dKey = documentKey(url: url)
        guard let map = ownerBufferContents[dKey], map.count > 1 else { return false }
        guard let first = map.values.first else { return false }
        return map.values.contains { !DocumentPolicy.identical(first, $0) }
    }

    func currentDocumentVersion(url: URL, language: CodeLanguage, workspaceRoot: URL) -> Int? {
        guard let def = serverDefinition(for: language, url: url) else { return nil }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        let dKey = documentKey(url: url)
        return openDocumentVersionsBySession[sKey]?[dKey]
    }

    private func restoreOpenDocuments(forServerID serverID: String, workspaceRoot: URL) async {
        guard let def = LSPServerCatalog.definition(forID: serverID),
              let conn = await connection(for: def, workspaceRoot: workspaceRoot) else {
            return
        }
        let sKey = sessionKey(serverID: serverID, workspaceRoot: workspaceRoot)
        let wKey = workspaceKey(workspaceRoot)
        guard let docs = openDocumentMetadataByWorkspace[wKey] else { return }
        for (dKey, meta) in docs {
            guard serverDefinition(for: meta.language, url: meta.url)?.id == serverID,
                  let lspLangID = lspLanguageID(for: meta.language, url: meta.url),
                  let content = latestContent(forDocumentKey: dKey, workspaceKey: wKey) else {
                continue
            }
            syncDocumentImmediately(
                sessionKey: sKey,
                connection: conn,
                url: meta.url,
                languageID: lspLangID,
                content: content
            )
        }
    }

    func allConfiguredServerDefinitions() -> [LSPServerDefinition] {
        LSPServerCatalog.all + CustomLanguageRegistry.shared.allCustomLSPDefinitions()
    }

    func openDocumentReferenceCount(for url: URL) -> Int {
        let dKey = documentKey(url: url)
        return (openDocumentOwners[dKey]?.count ?? 0) + (openDocumentManualRefCounts[dKey] ?? 0)
    }

    func retainOpenDocument(url: URL, ownerID: UUID? = nil) {
        let dKey = documentKey(url: url)
        if let ownerID {
            openDocumentOwners[dKey, default: []].insert(ownerID)
        } else {
            openDocumentManualRefCounts[dKey, default: 0] += 1
        }
    }

    func registerWorkspaceOwner(_ workspaceRoot: URL, ownerID: UUID) {
        let wKey = workspaceRoot.standardized.path
        activeWorkspaceOwners[wKey, default: []].insert(ownerID)
    }

    func unregisterWorkspaceOwner(_ workspaceRoot: URL, ownerID: UUID) {
        let wKey = workspaceRoot.standardized.path
        guard var owners = activeWorkspaceOwners[wKey] else { return }
        owners.remove(ownerID)
        if owners.isEmpty {
            activeWorkspaceOwners.removeValue(forKey: wKey)
            shutdownWorkspaceSessions(for: workspaceRoot)
        } else {
            activeWorkspaceOwners[wKey] = owners
        }
    }

    func latestCachedContent(for url: URL) -> String? {
        latestDocumentContents[documentKey(url: url)]
    }

    func serverDefinition(for language: CodeLanguage, url: URL? = nil) -> LSPServerDefinition? {
        if let custom = CustomLanguageRegistry.shared.config(forURL: url),
           let customDef = custom.lspServerDefinition {
            return customDef
        }
        switch language {
        case .swift:
            return LSPServerCatalog.definition(forID: "sourcekit-lsp")
        case .rust:
            return LSPServerCatalog.definition(forID: "rust-analyzer")
        case .c:
            let clangdDef = LSPServerCatalog.definition(forID: "clangd")
            if let clangdDef, status(for: clangdDef.id).isReady {
                return clangdDef
            }
            if let sourcekitDef = LSPServerCatalog.definition(forID: "sourcekit-lsp"),
               status(for: sourcekitDef.id).isReady {
                return sourcekitDef
            }
            return clangdDef
        case .typescript, .javascript:
            return LSPServerCatalog.definition(forID: "typescript-language-server")
        case .python:
            return LSPServerCatalog.definition(forID: "pyright")
        case .go:
            return LSPServerCatalog.definition(forID: "gopls")
        default:
            return nil
        }
    }

    func lspLanguageID(for language: CodeLanguage, url: URL?) -> String? {
        if let custom = CustomLanguageRegistry.shared.config(forURL: url), !custom.id.isEmpty {
            return custom.id
        }
        switch language {
        case .swift: return "swift"
        case .rust: return "rust"
        case .python: return "python"
        case .typescript:
            let ext = url?.pathExtension.lowercased() ?? ""
            return ext == "tsx" ? "typescriptreact" : "typescript"
        case .javascript:
            let ext = url?.pathExtension.lowercased() ?? ""
            return ext == "jsx" ? "javascriptreact" : "javascript"
        case .go: return "go"
        case .c:
            let ext = url?.pathExtension.lowercased() ?? ""
            if ext == "m" { return "objective-c" }
            if ext == "mm" { return "objective-cpp" }
            return ["cpp", "cc", "cxx", "hpp", "hh"].contains(ext) ? "cpp" : "c"
        default:
            return nil
        }
    }

    // MARK: - Install & Uninstall

    func installServer(id: String) async {
        guard let def = LSPServerCatalog.definition(forID: id) else { return }
        if case .installing = statuses[id] { return }

        lastErrorMessage = nil
        updateInstallProgress(id: id, message: L10n("lsp.status.preparing"), fraction: nil, detail: nil)

        do {
            let dir = LSPStorage.serverDirectory(id: id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            switch def.installStrategy {
            case .systemToolchain(let xcrunTool):
                updateInstallProgress(id: id, message: L10n("lsp.status.detecting"), fraction: nil, detail: nil)
                let exeName = def.executableName
                let resolved = await Task.detached(priority: .userInitiated) {
                    Self.resolveViaXcrun(xcrunTool) ?? Self.findExecutableInCommonPaths(exeName)
                }.value
                if let resolved {
                    statuses[id] = .detected(path: resolved)
                    onServerBecameReady?()
                    return
                }
                throw NSError(
                    domain: "SwiftFlashLSP",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: L10n("lsp.error.xcodeToolsRequired", def.manualInstallHint)]
                )

            case .githubGzipBinary(let urlString, let expectedSHA):
                guard let url = URL(string: urlString) else {
                    throw URLError(.badURL)
                }
                let downloadMsg = L10n("lsp.status.downloading")
                updateInstallProgress(id: id, message: downloadMsg, fraction: 0.0, detail: nil)
                let downloadedFile = try await Self.downloadToTempFile(from: url) { [weak self] fraction, detail in
                    Task { @MainActor [weak self] in
                        self?.updateInstallProgress(id: id, message: downloadMsg, fraction: fraction, detail: detail)
                    }
                }
                defer { try? FileManager.default.removeItem(at: downloadedFile) }

                if let expectedSHA, !expectedSHA.isEmpty {
                    let actual = try await Task.detached(priority: .userInitiated) {
                        try Self.sha256Hex(ofFileAt: downloadedFile)
                    }.value
                    guard actual.lowercased() == expectedSHA.lowercased() else {
                        throw NSError(
                            domain: "SwiftFlashLSP",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: L10n("lsp.error.checksumMismatch")]
                        )
                    }
                }

                updateInstallProgress(id: id, message: L10n("lsp.status.extracting"), fraction: 1.0, detail: nil)
                let destBinary = dir.appendingPathComponent(def.executableName)
                try await Task.detached(priority: .userInitiated) {
                    try Self.extractGzipBinary(fromFile: downloadedFile, to: destBinary)
                }.value
                statuses[id] = .installed(path: destBinary.path)

            case .githubLatestZipBinary(let repo, let assetPrefix, let binaryRelativePath):
                updateInstallProgress(id: id, message: L10n("lsp.status.fetchingRelease"), fraction: nil, detail: nil)
                let downloadURL = try await Self.resolveLatestGitHubAssetURL(
                    repo: repo,
                    prefix: assetPrefix,
                    suffix: ".zip"
                )
                let downloadMsg = L10n("lsp.status.downloading")
                updateInstallProgress(id: id, message: downloadMsg, fraction: 0.0, detail: nil)
                let downloadedZip = try await Self.downloadToTempFile(from: downloadURL) { [weak self] fraction, detail in
                    Task { @MainActor [weak self] in
                        self?.updateInstallProgress(id: id, message: downloadMsg, fraction: fraction, detail: detail)
                    }
                }
                defer { try? FileManager.default.removeItem(at: downloadedZip) }

                updateInstallProgress(id: id, message: L10n("lsp.status.extracting"), fraction: 1.0, detail: nil)
                let extractedBinary = try await Task.detached(priority: .userInitiated) {
                    try Self.extractZipArchive(fromFile: downloadedZip, into: dir, expectedRelativeBinary: binaryRelativePath)
                }.value
                statuses[id] = .installed(path: extractedBinary.path)

            case .npmPackages(let packages, let binaryName):
                guard let npmPath = Self.findExecutableInCommonPaths("npm") else {
                    throw NSError(
                        domain: "SwiftFlashLSP",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: L10n("lsp.error.npmMissing", def.manualInstallHint)]
                    )
                }
                let npmMsg = L10n("lsp.status.installingNpm")
                updateInstallProgress(id: id, message: npmMsg, fraction: nil, detail: packages.joined(separator: " "))
                let binPath = try await Task.detached(priority: .userInitiated) { [weak self] in
                    let weakSelf = self
                    return try Self.runNpmInstall(npmPath: npmPath, prefixDir: dir, packages: packages, binaryName: binaryName) { line in
                        Task { @MainActor in
                            weakSelf?.updateInstallProgress(id: id, message: npmMsg, fraction: nil, detail: line)
                        }
                    }
                }.value
                statuses[id] = .installed(path: binPath.path)

            case .goInstall(let packagePath, let binaryName):
                guard let goPath = Self.findExecutableInCommonPaths("go") else {
                    throw NSError(
                        domain: "SwiftFlashLSP",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: L10n("lsp.error.goMissing", def.manualInstallHint)]
                    )
                }
                let goMsg = L10n("lsp.status.installingGo")
                updateInstallProgress(id: id, message: goMsg, fraction: nil, detail: packagePath)
                let binPath = try await Task.detached(priority: .userInitiated) { [weak self] in
                    let weakSelf = self
                    return try Self.runGoInstall(goPath: goPath, serverDir: dir, packagePath: packagePath, binaryName: binaryName) { line in
                        Task { @MainActor in
                            weakSelf?.updateInstallProgress(id: id, message: goMsg, fraction: nil, detail: line)
                        }
                    }
                }.value
                statuses[id] = .installed(path: binPath.path)
            }
            onServerBecameReady?()
        } catch {
            let msg = error.localizedDescription
            statuses[id] = .failed(msg)
            lastErrorMessage = "\(def.displayName): \(msg)"
        }
    }

    private func updateInstallProgress(id: String, message: String, fraction: Double?, detail: String?) {
        statuses[id] = .installing(LSPInstallProgress(message: message, fraction: fraction, detail: detail))
    }

    func uninstallServer(id: String) {
        shutdownSessions(forServerID: id)
        let dir = LSPStorage.serverDirectory(id: id)
        try? FileManager.default.removeItem(at: dir)
        refreshStatuses()
    }

    // MARK: - Document Lifecycle & LSP Operations

    func ensureSessionAndOpenDocument(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        ownerID: UUID? = nil
    ) async {
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        if let ownerID {
            retainOpenDocument(url: url, ownerID: ownerID)
            openDocumentOwnersByWorkspace[wKey, default: [:]][dKey, default: []].insert(ownerID)
            recordOwnerBufferContent(url: url, ownerID: ownerID, content: content)
        }
        openDocumentMetadataByWorkspace[wKey, default: [:]][dKey] = (url: url, language: language, workspaceRoot: workspaceRoot)
        setLatestContent(content, forDocumentKey: dKey, workspaceKey: wKey)

        await ensureStatusesScanned()
        guard let def = serverDefinition(for: language, url: url),
              let lspLangID = lspLanguageID(for: language, url: url),
              let conn = await connection(for: def, workspaceRoot: workspaceRoot) else {
            return
        }

        if let ownerID, openDocumentOwners[dKey]?.contains(ownerID) != true { return }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        syncDocumentImmediately(
            sessionKey: sKey,
            connection: conn,
            url: url,
            languageID: lspLangID,
            content: latestContent(forDocumentKey: dKey, workspaceKey: wKey) ?? content
        )
    }

    func notifyDocumentChanged(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        incrementalChange: LSPContentChangeEvent? = nil
    ) {
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        setLatestContent(content, forDocumentKey: dKey, workspaceKey: wKey)

        guard let def = serverDefinition(for: language, url: url),
              let lspLangID = lspLanguageID(for: language, url: url) else {
            return
        }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[sKey], conn.isInitialized else { return }

        if let incrementalChange,
           conn.supportsIncrementalSync,
           openDocumentVersionsBySession[sKey]?[dKey] != nil,
           openDocumentReferenceCount(for: url) <= 1,
           pendingIncrementalChangesBySession[sKey]?[dKey]?.isEmpty != true,
           (pendingIncrementalChangesBySession[sKey]?[dKey]?.count ?? 0) < 128 {
            pendingIncrementalChangesBySession[sKey, default: [:]][dKey, default: []].append(incrementalChange)
        } else {
            // An empty batch means full sync is required until the next flush.
            // A later keystroke must not replace an earlier undo or bulk edit.
            pendingIncrementalChangesBySession[sKey, default: [:]][dKey] = []
        }

        let taskKey = "\(sKey)::\(dKey)"
        pendingChangeTasks[taskKey]?.cancel()
        pendingChangeTasks[taskKey] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingChangeTasks.removeValue(forKey: taskKey)
            guard let conn = self.sessions[sKey], conn.isInitialized,
                  let currentText = self.latestContent(forDocumentKey: dKey, workspaceKey: wKey) else { return }
            self.syncDocumentImmediately(
                sessionKey: sKey,
                connection: conn,
                url: url,
                languageID: lspLangID,
                content: currentText
            )
        }
    }

    func notifyDocumentSaved(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL
    ) {
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        setLatestContent(content, forDocumentKey: dKey, workspaceKey: wKey)

        guard let def = serverDefinition(for: language, url: url),
              let lspLangID = lspLanguageID(for: language, url: url) else { return }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[sKey], conn.isInitialized else { return }

        flushPendingChange(sessionKey: sKey, url: url, languageID: lspLangID, content: content, connection: conn)
        conn.didSave(url: url, text: content)
    }

    func notifyDocumentClosed(url: URL, language: CodeLanguage, workspaceRoot: URL, ownerID: UUID? = nil) {
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        if let ownerID {
            if var owners = openDocumentOwners[dKey] {
                owners.remove(ownerID)
                if owners.isEmpty {
                    openDocumentOwners.removeValue(forKey: dKey)
                } else {
                    openDocumentOwners[dKey] = owners
                }
            }
            removeWorkspaceOwner(ownerID, forDocumentKey: dKey, preferredWorkspaceKey: wKey)
            ownerBufferContents[dKey]?.removeValue(forKey: ownerID)
            if ownerBufferContents[dKey]?.isEmpty == true {
                ownerBufferContents.removeValue(forKey: dKey)
            }
            ownerBufferSequence[dKey]?.removeValue(forKey: ownerID)
            if ownerBufferSequence[dKey]?.isEmpty == true {
                ownerBufferSequence.removeValue(forKey: dKey)
            }
        } else if let current = openDocumentManualRefCounts[dKey] {
            if current <= 1 {
                openDocumentManualRefCounts.removeValue(forKey: dKey)
            } else {
                openDocumentManualRefCounts[dKey] = current - 1
            }
        }

        let remainingInWorkspace = remainingReferenceCount(forDocumentKey: dKey, workspaceKey: wKey)
        let remainingGlobally = openDocumentReferenceCount(for: url)

        if remainingInWorkspace > 0 {
            // Another owner in this workspace still has this document open.
            // If we have a surviving owner's buffer content, cancel any pending edits from
            // the closed owner and resync the surviving buffer to the workspace's active sessions.
            if let recovered = bestSurvivingContent(forDocumentKey: dKey, workspaceKey: wKey) {
                let effectiveLanguage = openDocumentMetadataByWorkspace[wKey]?[dKey]?.language ?? language
                let lspLangID = lspLanguageID(for: effectiveLanguage, url: url)
                let workspaceSuffix = "::" + wKey
                for (sKey, conn) in sessions where sKey.hasSuffix(workspaceSuffix) {
                    let taskKey = "\(sKey)::\(dKey)"
                    pendingChangeTasks[taskKey]?.cancel()
                    pendingChangeTasks.removeValue(forKey: taskKey)
                    pendingIncrementalChangesBySession[sKey]?.removeValue(forKey: dKey)
                    if conn.isInitialized,
                       let lspLangID,
                       openDocumentVersionsBySession[sKey]?[dKey] != nil {
                        syncDocumentImmediately(
                            sessionKey: sKey,
                            connection: conn,
                            url: url,
                            languageID: lspLangID,
                            content: recovered
                        )
                    }
                }
                setLatestContent(recovered, forDocumentKey: dKey, workspaceKey: wKey)
            }
            return
        }

        // No remaining owners in this workspace: close this workspace's document state & sessions.
        openDocumentMetadataByWorkspace[wKey]?.removeValue(forKey: dKey)
        if openDocumentMetadataByWorkspace[wKey]?.isEmpty == true {
            openDocumentMetadataByWorkspace.removeValue(forKey: wKey)
        }
        latestDocumentContentsByWorkspace[wKey]?.removeValue(forKey: dKey)
        if latestDocumentContentsByWorkspace[wKey]?.isEmpty == true {
            latestDocumentContentsByWorkspace.removeValue(forKey: wKey)
        }

        let workspaceSuffix = "::" + wKey
        for (sKey, conn) in sessions where sKey.hasSuffix(workspaceSuffix) {
            let taskKey = "\(sKey)::\(dKey)"
            pendingChangeTasks[taskKey]?.cancel()
            pendingChangeTasks.removeValue(forKey: taskKey)

            if openDocumentVersionsBySession[sKey]?.removeValue(forKey: dKey) != nil {
                lastSentDocumentContentsBySession[sKey]?.removeValue(forKey: dKey)
                pendingIncrementalChangesBySession[sKey]?.removeValue(forKey: dKey)
                conn.didClose(url: url)
            }
        }
        let taskTail = "::\(wKey)::\(dKey)"
        for taskKey in Array(pendingChangeTasks.keys) where taskKey.hasSuffix(taskTail) {
            pendingChangeTasks[taskKey]?.cancel()
            pendingChangeTasks.removeValue(forKey: taskKey)
        }

        if remainingGlobally > 0 {
            if let survivingGlobal = bestSurvivingContent(forDocumentKey: dKey, workspaceKey: nil) {
                latestDocumentContents[dKey] = survivingGlobal
            } else {
                latestDocumentContents.removeValue(forKey: dKey)
            }
            return
        }

        latestDocumentContents.removeValue(forKey: dKey)
        ownerBufferContents.removeValue(forKey: dKey)
        ownerBufferSequence.removeValue(forKey: dKey)
        for wk in Array(openDocumentMetadataByWorkspace.keys) {
            openDocumentMetadataByWorkspace[wk]?.removeValue(forKey: dKey)
            if openDocumentMetadataByWorkspace[wk]?.isEmpty == true {
                openDocumentMetadataByWorkspace.removeValue(forKey: wk)
            }
        }
        for wk in Array(latestDocumentContentsByWorkspace.keys) {
            latestDocumentContentsByWorkspace[wk]?.removeValue(forKey: dKey)
            if latestDocumentContentsByWorkspace[wk]?.isEmpty == true {
                latestDocumentContentsByWorkspace.removeValue(forKey: wk)
            }
        }
        for wk in Array(openDocumentOwnersByWorkspace.keys) {
            openDocumentOwnersByWorkspace[wk]?.removeValue(forKey: dKey)
            if openDocumentOwnersByWorkspace[wk]?.isEmpty == true {
                openDocumentOwnersByWorkspace.removeValue(forKey: wk)
            }
        }
        for (sKey, conn) in sessions {
            let taskKey = "\(sKey)::\(dKey)"
            pendingChangeTasks[taskKey]?.cancel()
            pendingChangeTasks.removeValue(forKey: taskKey)

            if openDocumentVersionsBySession[sKey]?.removeValue(forKey: dKey) != nil {
                lastSentDocumentContentsBySession[sKey]?.removeValue(forKey: dKey)
                pendingIncrementalChangesBySession[sKey]?.removeValue(forKey: dKey)
                conn.didClose(url: url)
            }
        }
    }

    private struct PreparedLSPRequestContext {
        let connection: LSPServerConnection
        let sessionKey: String
        let documentKey: String
        let workspaceKey: String
        let languageID: String
    }

    private enum PreparedLSPConnectionResult {
        case ready(PreparedLSPRequestContext)
        case unavailable
        case unsupported(PreparedLSPRequestContext)
    }

    /// Resolves (and starts if needed) an LSP connection, optionally checks a capability predicate,
    /// and flushes pending document changes using the workspace-scoped latest content.
    /// Preserves exact ordering: cache content -> scan/connect -> capability check -> flush.
    private func prepareAutoStartRequest(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        capability: ((LSPServerConnection) -> Bool)? = nil
    ) async -> PreparedLSPConnectionResult {
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        setLatestContent(content, forDocumentKey: dKey, workspaceKey: wKey)

        await ensureStatusesScanned()
        guard let def = serverDefinition(for: language, url: url),
              let lspLangID = lspLanguageID(for: language, url: url),
              let conn = await connection(for: def, workspaceRoot: workspaceRoot) else {
            return .unavailable
        }

        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        let context = PreparedLSPRequestContext(
            connection: conn,
            sessionKey: sKey,
            documentKey: dKey,
            workspaceKey: wKey,
            languageID: lspLangID
        )
        if let capability, !capability(conn) {
            return .unsupported(context)
        }

        flushPendingChange(
            sessionKey: sKey,
            url: url,
            languageID: lspLangID,
            content: latestContent(forDocumentKey: dKey, workspaceKey: wKey) ?? content,
            connection: conn
        )
        return .ready(context)
    }

    /// Uses an already-initialized LSP session without triggering status scans or server startup.
    private func prepareActiveSessionRequest(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        capability: ((LSPServerConnection) -> Bool)? = nil
    ) -> PreparedLSPRequestContext? {
        guard let def = serverDefinition(for: language, url: url),
              let lspLangID = lspLanguageID(for: language, url: url) else {
            return nil
        }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[sKey], conn.isInitialized else {
            return nil
        }
        if let capability, !capability(conn) {
            return nil
        }
        let dKey = documentKey(url: url)
        let wKey = workspaceKey(workspaceRoot)
        setLatestContent(content, forDocumentKey: dKey, workspaceKey: wKey)
        flushPendingChange(
            sessionKey: sKey,
            url: url,
            languageID: lspLangID,
            content: latestContent(forDocumentKey: dKey, workspaceKey: wKey) ?? content,
            connection: conn
        )
        return PreparedLSPRequestContext(
            connection: conn,
            sessionKey: sKey,
            documentKey: dKey,
            workspaceKey: wKey,
            languageID: lspLangID
        )
    }

    private func performScopedRequest<T>(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        capability: @escaping (LSPServerConnection) -> Bool,
        isEmpty: (T) -> Bool,
        operation: (LSPServerConnection) async throws -> T
    ) async -> LSPScopedResult<T>? {
        let uri = LSPTextUtilities.uriString(for: url)
        switch await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: capability
        ) {
        case .unavailable:
            return nil
        case .unsupported(let ctx):
            return LSPScopedResult(
                workspaceRoot: workspaceRoot,
                sessionID: ctx.connection.sessionID,
                documentURI: uri,
                documentVersion: openDocumentVersionsBySession[ctx.sessionKey]?[ctx.documentKey],
                outcome: .failure(.unsupported)
            )
        case .ready(let ctx):
            let version = openDocumentVersionsBySession[ctx.sessionKey]?[ctx.documentKey]
            do {
                let value = try await operation(ctx.connection)
                return LSPScopedResult(
                    workspaceRoot: workspaceRoot,
                    sessionID: ctx.connection.sessionID,
                    documentURI: uri,
                    documentVersion: version,
                    outcome: isEmpty(value) ? .empty : .success(value)
                )
            } catch {
                return LSPScopedResult(
                    workspaceRoot: workspaceRoot,
                    sessionID: ctx.connection.sessionID,
                    documentURI: uri,
                    documentVersion: version,
                    outcome: .failure(Self.classifyError(error))
                )
            }
        }
    }

    func requestCompletionList(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        triggerCharacter: String? = nil,
        workspaceRoot: URL
    ) async -> LSPScopedResult<LSPCompletionList>? {
        await performScopedRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.capabilities.completionProvider },
            isEmpty: { $0.items.isEmpty },
            operation: { conn in
                try await conn.completionList(url: url, line: line, character: character, triggerCharacter: triggerCharacter)
            }
        )
    }

    func resolveCompletionItem(
        _ item: LSPCompletionItem,
        url: URL,
        language: CodeLanguage,
        workspaceRoot: URL
    ) async -> LSPCompletionItem? {
        guard let def = serverDefinition(for: language, url: url) else { return nil }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[sKey], conn.isInitialized, conn.capabilities.completionResolveProvider else {
            return nil
        }
        return try? await conn.completionResolve(item: item)
    }

    func requestNavigation(
        kind: LSPNavigationKind,
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> LSPScopedResult<[LSPLocation]>? {
        await performScopedRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { conn in
                switch kind {
                case .definition: return conn.capabilities.definitionProvider
                case .declaration: return conn.capabilities.declarationProvider
                case .typeDefinition: return conn.capabilities.typeDefinitionProvider
                case .implementation: return conn.capabilities.implementationProvider
                }
            },
            isEmpty: { $0.isEmpty },
            operation: { conn in
                try await conn.navigate(kind: kind, url: url, line: line, character: character)
            }
        )
    }

    func requestDocumentHighlights(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> [LSPDocumentHighlight] {
        guard let ctx = prepareActiveSessionRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.capabilities.documentHighlightProvider }
        ) else {
            return []
        }
        return (try? await ctx.connection.documentHighlight(url: url, line: line, character: character)) ?? []
    }

    func requestRangeFormattingOutcome(
        url: URL,
        language: CodeLanguage,
        content: String,
        range: LSPRange,
        workspaceRoot: URL,
        tabSize: Int = 4,
        insertSpaces: Bool = true
    ) async -> LSPRequestOutcome<[LSPTextEdit]> {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.capabilities.documentRangeFormattingProvider }
        ) else {
            return .failure(.unsupported)
        }
        do {
            let edits = try await ctx.connection.rangeFormatting(url: url, range: range, tabSize: tabSize, insertSpaces: insertSpaces)
            return edits.isEmpty ? .empty : .success(edits)
        } catch {
            return .failure(Self.classifyError(error))
        }
    }

    func resolveCodeAction(
        _ action: LSPCodeAction,
        url: URL,
        language: CodeLanguage,
        workspaceRoot: URL
    ) async -> LSPCodeAction? {
        guard let def = serverDefinition(for: language, url: url) else { return nil }
        let sKey = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        guard let conn = sessions[sKey], conn.isInitialized, conn.capabilities.codeActionResolveProvider else {
            return nil
        }
        return try? await conn.codeActionResolve(action)
    }

    func requestPrepareRenameOutcome(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> LSPRequestOutcome<LSPPrepareRenameResult> {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.capabilities.renameProvider }
        ) else {
            return .failure(.unsupported)
        }
        guard ctx.connection.capabilities.renamePrepareProvider else {
            return .empty
        }
        do {
            if let prep = try await ctx.connection.prepareRename(url: url, line: line, character: character) {
                return .success(prep)
            }
            return .failure(.serverError(L10n("lsp.rename.cannotRenameHere")))
        } catch {
            return .failure(Self.classifyError(error))
        }
    }

    func requestRenameOutcome(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        newName: String,
        workspaceRoot: URL
    ) async -> LSPRequestOutcome<LSPWorkspaceEdit> {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.capabilities.renameProvider }
        ) else {
            return .failure(.unsupported)
        }
        do {
            if let edit = try await ctx.connection.rename(url: url, line: line, character: character, newName: newName), !edit.isEmpty {
                return .success(edit)
            }
            return .empty
        } catch {
            return .failure(Self.classifyError(error))
        }
    }

    private static func classifyError(_ error: Error) -> LSPRequestFailure {
        if error is CancellationError {
            return .cancelled
        }
        if let lspErr = error as? LSPClientError {
            switch lspErr {
            case .processNotRunning: return .serverExited
            case .timeout: return .timedOut
            case .serverError(let msg): return .serverError(msg)
            }
        }
        return .serverError(error.localizedDescription)
    }

    func requestHover(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> LSPHover? {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return nil
        }
        return try? await ctx.connection.hover(url: url, line: line, character: character)
    }

    func requestReferences(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> [LSPLocation] {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }
        return (try? await ctx.connection.references(url: url, line: line, character: character)) ?? []
    }

    func requestFormatting(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL,
        tabSize: Int = 4,
        insertSpaces: Bool = true
    ) async -> [LSPTextEdit]? {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return nil
        }
        return try? await ctx.connection.formatting(url: url, tabSize: tabSize, insertSpaces: insertSpaces)
    }

    func requestDocumentSymbols(
        url: URL,
        language: CodeLanguage,
        content: String,
        workspaceRoot: URL
    ) async -> [LSPDocumentSymbol] {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }
        return (try? await ctx.connection.documentSymbols(url: url)) ?? []
    }

    func requestCodeActions(
        url: URL,
        language: CodeLanguage,
        content: String,
        range: LSPRange,
        diagnostics: [LSPDiagnostic],
        workspaceRoot: URL
    ) async -> [LSPCodeAction] {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }
        return (try? await ctx.connection.codeAction(url: url, range: range, diagnostics: diagnostics)) ?? []
    }

    func requestRename(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        newName: String,
        workspaceRoot: URL
    ) async -> LSPWorkspaceEdit? {
        guard case .ready(let ctx) = await prepareAutoStartRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return nil
        }
        return try? await ctx.connection.rename(url: url, line: line, character: character, newName: newName)
    }

    func requestSemanticTokensRange(
        url: URL,
        language: CodeLanguage,
        content: String,
        range: LSPRange,
        workspaceRoot: URL
    ) async -> [LSPSemanticToken] {
        guard let ctx = prepareActiveSessionRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot,
            capability: { $0.supportsSemanticTokensRange }
        ) else {
            return []
        }
        return (try? await ctx.connection.semanticTokensRange(url: url, range: range)) ?? []
    }

    func requestSignatureHelp(
        url: URL,
        language: CodeLanguage,
        content: String,
        line: Int,
        character: Int,
        workspaceRoot: URL
    ) async -> LSPSignatureHelp? {
        guard let ctx = prepareActiveSessionRequest(
            url: url,
            language: language,
            content: content,
            workspaceRoot: workspaceRoot
        ) else {
            return nil
        }
        return try? await ctx.connection.signatureHelp(url: url, line: line, character: character)
    }

    func requestWorkspaceSymbols(query: String, workspaceRoot: URL) async -> [LSPWorkspaceSymbol] {
        let suffix = "::" + workspaceRoot.standardized.path
        let activeConns = sessions.compactMap { key, conn -> LSPServerConnection? in
            (key.hasSuffix(suffix) && conn.isInitialized) ? conn : nil
        }
        guard !activeConns.isEmpty else { return [] }

        var merged: [LSPWorkspaceSymbol] = []
        var seen = Set<String>()
        for conn in activeConns {
            if let list = try? await conn.workspaceSymbols(query: query) {
                for sym in list where seen.insert(sym.id).inserted {
                    merged.append(sym)
                }
            }
        }
        return merged
    }

    func shutdownAll() {
        for (_, task) in pendingChangeTasks {
            task.cancel()
        }
        pendingChangeTasks.removeAll()
        for (_, task) in startingTasks {
            task.cancel()
        }
        startingTasks.removeAll()
        let sessionKeys = Array(sessions.keys)
        for key in sessionKeys {
            sessions[key]?.shutdownNow()
            clearDiagnostics(forSessionKey: key)
        }
        sessions.removeAll()
        sessionWorkspaceRoots.removeAll()
        publishedDiagnosticURLsBySession.removeAll()
        openDocumentVersionsBySession.removeAll()
        lastSentDocumentContentsBySession.removeAll()
        pendingIncrementalChangesBySession.removeAll()
        openDocumentMetadataByWorkspace.removeAll()
        latestDocumentContentsByWorkspace.removeAll()
        latestDocumentContents.removeAll()
        ownerBufferContents.removeAll()
        ownerBufferSequence.removeAll()
        bufferUpdateClock = 0
        openDocumentOwners.removeAll()
        openDocumentOwnersByWorkspace.removeAll()
        openDocumentManualRefCounts.removeAll()
        activeWorkspaceOwners.removeAll()
        activeServerIDs.removeAll()
    }

    func shutdownWorkspaceSessions(for workspaceRoot: URL) {
        let normalizedRoot = workspaceRoot.standardized
        let wKey = workspaceKey(normalizedRoot)
        let suffix = "::" + normalizedRoot.path
        let keysToRemove = sessions.keys.filter { $0.hasSuffix(suffix) }
        for key in keysToRemove {
            sessions[key]?.shutdownNow()
            clearDiagnostics(forSessionKey: key)
            clearSessionState(forSessionKey: key)
        }
        for key in startingTasks.keys where key.hasSuffix(suffix) {
            startingTasks[key]?.cancel()
            startingTasks.removeValue(forKey: key)
        }
        // Clear any leftover diagnostic records for keys that weren't in `sessions` (e.g. failed during startup).
        for key in publishedDiagnosticURLsBySession.keys where key.hasSuffix(suffix) {
            clearDiagnostics(forSessionKey: key)
        }
        activeServerIDs = Set(sessions.values.map(\.serverID))

        // Drop per-workspace cached metadata & contents for documents with no remaining owners in this workspace.
        let trackedDocs = Set(latestDocumentContentsByWorkspace[wKey]?.keys.map { $0 } ?? [])
            .union(openDocumentMetadataByWorkspace[wKey]?.keys.map { $0 } ?? [])
        for dKey in trackedDocs where remainingReferenceCount(forDocumentKey: dKey, workspaceKey: wKey) == 0 {
            latestDocumentContentsByWorkspace[wKey]?.removeValue(forKey: dKey)
            openDocumentMetadataByWorkspace[wKey]?.removeValue(forKey: dKey)
        }
        if latestDocumentContentsByWorkspace[wKey]?.isEmpty == true {
            latestDocumentContentsByWorkspace.removeValue(forKey: wKey)
        }
        if openDocumentMetadataByWorkspace[wKey]?.isEmpty == true {
            openDocumentMetadataByWorkspace.removeValue(forKey: wKey)
        }

        // Drop cached contents for documents under this workspace that no longer have open references.
        let rootPrefix = normalizedRoot.path.hasSuffix("/") ? normalizedRoot.path : normalizedRoot.path + "/"
        for dKey in Array(latestDocumentContents.keys) {
            if (dKey == normalizedRoot.path || dKey.hasPrefix(rootPrefix)),
               (openDocumentOwners[dKey]?.isEmpty ?? true),
               (openDocumentManualRefCounts[dKey] ?? 0) == 0 {
                latestDocumentContents.removeValue(forKey: dKey)
            }
        }
    }

    private func shutdownSessions(forServerID serverID: String) {
        let prefix = serverID + "::"
        let keysToRemove = sessions.keys.filter { $0.hasPrefix(prefix) }
        for key in keysToRemove {
            sessions[key]?.shutdownNow()
            clearDiagnostics(forSessionKey: key)
            clearSessionState(forSessionKey: key)
        }
        for key in startingTasks.keys where key.hasPrefix(prefix) {
            startingTasks[key]?.cancel()
            startingTasks.removeValue(forKey: key)
        }
        for key in publishedDiagnosticURLsBySession.keys where key.hasPrefix(prefix) {
            clearDiagnostics(forSessionKey: key)
        }
        activeServerIDs = Set(sessions.values.map(\.serverID))
    }

    private func clearDiagnostics(forSessionKey sKey: String) {
        guard let urls = publishedDiagnosticURLsBySession.removeValue(forKey: sKey), !urls.isEmpty else {
            return
        }
        let workspaceRoot = sessionWorkspaceRoots[sKey]
        for stdURL in urls {
            onDiagnosticsReceived?(stdURL, [])
            var userInfo: [String: Any] = ["url": stdURL, "diagnostics": [LSPDiagnostic]()]
            if let workspaceRoot {
                userInfo["workspaceRoot"] = workspaceRoot
            }
            NotificationCenter.default.post(
                name: Self.diagnosticsDidUpdateNotification,
                object: self,
                userInfo: userInfo
            )
        }
    }

    private func clearSessionState(forSessionKey sKey: String) {
        sessions.removeValue(forKey: sKey)
        sessionWorkspaceRoots.removeValue(forKey: sKey)
        openDocumentVersionsBySession.removeValue(forKey: sKey)
        lastSentDocumentContentsBySession.removeValue(forKey: sKey)
        pendingIncrementalChangesBySession.removeValue(forKey: sKey)
        let pendingPrefix = sKey + "::"
        for taskKey in pendingChangeTasks.keys where taskKey.hasPrefix(pendingPrefix) {
            pendingChangeTasks[taskKey]?.cancel()
            pendingChangeTasks.removeValue(forKey: taskKey)
        }
    }

    private func flushPendingChange(
        sessionKey sKey: String,
        url: URL,
        languageID: String,
        content: String,
        connection conn: LSPServerConnection
    ) {
        let dKey = documentKey(url: url)
        let taskKey = "\(sKey)::\(dKey)"
        pendingChangeTasks[taskKey]?.cancel()
        pendingChangeTasks.removeValue(forKey: taskKey)
        syncDocumentImmediately(
            sessionKey: sKey,
            connection: conn,
            url: url,
            languageID: languageID,
            content: content
        )
    }

    private func syncDocumentImmediately(
        sessionKey sKey: String,
        connection conn: LSPServerConnection,
        url: URL,
        languageID: String,
        content: String
    ) {
        let dKey = documentKey(url: url)
        var versions = openDocumentVersionsBySession[sKey] ?? [:]
        var sentContents = lastSentDocumentContentsBySession[sKey] ?? [:]
        let queuedChanges = pendingIncrementalChangesBySession[sKey]?.removeValue(forKey: dKey) ?? []

        if versions[dKey] == nil {
            versions[dKey] = 1
            sentContents[dKey] = content
            openDocumentVersionsBySession[sKey] = versions
            lastSentDocumentContentsBySession[sKey] = sentContents
            conn.didOpen(url: url, languageID: languageID, version: 1, text: content)
        } else if !queuedChanges.isEmpty && conn.supportsIncrementalSync {
            let nextVer = (versions[dKey] ?? 0) + 1
            versions[dKey] = nextVer
            sentContents[dKey] = content
            openDocumentVersionsBySession[sKey] = versions
            lastSentDocumentContentsBySession[sKey] = sentContents
            conn.didChangeIncremental(url: url, version: nextVer, changes: queuedChanges)
        } else if sentContents[dKey].map({ DocumentPolicy.identical($0, content) }) != true {
            let nextVer = (versions[dKey] ?? 0) + 1
            versions[dKey] = nextVer
            sentContents[dKey] = content
            openDocumentVersionsBySession[sKey] = versions
            lastSentDocumentContentsBySession[sKey] = sentContents
            conn.didChange(url: url, version: nextVer, text: content)
        }
    }

    private func connection(for def: LSPServerDefinition, workspaceRoot: URL) async -> LSPServerConnection? {
        let key = sessionKey(serverID: def.id, workspaceRoot: workspaceRoot)
        if disabledServerKeys.contains(key) {
            runtimeStatesBySession[key] = .disabled
            return nil
        }
        if let existing = sessions[key], existing.isInitialized {
            return existing
        }
        if let inFlight = startingTasks[key] {
            return await inFlight.value
        }

        await ensureStatusesScanned()
        // Re-check after awaiting status scan to avoid TOCTOU double-spawning two servers.
        if disabledServerKeys.contains(key) {
            runtimeStatesBySession[key] = .disabled
            return nil
        }
        if let existing = sessions[key], existing.isInitialized {
            return existing
        }
        if let inFlight = startingTasks[key] {
            return await inFlight.value
        }

        let executablePath: String?
        if let known = status(for: def.id).executablePath {
            executablePath = known
        } else if def.executableName.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: def.executableName) {
            executablePath = def.executableName
        } else {
            executablePath = Self.findExecutableInCommonPaths(def.executableName)
        }
        guard let executablePath else {
            runtimeStatesBySession[key] = .notInstalled
            return nil
        }

        if (restartFailureCounts[key] ?? 0) >= Self.maxAutoRestarts {
            return nil
        }

        runtimeStatesBySession[key] = .starting
        intentionalStopKeys.remove(key)

        let startTask = Task<LSPServerConnection?, Never> { [weak self] in
            guard let self else { return nil }
            var createdConn: LSPServerConnection?
            do {
                let conn = try LSPServerConnection(
                    serverID: def.id,
                    executablePath: executablePath,
                    arguments: def.arguments,
                    workspaceRoot: workspaceRoot
                )
                createdConn = conn
                let normalizedRoot = workspaceRoot.standardized
                let sessionID = conn.sessionID
                self.sessionWorkspaceRoots[key] = normalizedRoot
                conn.onDiagnostics = { [weak self, weak conn] uriString, diagnostics in
                    guard let stdURL = LSPTextUtilities.fileURL(fromURI: uriString) else { return }
                    Task { @MainActor [weak self, weak conn] in
                        guard let self, let conn, self.sessions[key] === conn else { return }
                        if diagnostics.isEmpty {
                            self.publishedDiagnosticURLsBySession[key]?.remove(stdURL)
                        } else {
                            self.publishedDiagnosticURLsBySession[key, default: []].insert(stdURL)
                        }
                        self.onDiagnosticsReceived?(stdURL, diagnostics)
                        NotificationCenter.default.post(
                            name: Self.diagnosticsDidUpdateNotification,
                            object: self,
                            userInfo: [
                                "url": stdURL,
                                "diagnostics": diagnostics,
                                "workspaceRoot": normalizedRoot,
                                "sessionID": sessionID
                            ]
                        )
                    }
                }
                conn.onApplyWorkspaceEdit = { [weak self, weak conn] edit, label in
                    Task { @MainActor [weak self, weak conn] in
                        guard let self, let conn, self.sessions[key] === conn else { return }
                        var userInfo: [String: Any] = [
                            "edit": edit,
                            "workspaceRoot": normalizedRoot,
                            "sessionID": sessionID
                        ]
                        if let label {
                            userInfo["label"] = label
                        }
                        NotificationCenter.default.post(
                            name: Self.applyWorkspaceEditNotification,
                            object: self,
                            userInfo: userInfo
                        )
                    }
                }
                conn.onTerminated = { [weak self, weak conn] in
                    Task { @MainActor [weak self, weak conn] in
                        guard let self, let conn, self.sessions[key] === conn else { return }
                        let wasIntentional = self.intentionalStopKeys.remove(key) != nil
                        self.lastRecentStderrBySession[key] = conn.sanitizedRecentStderr
                        self.clearDiagnostics(forSessionKey: key)
                        self.clearSessionState(forSessionKey: key)
                        self.activeServerIDs = Set(self.sessions.values.map(\.serverID))
                        if wasIntentional || self.disabledServerKeys.contains(key) {
                            self.runtimeStatesBySession[key] = self.disabledServerKeys.contains(key) ? .disabled : .notInstalled
                        } else {
                            let failures = (self.restartFailureCounts[key] ?? 0) + 1
                            self.restartFailureCounts[key] = failures
                            let exitCode = conn.lastExitCode.map { "exit \($0)" } ?? "exited unexpectedly"
                            self.lastExitSummaries[key] = "\(def.displayName) \(exitCode)"
                            if failures >= Self.maxAutoRestarts {
                                self.runtimeStatesBySession[key] = .failed(L10n("lsp.error.restartLimitReached", def.displayName))
                            } else {
                                self.runtimeStatesBySession[key] = .failed("\(def.displayName) \(exitCode)")
                            }
                        }
                    }
                }
                try await conn.initialize()
                guard !Task.isCancelled else {
                    conn.shutdownNow()
                    if self.sessions[key] === nil {
                        self.sessionWorkspaceRoots.removeValue(forKey: key)
                    }
                    return nil
                }
                self.sessions[key] = conn
                self.activeServerIDs.insert(def.id)
                self.runtimeStatesBySession[key] = .ready
                self.restartFailureCounts[key] = 0
                return conn
            } catch {
                createdConn?.shutdownNow()
                if self.sessions[key] === nil {
                    self.sessionWorkspaceRoots.removeValue(forKey: key)
                }
                let failures = (self.restartFailureCounts[key] ?? 0) + 1
                self.restartFailureCounts[key] = failures
                let msg = LSPTextUtilities.sanitizeLogMessage(error.localizedDescription)
                self.lastExitSummaries[key] = msg
                self.runtimeStatesBySession[key] = .failed(msg)
                return nil
            }
        }

        startingTasks[key] = startTask
        let result = await startTask.value
        if startingTasks[key] == startTask {
            startingTasks.removeValue(forKey: key)
        }
        return result
    }

    private func sessionKey(serverID: String, workspaceRoot: URL) -> String {
        "\(serverID)::\(workspaceRoot.standardized.path)"
    }

    private func documentKey(url: URL) -> String {
        url.standardized.path
    }

    private func workspaceKey(_ workspaceRoot: URL) -> String {
        workspaceRoot.standardized.path
    }

    private func setLatestContent(_ content: String, forDocumentKey dKey: String, workspaceKey wKey: String) {
        latestDocumentContentsByWorkspace[wKey, default: [:]][dKey] = content
        latestDocumentContents[dKey] = content
    }

    private func latestContent(forDocumentKey dKey: String, workspaceKey wKey: String) -> String? {
        latestDocumentContentsByWorkspace[wKey]?[dKey] ?? latestDocumentContents[dKey]
    }

    private func removeWorkspaceOwner(_ ownerID: UUID, forDocumentKey dKey: String, preferredWorkspaceKey wKey: String) {
        if var owners = openDocumentOwnersByWorkspace[wKey]?[dKey], owners.remove(ownerID) != nil {
            if owners.isEmpty {
                openDocumentOwnersByWorkspace[wKey]?.removeValue(forKey: dKey)
                if openDocumentOwnersByWorkspace[wKey]?.isEmpty == true {
                    openDocumentOwnersByWorkspace.removeValue(forKey: wKey)
                }
            } else {
                openDocumentOwnersByWorkspace[wKey]?[dKey] = owners
            }
            return
        }
        for otherWKey in Array(openDocumentOwnersByWorkspace.keys) {
            if var owners = openDocumentOwnersByWorkspace[otherWKey]?[dKey], owners.remove(ownerID) != nil {
                if owners.isEmpty {
                    openDocumentOwnersByWorkspace[otherWKey]?.removeValue(forKey: dKey)
                    if openDocumentOwnersByWorkspace[otherWKey]?.isEmpty == true {
                        openDocumentOwnersByWorkspace.removeValue(forKey: otherWKey)
                    }
                } else {
                    openDocumentOwnersByWorkspace[otherWKey]?[dKey] = owners
                }
            }
        }
    }

    private func unscopedOwners(forDocumentKey dKey: String) -> Set<UUID> {
        guard let allOwners = openDocumentOwners[dKey], !allOwners.isEmpty else { return [] }
        var scoped = Set<UUID>()
        for docs in openDocumentOwnersByWorkspace.values {
            if let wsOwners = docs[dKey] {
                scoped.formUnion(wsOwners)
            }
        }
        return allOwners.subtracting(scoped)
    }

    private func remainingReferenceCount(forDocumentKey dKey: String, workspaceKey wKey: String) -> Int {
        let wsOwners = openDocumentOwnersByWorkspace[wKey]?[dKey]?.count ?? 0
        let unscoped = unscopedOwners(forDocumentKey: dKey).count
        let manual = openDocumentManualRefCounts[dKey] ?? 0
        return wsOwners + unscoped + manual
    }

    private func bestSurvivingContent(forDocumentKey dKey: String, workspaceKey wKey: String?) -> String? {
        if let wKey {
            let candidates = (openDocumentOwnersByWorkspace[wKey]?[dKey] ?? []).union(unscopedOwners(forDocumentKey: dKey))
            if let map = ownerBufferContents[dKey] {
                let seqs = ownerBufferSequence[dKey] ?? [:]
                let bestID = candidates
                    .filter { map[$0] != nil }
                    .max { lhs, rhs in
                        let lSeq = seqs[lhs] ?? 0
                        let rSeq = seqs[rhs] ?? 0
                        if lSeq != rSeq { return lSeq < rSeq }
                        return lhs.uuidString < rhs.uuidString
                    }
                if let bestID, let content = map[bestID] {
                    return content
                }
            }
            return nil
        }

        if let map = ownerBufferContents[dKey], !map.isEmpty {
            let seqs = ownerBufferSequence[dKey] ?? [:]
            if let bestID = map.keys.max(by: { lhs, rhs in
                let lSeq = seqs[lhs] ?? 0
                let rSeq = seqs[rhs] ?? 0
                if lSeq != rSeq { return lSeq < rSeq }
                return lhs.uuidString < rhs.uuidString
            }), let content = map[bestID] {
                return content
            }
        }

        for otherWKey in latestDocumentContentsByWorkspace.keys.sorted() {
            if let content = latestDocumentContentsByWorkspace[otherWKey]?[dKey] {
                return content
            }
        }
        return nil
    }

    // MARK: - Executable Resolution Helpers

    private nonisolated static func probeAllStatuses() -> [String: LSPServerStatus] {
        var result: [String: LSPServerStatus] = [:]
        for def in LSPServerCatalog.all + CustomLanguageRegistry.shared.allCustomLSPDefinitions() {
            if def.executableName.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: def.executableName) {
                result[def.id] = .detected(path: def.executableName)
            } else if let installedPath = findManagedExecutable(for: def) {
                result[def.id] = .installed(path: installedPath)
            } else if let detectedPath = findSystemExecutable(for: def) {
                result[def.id] = .detected(path: detectedPath)
            } else {
                result[def.id] = .notInstalled
            }
        }
        return result
    }

    private nonisolated static func findManagedExecutable(for def: LSPServerDefinition) -> String? {
        let fm = FileManager.default
        let dir = LSPStorage.serverDirectory(id: def.id)
        let candidates = [
            dir.appendingPathComponent(def.executableName),
            dir.appendingPathComponent("bin").appendingPathComponent(def.executableName),
            dir.appendingPathComponent("node_modules/.bin").appendingPathComponent(def.executableName)
        ]
        for candidate in candidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate.path
        }
        if case .githubLatestZipBinary(_, _, let relativePath) = def.installStrategy,
           let nested = Self.findFile(matchingSuffix: relativePath, under: dir),
           fm.isExecutableFile(atPath: nested.path) {
            return nested.path
        }
        return nil
    }

    private nonisolated static func findSystemExecutable(for def: LSPServerDefinition) -> String? {
        if case .systemToolchain(let xcrunTool) = def.installStrategy,
           let xcrunPath = Self.resolveViaXcrun(xcrunTool) {
            return xcrunPath
        }
        return Self.findExecutableInCommonPaths(def.executableName)
    }

    private nonisolated static func resolveViaXcrun(_ tool: String) -> String? {
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/xcrun",
            arguments: ["--find", tool],
            timeoutSeconds: 8
        )
        guard res.exitCode == 0 else { return nil }
        let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated static func findExecutableInCommonPaths(_ name: String) -> String? {
        let fm = FileManager.default
        for dir in ToolchainEnvironment.searchDirectories() {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Zero-Copy Download & Archive Extraction Helpers

    private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let onProgress: @Sendable (Double?, String) -> Void
        private let continuation: CheckedContinuation<URL, Error>
        private var didResume = false
        private var lastUpdateTime: CFAbsoluteTime = 0

        init(
            onProgress: @escaping @Sendable (Double?, String) -> Void,
            continuation: CheckedContinuation<URL, Error>
        ) {
            self.onProgress = onProgress
            self.continuation = continuation
        }

        private func resumeOnce(_ result: Result<URL, Error>) {
            lock.lock()
            guard !didResume else {
                lock.unlock()
                return
            }
            didResume = true
            lock.unlock()
            continuation.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            let shouldEmit = (now - lastUpdateTime >= 0.08) || totalBytesWritten == totalBytesExpectedToWrite
            if shouldEmit {
                lastUpdateTime = now
            }
            lock.unlock()
            guard shouldEmit else { return }

            let writtenStr = ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)
            if totalBytesExpectedToWrite > 0 {
                let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                let totalStr = ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file)
                let pct = Int((fraction * 100).rounded())
                onProgress(fraction, "\(writtenStr) / \(totalStr) (\(pct)%)")
            } else {
                onProgress(nil, writtenStr)
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                resumeOnce(.failure(NSError(
                    domain: "SwiftFlashLSP",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                )))
                return
            }
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("swiftflash-dl-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: location, to: tempFile)
                resumeOnce(.success(tempFile))
            } catch {
                resumeOnce(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                resumeOnce(.failure(error))
            } else {
                // Safeguard against unexpected completion without didFinishDownloadingTo.
                resumeOnce(.failure(URLError(.unknown)))
            }
        }
    }

    private nonisolated static func downloadToTempFile(
        from url: URL,
        onProgress: @escaping @Sendable (Double?, String) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let delegate = DownloadProgressDelegate(onProgress: onProgress, continuation: continuation)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let task = session.downloadTask(with: request)
            task.resume()
            session.finishTasksAndInvalidate()
        }
    }

    private nonisolated static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func resolveLatestGitHubAssetURL(repo: String, prefix: String, suffix: String) async throws -> URL {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(
                domain: "SwiftFlashLSP",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "GitHub API HTTP \(http.statusCode)"]
            )
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = json["assets"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        for asset in assets {
            if let name = asset["name"] as? String,
               name.hasPrefix(prefix),
               name.hasSuffix(suffix),
               let urlStr = asset["browser_download_url"] as? String,
               let url = URL(string: urlStr) {
                return url
            }
        }
        throw NSError(
            domain: "SwiftFlashLSP",
            code: 404,
            userInfo: [NSLocalizedDescriptionKey: "Matching release asset not found in \(repo)"]
        )
    }

    private nonisolated static func extractGzipBinary(fromFile downloadedFile: URL, to destination: URL) throws {
        let fm = FileManager.default
        let gzURL = destination.appendingPathExtension("gz")
        try? fm.removeItem(at: destination)
        try? fm.removeItem(at: gzURL)
        try fm.copyItem(at: downloadedFile, to: gzURL)

        let res = ProcessRunner.run(
            executablePath: "/usr/bin/gunzip",
            arguments: ["-f", gzURL.path],
            timeoutSeconds: 60
        )
        guard res.exitCode == 0, fm.fileExists(atPath: destination.path) else {
            throw NSError(
                domain: "SwiftFlashLSP",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: res.stderr.isEmpty ? "gunzip failed" : res.stderr]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    private nonisolated static func extractZipArchive(
        fromFile zipURL: URL,
        into directory: URL,
        expectedRelativeBinary: String
    ) throws -> URL {
        let fm = FileManager.default
        // Clean stale artifacts from previous versions before extracting a fresh archive.
        if fm.fileExists(atPath: directory.path) {
            try fm.removeItem(at: directory)
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let res = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", zipURL.path, directory.path],
            timeoutSeconds: 120
        )
        guard res.exitCode == 0 else {
            throw NSError(
                domain: "SwiftFlashLSP",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: res.stderr.isEmpty ? "unzip failed" : res.stderr]
            )
        }

        guard let binaryURL = findFile(matchingSuffix: expectedRelativeBinary, under: directory) else {
            throw NSError(
                domain: "SwiftFlashLSP",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Binary \(expectedRelativeBinary) not found in archive"]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
        return binaryURL
    }

    private nonisolated static func findFile(matchingSuffix suffix: String, under root: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.path.hasSuffix("/" + suffix) || url.lastPathComponent == suffix {
                return url
            }
        }
        return nil
    }

    private nonisolated static func runNpmInstall(
        npmPath: String,
        prefixDir: URL,
        packages: [String],
        binaryName: String,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> URL {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: npmPath)
        proc.arguments = ["install", "--prefix", prefixDir.path, "--no-audit", "--no-fund"] + packages
        let npmDir = URL(fileURLWithPath: npmPath).deletingLastPathComponent().path
        proc.environment = ToolchainEnvironment.augmentedEnvironment(prependDirs: [npmDir])
        let errText = try runProcessStreamingOutput(proc, onLogLine: onLogLine)

        let binURL = prefixDir.appendingPathComponent("node_modules/.bin/\(binaryName)")
        guard proc.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: binURL.path) else {
            throw NSError(domain: "SwiftFlashLSP", code: 20, userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "npm install failed" : errText])
        }
        return binURL
    }

    private nonisolated static func runGoInstall(
        goPath: String,
        serverDir: URL,
        packagePath: String,
        binaryName: String,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> URL {
        let binDir = serverDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: goPath)
        proc.arguments = ["install", "-v", packagePath]
        let goDir = URL(fileURLWithPath: goPath).deletingLastPathComponent().path
        proc.environment = ToolchainEnvironment.augmentedEnvironment(
            prependDirs: [goDir],
            extraVariables: ["GOBIN": binDir.path]
        )
        let errText = try runProcessStreamingOutput(proc, onLogLine: onLogLine)

        let binURL = binDir.appendingPathComponent(binaryName)
        guard proc.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: binURL.path) else {
            throw NSError(domain: "SwiftFlashLSP", code: 21, userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "go install failed" : errText])
        }
        return binURL
    }

    private nonisolated static func runProcessStreamingOutput(
        _ proc: Process,
        timeoutSeconds: TimeInterval = 300,
        onLogLine: @escaping @Sendable (String) -> Void
    ) throws -> String {
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        final class StreamCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var outDecoder = IncrementalLineDecoder()
            private var errDecoder = IncrementalLineDecoder()
            private var errLines: [String] = []
            private var timedOutFlag = false

            var didTimeOut: Bool {
                lock.lock()
                defer { lock.unlock() }
                return timedOutFlag
            }

            func markTimedOut() {
                lock.lock()
                timedOutFlag = true
                lock.unlock()
            }

            func append(_ data: Data, isError: Bool) -> [String] {
                lock.lock()
                defer { lock.unlock() }
                let lines = isError ? errDecoder.append(data) : outDecoder.append(data)
                if isError {
                    errLines.append(contentsOf: lines)
                }
                return lines
            }

            func flushAll() -> ([String], String) {
                lock.lock()
                defer { lock.unlock() }
                let outTail = outDecoder.flush()
                let errTail = errDecoder.flush()
                errLines.append(contentsOf: errTail)
                return (outTail + errTail, errLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        let collector = StreamCollector()
        let forward: @Sendable ([String]) -> Void = { lines in
            if let last = lines.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).last(where: { !$0.isEmpty }) {
                onLogLine(last)
            }
        }

        let readGroup = DispatchGroup()
        let outReadHandle = outPipe.fileHandleForReading
        let errReadHandle = errPipe.fileHandleForReading

        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let timeoutItem = DispatchWorkItem {
            if proc.isRunning {
                collector.markTimedOut()
                ProcessRunner.terminateProcessTree(rootPID: proc.processIdentifier)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            while let chunk = try? outReadHandle.read(upToCount: 16384), !chunk.isEmpty {
                forward(collector.append(chunk, isError: false))
            }
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            while let chunk = try? errReadHandle.read(upToCount: 16384), !chunk.isEmpty {
                forward(collector.append(chunk, isError: true))
            }
        }

        proc.waitUntilExit()
        timeoutItem.cancel()
        _ = readGroup.wait(timeout: .now() + 2.0)
        try? outReadHandle.close()
        try? errReadHandle.close()

        let (tailLines, errSummary) = collector.flushAll()
        forward(tailLines)

        if collector.didTimeOut {
            throw NSError(
                domain: "SwiftFlashLSP",
                code: 22,
                userInfo: [NSLocalizedDescriptionKey: "Installation timed out after \(Int(timeoutSeconds))s"]
            )
        }
        return errSummary
    }
}
