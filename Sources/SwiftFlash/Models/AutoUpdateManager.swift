import AppKit
import Combine
import CryptoKit
import Foundation

// MARK: - Semantic Version

struct SemanticVersion: Equatable, Comparable, Hashable, Codable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty, !trimmed.contains("-"), !trimmed.contains("+") else {
            return nil
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let val = Int(part), val >= 0 else {
                return nil
            }
            nums.append(val)
        }
        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums[2]
    }

    var stringValue: String {
        "\(major).\(minor).\(patch)"
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

// MARK: - Models & Errors

struct UpdateRelease: Equatable, Codable, Sendable {
    let version: String
    let tagName: String
    let downloadURL: URL
    let sha256: String
    let htmlURL: URL
    let releaseNotes: String
    let assetSize: Int64?
}

struct StagedUpdateMetadata: Equatable, Codable, Sendable {
    let release: UpdateRelease
    let stagedAt: Date
}

enum AutoUpdateState: Equatable, Sendable {
    case idle
    case checking
    case downloading(version: String, progress: Double?)
    case readyToRestart(UpdateRelease)
    case upToDate(checkedAt: Date)
    case failed(message: String)
}

enum AutoUpdateInstallability: Equatable, Sendable {
    case canReplaceInPlace(targetAppURL: URL)
    case notAnAppBundle
    case appTranslocated
    case readOnlyVolume
    case notWritable(path: String)
}

enum AutoUpdateError: LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case httpStatus(Int)
    case rateLimited
    case invalidReleasePayload(String)
    case missingAsset(String)
    case missingChecksum
    case checksumMismatch(expected: String, actual: String)
    case downloadTooLarge
    case unsafeArchive(String)
    case extractionFailed(String)
    case invalidBundle(String)
    case signatureVerificationFailed(String)
    case helperLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid URL: \(url)"
        case .httpStatus(let code):
            return "HTTP \(code)"
        case .rateLimited:
            return "GitHub API rate limit reached"
        case .invalidReleasePayload(let detail):
            return "Invalid release metadata: \(detail)"
        case .missingAsset(let name):
            return "Missing release asset: \(name)"
        case .missingChecksum:
            return "Release is missing SHA-256 checksum"
        case .checksumMismatch:
            return "SHA-256 checksum verification failed"
        case .downloadTooLarge:
            return "Update archive exceeds maximum allowed size"
        case .unsafeArchive(let reason):
            return "Unsafe update archive: \(reason)"
        case .extractionFailed(let reason):
            return "Failed to extract update archive: \(reason)"
        case .invalidBundle(let reason):
            return "Invalid application bundle: \(reason)"
        case .signatureVerificationFailed(let reason):
            return "Code signature verification failed: \(reason)"
        case .helperLaunchFailed(let reason):
            return "Failed to launch update helper: \(reason)"
        }
    }
}

// MARK: - GitHub Releases API Decoding

struct GitHubReleaseAsset: Decodable, Sendable {
    let name: String
    let size: Int64
    let digest: String?
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case digest
        case browserDownloadURL = "browser_download_url"
    }
}

struct GitHubReleaseResponse: Decodable, Sendable {
    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let htmlURL: String?
    let body: String?
    let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case draft
        case prerelease
        case htmlURL = "html_url"
        case body
        case assets
    }
}

// MARK: - Transport Protocol & URLSession Implementation

enum ReleaseFetchResult: Sendable {
    case notModified
    case fetched(data: Data, etag: String?)
}

protocol AutoUpdateTransport: Sendable {
    func fetchLatestRelease(url: URL, etag: String?, userAgent: String) async throws -> ReleaseFetchResult
    func fetchText(url: URL, userAgent: String) async throws -> String
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        userAgent: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws
}

final class URLSessionAutoUpdateTransport: AutoUpdateTransport, Sendable {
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

    private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destinationURL: URL
        private let maxBytes: Int64
        private let onProgress: @Sendable (Double?) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var hasResumed = false
        private var movedFile = false
        private var lastReportedFraction: Double = -1
        private var lastReportTime: TimeInterval = 0
        private var deferredError: Error?

        init(
            destinationURL: URL,
            maxBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) {
            self.destinationURL = destinationURL
            self.maxBytes = maxBytes
            self.onProgress = onProgress
        }

        func attachContinuation(_ cont: CheckedContinuation<Void, Error>) {
            lock.lock()
            self.continuation = cont
            lock.unlock()
        }

        private func resumeOnce(_ result: Result<Void, Error>) {
            lock.lock()
            guard !hasResumed else {
                lock.unlock()
                return
            }
            hasResumed = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            switch result {
            case .success:
                cont?.resume()
            case .failure(let error):
                cont?.resume(throwing: error)
            }
        }

        private func recordDeferredError(_ error: Error) {
            lock.lock()
            if deferredError == nil {
                deferredError = error
            }
            lock.unlock()
        }

        private func takeDeferredError() -> Error? {
            lock.lock()
            defer { lock.unlock() }
            let err = deferredError
            deferredError = nil
            return err
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if request.url?.scheme?.lowercased() == "https" {
                completionHandler(request)
            } else {
                recordDeferredError(AutoUpdateError.invalidURL(request.url?.absoluteString ?? ""))
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes) {
                recordDeferredError(AutoUpdateError.downloadTooLarge)
                downloadTask.cancel()
                return
            }
            guard totalBytesExpectedToWrite > 0 else { return }
            let fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
            let now = ProcessInfo.processInfo.systemUptime
            let shouldReport: Bool
            lock.lock()
            if fraction >= 1.0 || (fraction - lastReportedFraction >= 0.05) || (now - lastReportTime >= 0.15) {
                lastReportedFraction = fraction
                lastReportTime = now
                shouldReport = true
            } else {
                shouldReport = false
            }
            lock.unlock()
            if shouldReport {
                onProgress(fraction)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse {
                if http.statusCode == 403 || http.statusCode == 429 {
                    recordDeferredError(AutoUpdateError.rateLimited)
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    recordDeferredError(AutoUpdateError.httpStatus(http.statusCode))
                    return
                }
            }
            do {
                let fm = FileManager.default
                let parent = destinationURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                let attrs = try fm.attributesOfItem(atPath: location.path)
                if let size = (attrs[.size] as? NSNumber)?.int64Value, size > maxBytes {
                    recordDeferredError(AutoUpdateError.downloadTooLarge)
                    return
                }
                try fm.moveItem(at: location, to: destinationURL)
                lock.lock()
                movedFile = true
                lock.unlock()
            } catch {
                recordDeferredError(error)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            defer { session.finishTasksAndInvalidate() }
            if let deferred = takeDeferredError() {
                resumeOnce(.failure(deferred))
                return
            }
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    resumeOnce(.failure(CancellationError()))
                } else {
                    resumeOnce(.failure(error))
                }
                return
            }
            lock.lock()
            let didMove = movedFile
            lock.unlock()
            if didMove {
                onProgress(1.0)
                resumeOnce(.success(()))
            } else {
                resumeOnce(.failure(AutoUpdateError.invalidReleasePayload("Download completed without file")))
            }
        }
    }

    func fetchLatestRelease(url: URL, etag: String?, userAgent: String) async throws -> ReleaseFetchResult {
        guard AutoUpdateManager.isAllowedHTTPSURL(url) else {
            throw AutoUpdateError.invalidURL(url.absoluteString)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AutoUpdateError.invalidReleasePayload("Non-HTTP response")
        }
        if http.statusCode == 304 {
            return .notModified
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            throw AutoUpdateError.rateLimited
        }
        guard (200...299).contains(http.statusCode) else {
            throw AutoUpdateError.httpStatus(http.statusCode)
        }
        let newETag = http.value(forHTTPHeaderField: "ETag")
        return .fetched(data: data, etag: newETag)
    }

    func fetchText(url: URL, userAgent: String) async throws -> String {
        guard AutoUpdateManager.isAllowedHTTPSURL(url) else {
            throw AutoUpdateError.invalidURL(url.absoluteString)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AutoUpdateError.invalidReleasePayload("Non-HTTP checksum response")
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            throw AutoUpdateError.rateLimited
        }
        guard (200...299).contains(http.statusCode) else {
            throw AutoUpdateError.httpStatus(http.statusCode)
        }
        guard data.count <= 16_384, let text = String(data: data, encoding: .utf8) else {
            throw AutoUpdateError.missingChecksum
        }
        return text
    }

    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        userAgent: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard AutoUpdateManager.isAllowedHTTPSURL(url) else {
            throw AutoUpdateError.invalidURL(url.absoluteString)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let delegate = FileDownloadDelegate(destinationURL: destinationURL, maxBytes: maxBytes, onProgress: onProgress)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.attachContinuation(cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

// MARK: - AutoUpdateManager

@MainActor
final class AutoUpdateManager: ObservableObject {
    static let shared = AutoUpdateManager()

    nonisolated static let officialReleaseAPIURL = URL(string: "https://api.github.com/repos/funny-dog/SwiftFlash/releases/latest")!
    nonisolated static let officialReleasesPageURL = URL(string: "https://github.com/funny-dog/SwiftFlash/releases")!
    nonisolated static let expectedBundleIdentifier = "dev.swiftflash.ide"
    nonisolated static let expectedAppBundleName = "SwiftFlash.app"
    nonisolated static let expectedExecutableName = "SwiftFlash"
    nonisolated static let expectedSigningAuthority = "SwiftFlash Self-Signed"
    nonisolated static let defaultCheckInterval: TimeInterval = 2 * 60 * 60
    nonisolated static let initialLaunchDelay: TimeInterval = 4
    nonisolated static let autoCheckDefaultsKey = "swiftflash.autoUpdate.enabled"

    nonisolated static let maxDownloadBytes: Int64 = 200 * 1024 * 1024
    nonisolated static let maxExtractedFiles = 5_000
    nonisolated static let maxExtractedBytes: Int64 = 300 * 1024 * 1024

    static var defaultUpdatesDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent(expectedBundleIdentifier, isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
            .standardizedFileURL
    }

    typealias BundleVerifier = @Sendable (
        _ appURL: URL,
        _ expectedVersion: String,
        _ expectedBundleID: String,
        _ currentAppURL: URL?
    ) throws -> Void

    typealias SwapLauncher = @Sendable (
        _ scriptURL: URL,
        _ arguments: [String]
    ) throws -> Void

    private let releaseAPIURL: URL
    private let userDefaults: UserDefaults
    private let updatesRootDirectory: URL
    private let currentVersion: SemanticVersion
    private let currentBuild: String
    private let currentAppBundleURL: URL
    private let transport: AutoUpdateTransport
    private let checkInterval: TimeInterval
    private let initialDelay: TimeInterval
    private let bundleVerifier: BundleVerifier
    private let swapLauncher: SwapLauncher
    private let restartPreparer: @MainActor () -> Bool
    private let cancelPreparedRestart: @MainActor () -> Void
    private let terminateApp: @MainActor () -> Void
    private let installabilityChecker: @Sendable (URL) -> AutoUpdateInstallability
    private let alertPresenter: (@MainActor (_ title: String, _ message: String, _ releaseURL: URL?, _ revealURL: URL?) -> Void)?

    private var pollingTask: Task<Void, Never>?
    private var activeCheckTask: Task<Void, Never>?
    private var lastETag: String?
    private var lastReleasePayload: Data?
    private var dismissedVersion: String?

    @Published var automaticallyCheckForUpdates: Bool {
        didSet {
            userDefaults.set(automaticallyCheckForUpdates, forKey: Self.autoCheckDefaultsKey)
            if automaticallyCheckForUpdates {
                startBackgroundPollingIfEligible()
            } else {
                stopBackgroundPolling()
            }
        }
    }

    @Published private(set) var state: AutoUpdateState = .idle
    @Published private(set) var isBannerDismissedForSession: Bool = false
    @Published private(set) var isManualCheckActive: Bool = false
    @Published private(set) var lastCheckedAt: Date? = nil

    var currentVersionString: String { currentVersion.stringValue }
    var currentBuildString: String { currentBuild }

    var readyRelease: UpdateRelease? {
        if case .readyToRestart(let release) = state {
            return release
        }
        return nil
    }

    var shouldShowTopRightRestartButton: Bool {
        readyRelease != nil && !isBannerDismissedForSession
    }

    var userAgent: String {
        "SwiftFlash/\(currentVersion.stringValue) (macOS; arm64)"
    }

    private convenience init() {
        let plistVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let version = SemanticVersion(parsing: plistVersion) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        self.init(
            releaseAPIURL: Self.officialReleaseAPIURL,
            userDefaults: .standard,
            updatesDirectory: Self.defaultUpdatesDirectory,
            currentVersion: version,
            currentBuild: build,
            currentAppBundleURL: Bundle.main.bundleURL,
            transport: URLSessionAutoUpdateTransport(),
            checkInterval: Self.defaultCheckInterval,
            initialDelay: Self.initialLaunchDelay,
            bundleVerifier: Self.verifyStagedAppBundle,
            swapLauncher: Self.defaultSwapLauncher,
            restartPreparer: {
                if let delegate = NSApp.delegate as? AppDelegate {
                    return delegate.prepareForRestart()
                }
                return true
            },
            cancelPreparedRestart: {
                if let delegate = NSApp.delegate as? AppDelegate {
                    delegate.cancelPreparedRestart()
                }
            },
            terminateApp: {
                NSApp.terminate(nil)
            },
            installabilityChecker: Self.checkInstallability,
            alertPresenter: nil
        )
    }

    init(
        releaseAPIURL: URL,
        userDefaults: UserDefaults,
        updatesDirectory: URL,
        currentVersion: SemanticVersion,
        currentBuild: String = "1",
        currentAppBundleURL: URL,
        transport: AutoUpdateTransport,
        checkInterval: TimeInterval = AutoUpdateManager.defaultCheckInterval,
        initialDelay: TimeInterval = AutoUpdateManager.initialLaunchDelay,
        bundleVerifier: @escaping BundleVerifier = AutoUpdateManager.verifyStagedAppBundle,
        swapLauncher: @escaping SwapLauncher = AutoUpdateManager.defaultSwapLauncher,
        restartPreparer: @escaping @MainActor () -> Bool = { true },
        cancelPreparedRestart: @escaping @MainActor () -> Void = {},
        terminateApp: @escaping @MainActor () -> Void = {},
        installabilityChecker: @escaping @Sendable (URL) -> AutoUpdateInstallability = AutoUpdateManager.checkInstallability,
        alertPresenter: (@MainActor (_ title: String, _ message: String, _ releaseURL: URL?, _ revealURL: URL?) -> Void)? = nil
    ) {
        self.releaseAPIURL = releaseAPIURL
        self.userDefaults = userDefaults
        self.updatesRootDirectory = updatesDirectory.standardizedFileURL
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.currentAppBundleURL = currentAppBundleURL.standardizedFileURL
        self.transport = transport
        self.checkInterval = checkInterval
        self.initialDelay = initialDelay
        self.bundleVerifier = bundleVerifier
        self.swapLauncher = swapLauncher
        self.restartPreparer = restartPreparer
        self.cancelPreparedRestart = cancelPreparedRestart
        self.terminateApp = terminateApp
        self.installabilityChecker = installabilityChecker
        self.alertPresenter = alertPresenter

        if userDefaults.object(forKey: Self.autoCheckDefaultsKey) == nil {
            self.automaticallyCheckForUpdates = true
        } else {
            self.automaticallyCheckForUpdates = userDefaults.bool(forKey: Self.autoCheckDefaultsKey)
        }
    }

    // MARK: - Polling Lifecycle

    func startBackgroundPollingIfEligible() {
        cleanupStaleStagedUpdates()
        guard pollingTask == nil else { return }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard currentAppBundleURL.pathExtension == "app" else { return }
        guard automaticallyCheckForUpdates else { return }

        let delay = initialDelay
        let interval = checkInterval
        pollingTask = Task { [weak self] in
            do {
                if delay > 0 {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkForUpdates(userInitiated: false)
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(60, interval) * 1_000_000_000))
                } catch {
                    return
                }
            }
        }
    }

    func stopBackgroundPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        activeCheckTask?.cancel()
        activeCheckTask = nil
    }

    // MARK: - Update Check & Download Flow

    func checkForUpdates(userInitiated: Bool) async {
        if case .checking = state {
            if userInitiated {
                isManualCheckActive = true
                isBannerDismissedForSession = false
            }
            return
        }
        if case .downloading = state {
            if userInitiated {
                isManualCheckActive = true
                isBannerDismissedForSession = false
            }
            return
        }

        let previousReadyRelease = readyRelease
        if userInitiated {
            isManualCheckActive = true
            isBannerDismissedForSession = false
            dismissedVersion = nil
        }

        state = .checking
        let transport = self.transport
        let apiURL = self.releaseAPIURL
        let ua = self.userAgent
        let etag = self.lastETag
        let currentVer = self.currentVersion
        let updatesRoot = self.updatesRootDirectory
        let currentAppURL = self.currentAppBundleURL
        let verifier = self.bundleVerifier

        do {
            let fetchResult = try await transport.fetchLatestRelease(url: apiURL, etag: etag, userAgent: ua)
            if Task.isCancelled { return }

            let payload: Data
            switch fetchResult {
            case .notModified:
                guard let cached = lastReleasePayload else {
                    lastCheckedAt = Date()
                    if let prev = previousReadyRelease {
                        state = .readyToRestart(prev)
                    } else {
                        state = userInitiated ? .upToDate(checkedAt: Date()) : .idle
                    }
                    isManualCheckActive = false
                    return
                }
                payload = cached
            case .fetched(let data, let newETag):
                self.lastETag = newETag
                self.lastReleasePayload = data
                payload = data
            }

            let resolved = try await Self.resolveRelease(
                from: payload,
                currentVersion: currentVer,
                fetchChecksumText: { url in
                    try await transport.fetchText(url: url, userAgent: ua)
                }
            )
            if Task.isCancelled { return }

            let now = Date()
            lastCheckedAt = now

            guard let release = resolved else {
                cleanupStaleStagedUpdates()
                if let prev = previousReadyRelease,
                   let prevVer = SemanticVersion(parsing: prev.version),
                   prevVer > currentVer {
                    state = .readyToRestart(prev)
                } else {
                    state = userInitiated ? .upToDate(checkedAt: now) : .idle
                }
                isManualCheckActive = false
                return
            }

            // Skip re-download if this exact verified release is already staged on disk.
            if Self.hasValidStagedUpdate(
                for: release,
                updatesRoot: updatesRoot,
                expectedBundleID: Self.expectedBundleIdentifier,
                currentAppURL: currentAppURL,
                verifyBundle: verifier
            ) {
                if dismissedVersion != release.version {
                    isBannerDismissedForSession = false
                }
                state = .readyToRestart(release)
                isManualCheckActive = false
                return
            }

            state = .downloading(version: release.version, progress: nil)

            let fm = FileManager.default
            let downloadsDir = updatesRoot.appendingPathComponent("downloads", isDirectory: true)
            try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
            let zipURL = downloadsDir.appendingPathComponent("SwiftFlash-v\(release.version).zip")
            defer { try? fm.removeItem(at: zipURL) }

            let releaseVersion = release.version
            try await transport.downloadFile(
                from: release.downloadURL,
                to: zipURL,
                maxBytes: Self.maxDownloadBytes,
                userAgent: ua,
                onProgress: { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading(let activeVer, _) = self.state, activeVer == releaseVersion {
                            self.state = .downloading(version: releaseVersion, progress: fraction)
                        }
                    }
                }
            )
            if Task.isCancelled { return }

            _ = try await Task.detached(priority: .utility) {
                try Self.extractAndStageUpdate(
                    zipURL: zipURL,
                    release: release,
                    stagingRoot: updatesRoot,
                    expectedBundleID: Self.expectedBundleIdentifier,
                    currentAppURL: currentAppURL,
                    verifyBundle: verifier
                )
            }.value
            if Task.isCancelled { return }

            if dismissedVersion != release.version || userInitiated {
                isBannerDismissedForSession = false
            }
            state = .readyToRestart(release)
            isManualCheckActive = false
        } catch is CancellationError {
            if let prev = previousReadyRelease {
                state = .readyToRestart(prev)
            } else {
                state = .idle
            }
            isManualCheckActive = false
        } catch {
            if let prev = previousReadyRelease, !userInitiated {
                state = .readyToRestart(prev)
            } else if userInitiated {
                state = .failed(message: error.localizedDescription)
            } else {
                state = .idle
            }
            isManualCheckActive = false
        }
    }

    func dismissTopRightBannerForSession() {
        isBannerDismissedForSession = true
        dismissedVersion = readyRelease?.version
    }

    func openReleaseNotes() {
        let target = readyRelease?.htmlURL ?? Self.officialReleasesPageURL
        NSWorkspace.shared.open(target)
    }

    // MARK: - Restart & Apply Update

    func restartAndApplyUpdate() {
        guard let release = readyRelease else { return }
        let versionDir = Self.stagedVersionDirectory(for: release.version, updatesRoot: updatesRootDirectory)
        let stagedApp = versionDir.appendingPathComponent(Self.expectedAppBundleName, isDirectory: true)

        guard FileManager.default.fileExists(atPath: stagedApp.path) else {
            state = .failed(message: AutoUpdateError.invalidBundle("Staged update bundle is missing").localizedDescription)
            presentAlert(
                title: L10n("update.alert.applyFailedTitle"),
                message: AutoUpdateError.invalidBundle("Staged update bundle is missing").localizedDescription,
                releaseURL: release.htmlURL,
                revealURL: nil
            )
            return
        }

        let installability = installabilityChecker(currentAppBundleURL)
        let targetAppURL: URL
        switch installability {
        case .canReplaceInPlace(let resolvedTarget):
            targetAppURL = resolvedTarget
        case .notAnAppBundle:
            presentAlert(
                title: L10n("update.alert.cannotReplaceTitle"),
                message: L10n("update.alert.notAppBundle"),
                releaseURL: release.htmlURL,
                revealURL: stagedApp
            )
            return
        case .appTranslocated:
            presentAlert(
                title: L10n("update.alert.cannotReplaceTitle"),
                message: L10n("update.alert.appTranslocated"),
                releaseURL: release.htmlURL,
                revealURL: stagedApp
            )
            return
        case .readOnlyVolume:
            presentAlert(
                title: L10n("update.alert.cannotReplaceTitle"),
                message: L10n("update.alert.readOnlyVolume"),
                releaseURL: release.htmlURL,
                revealURL: stagedApp
            )
            return
        case .notWritable(let path):
            presentAlert(
                title: L10n("update.alert.cannotReplaceTitle"),
                message: L10n("update.alert.notWritableFormat", path),
                releaseURL: release.htmlURL,
                revealURL: stagedApp
            )
            return
        }

        // Re-verify staged bundle right before swapping.
        do {
            try bundleVerifier(stagedApp, release.version, Self.expectedBundleIdentifier, targetAppURL)
        } catch {
            try? FileManager.default.removeItem(at: versionDir)
            let msg = error.localizedDescription
            state = .failed(message: msg)
            presentAlert(
                title: L10n("update.alert.applyFailedTitle"),
                message: msg,
                releaseURL: release.htmlURL,
                revealURL: nil
            )
            return
        }

        // Prompt for unsaved changes across all windows BEFORE spawning the swap helper.
        guard restartPreparer() else {
            return
        }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: updatesRootDirectory, withIntermediateDirectories: true)
            let scriptURL = updatesRootDirectory.appendingPathComponent("apply-update.sh")
            try Self.swapHelperScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let logURL = updatesRootDirectory.appendingPathComponent("update.log")
            let parentPID = String(ProcessInfo.processInfo.processIdentifier)
            let args = [
                scriptURL.path,
                parentPID,
                stagedApp.path,
                targetAppURL.path,
                versionDir.path,
                logURL.path
            ]
            try swapLauncher(scriptURL, args)
        } catch {
            cancelPreparedRestart()
            let msg = AutoUpdateError.helperLaunchFailed(error.localizedDescription).localizedDescription
            state = .failed(message: msg)
            presentAlert(
                title: L10n("update.alert.applyFailedTitle"),
                message: msg,
                releaseURL: release.htmlURL,
                revealURL: stagedApp
            )
            return
        }

        terminateApp()
    }

    private func presentAlert(title: String, message: String, releaseURL: URL?, revealURL: URL?) {
        if let alertPresenter {
            alertPresenter(title, message, releaseURL, revealURL)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L10n("common.cancel"))
        if releaseURL != nil {
            alert.addButton(withTitle: L10n("update.alert.openReleasePage"))
        }
        if revealURL != nil {
            alert.addButton(withTitle: L10n("update.alert.revealUpdate"))
        }
        let response = alert.runModal()
        if response == .alertSecondButtonReturn, let releaseURL {
            NSWorkspace.shared.open(releaseURL)
        } else if response == .alertThirdButtonReturn, let revealURL {
            NSWorkspace.shared.activateFileViewerSelecting([revealURL])
        }
    }

    // MARK: - Staged Directory Helpers

    nonisolated static func stagedBaseDirectory(updatesRoot: URL) -> URL {
        updatesRoot.appendingPathComponent("staged", isDirectory: true)
    }

    nonisolated static func stagedVersionDirectory(for version: String, updatesRoot: URL) -> URL {
        stagedBaseDirectory(updatesRoot: updatesRoot).appendingPathComponent("v\(version)", isDirectory: true)
    }

    func cleanupStaleStagedUpdates() {
        let fm = FileManager.default
        let base = Self.stagedBaseDirectory(updatesRoot: updatesRootDirectory)
        guard let children = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for child in children {
            let name = child.lastPathComponent
            if let version = SemanticVersion(parsing: name) {
                if version <= currentVersion {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }

    nonisolated static func hasValidStagedUpdate(
        for release: UpdateRelease,
        updatesRoot: URL,
        expectedBundleID: String,
        currentAppURL: URL?,
        verifyBundle: BundleVerifier
    ) -> Bool {
        let fm = FileManager.default
        let versionDir = stagedVersionDirectory(for: release.version, updatesRoot: updatesRoot)
        let metaURL = versionDir.appendingPathComponent("staged.json")
        let appURL = versionDir.appendingPathComponent(expectedAppBundleName, isDirectory: true)
        guard fm.fileExists(atPath: appURL.path),
              let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(StagedUpdateMetadata.self, from: metaData),
              meta.release.version == release.version,
              meta.release.sha256.lowercased() == release.sha256.lowercased() else {
            return false
        }
        do {
            try verifyBundle(appURL, release.version, expectedBundleID, currentAppURL)
            return true
        } catch {
            try? fm.removeItem(at: versionDir)
            return false
        }
    }

    // MARK: - Pure Parsing & Resolution Helpers

    nonisolated static func isAllowedHTTPSURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https", let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    nonisolated static func isValidSHA256Hex(_ raw: String) -> Bool {
        raw.count == 64 && raw.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)     // 0-9
                || (scalar.value >= 65 && scalar.value <= 70)  // A-F
                || (scalar.value >= 97 && scalar.value <= 102) // a-f
        }
    }

    nonisolated static func parseSHA256FromDigest(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("sha256:") else { return nil }
        let hex = String(trimmed.dropFirst("sha256:".count)).lowercased()
        return isValidSHA256Hex(hex) ? hex : nil
    }

    nonisolated static func parseSHA256FileContent(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first else { return nil }
        let hex = firstToken.lowercased()
        return isValidSHA256Hex(hex) ? hex : nil
    }

    nonisolated static func resolveRelease(
        from data: Data,
        currentVersion: SemanticVersion,
        fetchChecksumText: @Sendable (URL) async throws -> String
    ) async throws -> UpdateRelease? {
        let response: GitHubReleaseResponse
        do {
            response = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
        } catch {
            throw AutoUpdateError.invalidReleasePayload(error.localizedDescription)
        }

        if response.draft || response.prerelease {
            return nil
        }
        guard let remoteVersion = SemanticVersion(parsing: response.tagName) else {
            throw AutoUpdateError.invalidReleasePayload("Unrecognized tag_name: \(response.tagName)")
        }
        if remoteVersion <= currentVersion {
            return nil
        }

        let versionStr = remoteVersion.stringValue
        let expectedZipName = "SwiftFlash-v\(versionStr).zip"
        guard let zipAsset = response.assets.first(where: { $0.name == expectedZipName }) else {
            throw AutoUpdateError.missingAsset(expectedZipName)
        }
        if zipAsset.size > maxDownloadBytes {
            throw AutoUpdateError.downloadTooLarge
        }
        guard let downloadURL = URL(string: zipAsset.browserDownloadURL), isAllowedHTTPSURL(downloadURL) else {
            throw AutoUpdateError.invalidURL(zipAsset.browserDownloadURL)
        }

        let resolvedSHA256: String
        if let digestSHA = parseSHA256FromDigest(zipAsset.digest) {
            resolvedSHA256 = digestSHA
        } else {
            let expectedSHAName = "\(expectedZipName).sha256"
            guard let shaAsset = response.assets.first(where: { $0.name == expectedSHAName }) else {
                throw AutoUpdateError.missingChecksum
            }
            guard let shaURL = URL(string: shaAsset.browserDownloadURL), isAllowedHTTPSURL(shaURL) else {
                throw AutoUpdateError.invalidURL(shaAsset.browserDownloadURL)
            }
            let shaText = try await fetchChecksumText(shaURL)
            guard let parsed = parseSHA256FileContent(shaText) else {
                throw AutoUpdateError.missingChecksum
            }
            resolvedSHA256 = parsed
        }

        let fallbackHTML = URL(string: "https://github.com/funny-dog/SwiftFlash/releases/tag/v\(versionStr)")!
        let htmlURL: URL
        if let rawHTML = response.htmlURL, let parsedHTML = URL(string: rawHTML), isAllowedHTTPSURL(parsedHTML) {
            htmlURL = parsedHTML
        } else {
            htmlURL = fallbackHTML
        }

        return UpdateRelease(
            version: versionStr,
            tagName: response.tagName,
            downloadURL: downloadURL,
            sha256: resolvedSHA256,
            htmlURL: htmlURL,
            releaseNotes: response.body ?? "",
            assetSize: zipAsset.size > 0 ? zipAsset.size : nil
        )
    }

    // MARK: - Cryptographic Hashing, Zip Validation & Staging

    nonisolated static func computeFileSHA256(at fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func validateZipArchiveBeforeExtraction(zipURL: URL) throws {
        // Inspect archive entries using Python's stdlib zipfile to reject path traversal and zip bombs before ditto runs.
        // Note: internal macOS bundle symlinks are allowed in the zip; escaping symlinks are rejected right after extraction.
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
                total += info.file_size
                if total > max_bytes:
                    print("Archive uncompressed size exceeds limit", file=sys.stderr)
                    sys.exit(5)
        """
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/python3",
            arguments: ["-c", script, zipURL.path, "\(maxExtractedFiles)", "\(maxExtractedBytes)"],
            timeoutSeconds: 30
        )
        guard res.exitCode == 0 else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AutoUpdateError.unsafeArchive(reason.isEmpty ? "Archive validation failed" : reason)
        }
    }

    nonisolated static func extractAndStageUpdate(
        zipURL: URL,
        release: UpdateRelease,
        stagingRoot: URL,
        expectedBundleID: String,
        currentAppURL: URL?,
        verifyBundle: BundleVerifier
    ) throws -> URL {
        let expectedSHA = release.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let actualSHA = try computeFileSHA256(at: zipURL)
        guard actualSHA == expectedSHA else {
            throw AutoUpdateError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
        }

        try validateZipArchiveBeforeExtraction(zipURL: zipURL)

        let fm = FileManager.default
        let extractDir = stagingRoot.appendingPathComponent("extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }

        let extractRes = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", zipURL.path, extractDir.path],
            timeoutSeconds: 120
        )
        guard extractRes.exitCode == 0 else {
            let err = extractRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AutoUpdateError.extractionFailed(err.isEmpty ? "ditto exited with \(extractRes.exitCode)" : err)
        }

        guard PluginManager.validateNoEscapingSymlinks(in: extractDir) else {
            throw AutoUpdateError.unsafeArchive("Archive contains symlink escaping extraction directory")
        }

        let extractedAppURL = extractDir.appendingPathComponent(expectedAppBundleName, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: extractedAppURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AutoUpdateError.invalidBundle("Archive does not contain \(expectedAppBundleName)")
        }

        try verifyBundle(extractedAppURL, release.version, expectedBundleID, currentAppURL)

        let versionDir = stagedVersionDirectory(for: release.version, updatesRoot: stagingRoot)
        let stagedAppURL = versionDir.appendingPathComponent(expectedAppBundleName, isDirectory: true)
        if fm.fileExists(atPath: versionDir.path) {
            try fm.removeItem(at: versionDir)
        }
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try fm.moveItem(at: extractedAppURL, to: stagedAppURL)

        let meta = StagedUpdateMetadata(release: release, stagedAt: Date())
        let metaData = try JSONEncoder().encode(meta)
        try metaData.write(to: versionDir.appendingPathComponent("staged.json"), options: .atomic)

        return stagedAppURL
    }

    nonisolated static func verifyStagedAppBundle(
        appURL: URL,
        expectedVersion: String,
        expectedBundleID: String,
        currentAppURL: URL?
    ) throws {
        let fm = FileManager.default
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw AutoUpdateError.invalidBundle("Missing or unreadable Info.plist")
        }

        let bundleID = plist["CFBundleIdentifier"] as? String ?? ""
        guard bundleID == expectedBundleID else {
            throw AutoUpdateError.invalidBundle("Unexpected bundle identifier: \(bundleID)")
        }

        let shortVersion = plist["CFBundleShortVersionString"] as? String ?? ""
        guard shortVersion == expectedVersion else {
            throw AutoUpdateError.invalidBundle("Version mismatch: expected \(expectedVersion), got \(shortVersion)")
        }

        let executableURL = appURL.appendingPathComponent("Contents/MacOS/\(expectedExecutableName)")
        guard fm.isExecutableFile(atPath: executableURL.path) else {
            throw AutoUpdateError.invalidBundle("Missing executable \(expectedExecutableName)")
        }

        let lipoRes = ProcessRunner.run(
            executablePath: "/usr/bin/lipo",
            arguments: ["-archs", executableURL.path],
            timeoutSeconds: 15
        )
        let archs = lipoRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard lipoRes.exitCode == 0, archs.contains("arm64") else {
            throw AutoUpdateError.invalidBundle("Executable does not contain arm64 slice")
        }

        // Strict signature verification (never use --deep).
        let strictVerify = ProcessRunner.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", appURL.path],
            timeoutSeconds: 30
        )
        guard strictVerify.exitCode == 0 else {
            let err = strictVerify.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AutoUpdateError.signatureVerificationFailed(err.isEmpty ? "codesign --verify failed" : err)
        }

        let detailsRes = ProcessRunner.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["-dvv", appURL.path],
            timeoutSeconds: 15
        )
        let detailsText = detailsRes.stderr + "\n" + detailsRes.stdout
        let detailLines = detailsText.components(separatedBy: .newlines)
        let hasHardenedRuntime = detailLines.contains { $0.contains("flags=") && $0.contains("runtime") }
        guard detailsRes.exitCode == 0, hasHardenedRuntime else {
            throw AutoUpdateError.signatureVerificationFailed("Hardened Runtime is not enabled")
        }

        // Enforce certificate continuity against the currently installed bundle when signed with a fixed cert.
        var verifiedAgainstCurrentRequirement = false
        if let currentAppURL, currentAppURL.pathExtension == "app", fm.fileExists(atPath: currentAppURL.path) {
            let reqRes = ProcessRunner.run(
                executablePath: "/usr/bin/codesign",
                arguments: ["-d", "-r-", currentAppURL.path],
                timeoutSeconds: 15
            )
            let reqOutput = reqRes.stderr + "\n" + reqRes.stdout
            if let designated = extractDesignatedRequirement(from: reqOutput),
               designated.contains("certificate leaf = H\"") {
                let continuityRes = ProcessRunner.run(
                    executablePath: "/usr/bin/codesign",
                    arguments: ["--verify", "--strict", "-R=\(designated)", appURL.path],
                    timeoutSeconds: 30
                )
                guard continuityRes.exitCode == 0 else {
                    throw AutoUpdateError.signatureVerificationFailed("Signing certificate does not match installed app")
                }
                verifiedAgainstCurrentRequirement = true
            }
        }

        if !verifiedAgainstCurrentRequirement {
            let hasExpectedAuthority = detailLines.contains("Authority=\(expectedSigningAuthority)")
            guard hasExpectedAuthority else {
                throw AutoUpdateError.signatureVerificationFailed("Missing expected signing authority: \(expectedSigningAuthority)")
            }
        }
    }

    nonisolated static func extractDesignatedRequirement(from output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            if let range = line.range(of: "designated => ") {
                let req = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                return req.isEmpty ? nil : req
            }
        }
        return nil
    }

    // MARK: - Installability Preflight

    nonisolated static func checkInstallability(for bundleURL: URL) -> AutoUpdateInstallability {
        guard bundleURL.pathExtension == "app" else {
            return .notAnAppBundle
        }
        if bundleURL.path.contains("/AppTranslocation/") {
            return .appTranslocated
        }
        if let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return .readOnlyVolume
        }
        let fm = FileManager.default
        let parentURL = bundleURL.deletingLastPathComponent()
        if !fm.isWritableFile(atPath: parentURL.path) || !fm.isWritableFile(atPath: bundleURL.path) {
            return .notWritable(path: bundleURL.path)
        }
        return .canReplaceInPlace(targetAppURL: bundleURL.standardizedFileURL)
    }

    // MARK: - Detached Atomic Swap Helper Script

    /// POSIX shell script launched detached right before terminating SwiftFlash.
    /// All arguments are passed positionally (`$1`..`$5`) with zero string interpolation.
    nonisolated static let swapHelperScript: String = #"""
    #!/bin/sh
    set -eu

    PARENT_PID="$1"
    STAGED_APP="$2"
    TARGET_APP="$3"
    STAGING_VERSION_DIR="$4"
    LOG_FILE="$5"

    mkdir -p "$(dirname "$LOG_FILE")"
    exec >>"$LOG_FILE" 2>&1
    echo "=== SwiftFlash update helper started at $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
    echo "parent_pid=$PARENT_PID target=$TARGET_APP staged=$STAGED_APP"

    if [ "$PARENT_PID" -gt 0 ] 2>/dev/null; then
      i=0
      while kill -0 "$PARENT_PID" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge 150 ]; then
          echo "ERROR: parent process $PARENT_PID did not exit within 15s; aborting update"
          exit 1
        fi
        sleep 0.1
      done
    fi

    if [ ! -d "$STAGED_APP" ]; then
      echo "ERROR: staged app bundle missing: $STAGED_APP"
      exit 1
    fi

    if [ "${SWIFTFLASH_UPDATE_SKIP_CODESIGN:-0}" != "1" ]; then
      if ! /usr/bin/codesign --verify --strict "$STAGED_APP"; then
        echo "ERROR: staged app failed final codesign verification; aborting without touching target"
        exit 1
      fi
    fi

    /usr/bin/xattr -dr com.apple.quarantine "$STAGED_APP" 2>/dev/null || true

    BACKUP_APP="${TARGET_APP}.update-backup-$$"
    rm -rf "$BACKUP_APP"

    if ! mv "$TARGET_APP" "$BACKUP_APP"; then
      echo "ERROR: failed to move current app to backup: $BACKUP_APP"
      exit 1
    fi

    SWAP_OK=0
    if mv "$STAGED_APP" "$TARGET_APP" 2>/dev/null; then
      SWAP_OK=1
    elif /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
      SWAP_OK=1
    fi

    if [ "$SWAP_OK" != "1" ]; then
      echo "ERROR: swap failed; rolling back to previous version"
      rm -rf "$TARGET_APP"
      mv "$BACKUP_APP" "$TARGET_APP" || true
      if [ "${SWIFTFLASH_UPDATE_SKIP_LAUNCH:-0}" != "1" ]; then
        /usr/bin/open "$TARGET_APP" || true
      fi
      exit 1
    fi

    rm -rf "$BACKUP_APP"
    rm -rf "$STAGING_VERSION_DIR"
    touch "$TARGET_APP" || true

    echo "Update applied successfully: $TARGET_APP"
    if [ "${SWIFTFLASH_UPDATE_SKIP_LAUNCH:-0}" != "1" ]; then
      /usr/bin/open "$TARGET_APP"
    fi
    """#

    nonisolated static func defaultSwapLauncher(scriptURL: URL, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
