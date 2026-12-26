import CryptoKit
import Foundation
import XCTest
@testable import SwiftFlash

final class AutoUpdateTests: XCTestCase {
    private final class BlockingGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var armed: Bool
        private var entered = false
        private var released = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

        init(armed: Bool = true) {
            self.armed = armed
        }

        func arm() {
            condition.lock()
            armed = true
            entered = false
            released = false
            condition.unlock()
        }

        func enterAndBlockIfArmed() {
            condition.lock()
            guard armed else {
                condition.unlock()
                return
            }
            armed = false
            entered = true
            let waiters = enteredWaiters
            enteredWaiters.removeAll()
            condition.unlock()

            for w in waiters {
                w.resume()
            }

            condition.lock()
            while !released {
                condition.wait()
            }
            condition.unlock()
        }

        func waitUntilEntered() async {
            let alreadyEntered = condition.withLock { entered }
            if alreadyEntered { return }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = condition.withLock {
                    if entered {
                        return true
                    }
                    enteredWaiters.append(cont)
                    return false
                }
                if shouldResumeImmediately {
                    cont.resume()
                }
            }
        }

        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }
    }

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            let waitersToResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                entered = true
                let w = enteredWaiters
                enteredWaiters.removeAll()
                return w
            }
            for w in waitersToResume {
                w.resume()
            }

            let alreadyReleased = lock.withLock { released }
            if alreadyReleased { return }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    if released {
                        return true
                    }
                    releaseWaiters.append(cont)
                    return false
                }
                if shouldResumeImmediately {
                    cont.resume()
                }
            }
        }

        func waitUntilEntered() async {
            let alreadyEntered = lock.withLock { entered }
            if alreadyEntered { return }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    if entered {
                        return true
                    }
                    enteredWaiters.append(cont)
                    return false
                }
                if shouldResumeImmediately {
                    cont.resume()
                }
            }
        }

        func release() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                released = true
                let w = releaseWaiters
                releaseWaiters.removeAll()
                return w
            }
            for w in waiters {
                w.resume()
            }
        }
    }

    private final class MockTransport: AutoUpdateTransport, @unchecked Sendable {
        private let lock = NSLock()
        var fetchResultQueue: [Result<ReleaseFetchResult, Error>] = []
        var checksumTextResult: Result<String, Error> = .failure(AutoUpdateError.missingChecksum)
        var downloadData: Data = Data()
        var downloadError: Error?
        var downloadCallCount = 0
        var fetchCallCount = 0
        var receivedETags: [String?] = []
        var fetchGates: [AsyncGate] = []
        var fetchTextGates: [AsyncGate] = []
        var downloadGates: [AsyncGate] = []
        var emitDefaultDownloadProgress = true
        var capturedProgressCallbacks: [@Sendable (Double?) -> Void] = []

        func fetchLatestRelease(url: URL, etag: String?, userAgent: String) async throws -> ReleaseFetchResult {
            let (next, gate): (Result<ReleaseFetchResult, Error>?, AsyncGate?) = lock.withLock {
                fetchCallCount += 1
                receivedETags.append(etag)
                let item = fetchResultQueue.isEmpty ? nil : fetchResultQueue.removeFirst()
                let nextGate = fetchGates.isEmpty ? nil : fetchGates.removeFirst()
                return (item, nextGate)
            }
            if let gate {
                await gate.enterAndWait()
            }
            guard let next else {
                throw AutoUpdateError.httpStatus(500)
            }
            return try next.get()
        }

        func fetchText(url: URL, userAgent: String) async throws -> String {
            let (res, gate): (Result<String, Error>, AsyncGate?) = lock.withLock {
                let nextGate = fetchTextGates.isEmpty ? nil : fetchTextGates.removeFirst()
                return (checksumTextResult, nextGate)
            }
            if let gate {
                await gate.enterAndWait()
            }
            return try res.get()
        }

        func downloadFile(
            from url: URL,
            to destinationURL: URL,
            maxBytes: Int64,
            userAgent: String,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws {
            let (gate, emitDefault): (AsyncGate?, Bool) = lock.withLock {
                downloadCallCount += 1
                capturedProgressCallbacks.append(onProgress)
                let nextGate = downloadGates.isEmpty ? nil : downloadGates.removeFirst()
                return (nextGate, emitDefaultDownloadProgress)
            }
            if let gate {
                await gate.enterAndWait()
            }
            let (err, data): (Error?, Data) = lock.withLock {
                (downloadError, downloadData)
            }
            if let err { throw err }
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: destinationURL, options: .atomic)
            if emitDefault {
                onProgress(0.5)
                onProgress(1.0)
            }
        }
    }

    private func makeTempDir(_ prefix: String = "swiftflash-update-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDummyZip(version: String, marker: String = "new", in dir: URL) throws -> (url: URL, data: Data, sha256: String) {
        let appDir = dir.appendingPathComponent("SwiftFlash.app", isDirectory: true)
        let macOSDir = appDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>dev.swiftflash.ide</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        <key>CFBundleVersion</key><string>99</string>
        </dict></plist>
        """
        try plist.write(to: appDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        let exe = macOSDir.appendingPathComponent("SwiftFlash")
        try "#!/bin/sh\necho \(marker)\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        let zipURL = dir.appendingPathComponent("SwiftFlash-v\(version).zip")
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--keepParent", appDir.path, zipURL.path],
            timeoutSeconds: 30
        )
        XCTAssertEqual(res.exitCode, 0, "ditto failed: \(res.stderr)")
        let data = try Data(contentsOf: zipURL)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (zipURL, data, sha)
    }

    private func makeReleaseJSON(
        tagName: String,
        version: String,
        zipURL: String? = nil,
        digest: String? = nil,
        includeSHAAsset: Bool = false,
        draft: Bool = false,
        prerelease: Bool = false
    ) -> Data {
        let download = zipURL ?? "https://github.com/funny-dog/SwiftFlash/releases/download/\(tagName)/SwiftFlash-v\(version).zip"
        var assets: [[String: Any]] = [
            {
                var item: [String: Any] = [
                    "name": "SwiftFlash-v\(version).zip",
                    "size": 1024,
                    "browser_download_url": download
                ]
                if let digest {
                    item["digest"] = digest
                }
                return item
            }()
        ]
        if includeSHAAsset {
            assets.append([
                "name": "SwiftFlash-v\(version).zip.sha256",
                "size": 88,
                "browser_download_url": "https://github.com/funny-dog/SwiftFlash/releases/download/\(tagName)/SwiftFlash-v\(version).zip.sha256"
            ])
        }
        let dict: [String: Any] = [
            "tag_name": tagName,
            "draft": draft,
            "prerelease": prerelease,
            "html_url": "https://github.com/funny-dog/SwiftFlash/releases/tag/\(tagName)",
            "body": "- Added auto-update",
            "assets": assets
        ]
        return try! JSONSerialization.data(withJSONObject: dict)
    }

    // MARK: - 1. Semantic Version Parsing & Comparison

    func testSemanticVersionParsingAndComparison() {
        XCTAssertEqual(SemanticVersion(parsing: "1.4.2")?.stringValue, "1.4.2")
        XCTAssertEqual(SemanticVersion(parsing: "v1.5.0")?.stringValue, "1.5.0")
        XCTAssertEqual(SemanticVersion(parsing: " V2.0.10 ")?.stringValue, "2.0.10")

        XCTAssertLessThan(SemanticVersion(parsing: "1.9.9")!, SemanticVersion(parsing: "1.10.0")!)
        XCTAssertLessThan(SemanticVersion(parsing: "1.4.2")!, SemanticVersion(parsing: "2.0.0")!)
        XCTAssertEqual(SemanticVersion(parsing: "v1.4.2"), SemanticVersion(parsing: "1.4.2"))

        XCTAssertNil(SemanticVersion(parsing: "1.5.0-beta.1"))
        XCTAssertNil(SemanticVersion(parsing: "1.5.0+build.1"))
        XCTAssertNil(SemanticVersion(parsing: "v1.5"))
        XCTAssertNil(SemanticVersion(parsing: "1.5.0.1"))
        XCTAssertNil(SemanticVersion(parsing: "abc"))
        XCTAssertNil(SemanticVersion(parsing: ""))
    }

    // MARK: - 2. SHA-256 Parsing

    func testSHA256Parsing() {
        let validHex = String(repeating: "a1", count: 32)
        XCTAssertEqual(AutoUpdateManager.parseSHA256FromDigest("sha256:\(validHex.uppercased())"), validHex)
        XCTAssertEqual(AutoUpdateManager.parseSHA256FromDigest("  SHA256:\(validHex)  "), validHex)
        XCTAssertNil(AutoUpdateManager.parseSHA256FromDigest("sha512:\(validHex)"))
        XCTAssertNil(AutoUpdateManager.parseSHA256FromDigest("sha256:short"))
        XCTAssertNil(AutoUpdateManager.parseSHA256FromDigest(nil))

        XCTAssertEqual(
            AutoUpdateManager.parseSHA256FileContent("\(validHex.uppercased())  SwiftFlash-v1.5.0.zip\n"),
            validHex
        )
        XCTAssertEqual(AutoUpdateManager.parseSHA256FileContent(validHex), validHex)
        XCTAssertNil(AutoUpdateManager.parseSHA256FileContent("not-a-hash  file.zip"))
        XCTAssertNil(AutoUpdateManager.parseSHA256FileContent(""))
    }

    // MARK: - 3. Release Resolution & Guards

    func testResolveReleaseSelectionAndGuards() async throws {
        let current = SemanticVersion(major: 1, minor: 4, patch: 2)
        let sha = String(repeating: "b2", count: 32)

        // Newer stable release with asset.digest
        let jsonWithDigest = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(sha)")
        let resolved = try await AutoUpdateManager.resolveRelease(from: jsonWithDigest, currentVersion: current) { _ in
            XCTFail("Should not fetch .sha256 when digest is present")
            return ""
        }
        XCTAssertEqual(resolved?.version, "1.5.0")
        XCTAssertEqual(resolved?.sha256, sha)

        // Fallback to .sha256 asset when digest missing
        let jsonWithoutDigest = makeReleaseJSON(tagName: "v1.5.1", version: "1.5.1", digest: nil, includeSHAAsset: true)
        let fallbackResolved = try await AutoUpdateManager.resolveRelease(from: jsonWithoutDigest, currentVersion: current) { _ in
            "\(sha)  SwiftFlash-v1.5.1.zip\n"
        }
        XCTAssertEqual(fallbackResolved?.version, "1.5.1")
        XCTAssertEqual(fallbackResolved?.sha256, sha)

        // Missing both digest and .sha256 -> throws missingChecksum
        let jsonMissingChecksum = makeReleaseJSON(tagName: "v1.5.2", version: "1.5.2", digest: nil, includeSHAAsset: false)
        do {
            _ = try await AutoUpdateManager.resolveRelease(from: jsonMissingChecksum, currentVersion: current) { _ in "" }
            XCTFail("Expected missingChecksum")
        } catch let error as AutoUpdateError {
            XCTAssertEqual(error, .missingChecksum)
        }

        // Draft and prerelease ignored
        let draftJSON = makeReleaseJSON(tagName: "v2.0.0", version: "2.0.0", digest: "sha256:\(sha)", draft: true)
        let draftResult = try await AutoUpdateManager.resolveRelease(from: draftJSON, currentVersion: current) { _ in "" }
        XCTAssertNil(draftResult)

        let preJSON = makeReleaseJSON(tagName: "v2.0.0", version: "2.0.0", digest: "sha256:\(sha)", prerelease: true)
        let preResult = try await AutoUpdateManager.resolveRelease(from: preJSON, currentVersion: current) { _ in "" }
        XCTAssertNil(preResult)

        // Same or older version ignored
        let sameJSON = makeReleaseJSON(tagName: "v1.4.2", version: "1.4.2", digest: "sha256:\(sha)")
        let sameResult = try await AutoUpdateManager.resolveRelease(from: sameJSON, currentVersion: current) { _ in "" }
        XCTAssertNil(sameResult)

        let olderJSON = makeReleaseJSON(tagName: "v1.4.0", version: "1.4.0", digest: "sha256:\(sha)")
        let olderResult = try await AutoUpdateManager.resolveRelease(from: olderJSON, currentVersion: current) { _ in "" }
        XCTAssertNil(olderResult)

        // Non-HTTPS URL rejected
        let httpJSON = makeReleaseJSON(
            tagName: "v1.6.0",
            version: "1.6.0",
            zipURL: "http://example.com/SwiftFlash-v1.6.0.zip",
            digest: "sha256:\(sha)"
        )
        do {
            _ = try await AutoUpdateManager.resolveRelease(from: httpJSON, currentVersion: current) { _ in "" }
            XCTFail("Expected invalidURL for HTTP download URL")
        } catch let error as AutoUpdateError {
            XCTAssertEqual(error, .invalidURL("http://example.com/SwiftFlash-v1.6.0.zip"))
        }
    }

    // MARK: - 4. State Machine, ETag, Dismissal & Staged Reuse

    @MainActor
    func testStateMachineBackgroundAndManualFlow() async throws {
        let tempRoot = try makeTempDir("swiftflash-update-state")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        // Pre-seed a stale staged directory (v1.4.0 <= 1.4.2) to verify cleanup.
        let staleDir = AutoUpdateManager.stagedVersionDirectory(for: "1.4.0", updatesRoot: updatesDir)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.notModified),
            .failure(AutoUpdateError.httpStatus(503)),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentBuild: "9",
            currentAppBundleURL: tempRoot.appendingPathComponent("Current/SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in },
            swapLauncher: { _, _ in },
            restartPreparer: { true },
            terminateApp: {}
        )

        manager.cleanupStaleStagedUpdates()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDir.path))

        // Background check fetches and stages v1.5.0.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertTrue(manager.shouldShowTopRightRestartButton)
        XCTAssertEqual(transport.downloadCallCount, 1)

        // Dismiss banner hides it for this session.
        manager.dismissTopRightBannerForSession()
        XCTAssertFalse(manager.shouldShowTopRightRestartButton)

        // ETag 304 reuses cached payload and skips re-download because staged app is already valid.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(transport.receivedETags[1], "\"etag-1\"")
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertEqual(transport.downloadCallCount, 1)
        XCTAssertFalse(manager.shouldShowTopRightRestartButton)

        // Background check failure preserves readyToRestart.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")

        // Manual check re-shows the top-right button and still reuses staged app.
        await manager.checkForUpdates(userInitiated: true)
        XCTAssertTrue(manager.shouldShowTopRightRestartButton)
        XCTAssertEqual(transport.downloadCallCount, 1)

        // Separate manager: background failure stays .idle, manual failure becomes .failed.
        let failTransport = MockTransport()
        failTransport.fetchResultQueue = [
            .failure(AutoUpdateError.httpStatus(502)),
            .failure(AutoUpdateError.httpStatus(502))
        ]
        let failManager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: failTransport,
            bundleVerifier: { _, _, _, _ in }
        )
        await failManager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(failManager.state, .idle)

        await failManager.checkForUpdates(userInitiated: true)
        if case .failed(let message) = failManager.state {
            XCTAssertTrue(message.contains("502"))
        } else {
            XCTFail("Expected .failed state on manual failure, got \(failManager.state)")
        }
    }

    // MARK: - 5. Zip Path Traversal Guard

    func testZipValidationRejectsPathTraversal() throws {
        let tempRoot = try makeTempDir("swiftflash-zip-traversal")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let badZip = tempRoot.appendingPathComponent("bad.zip")
        let script = """
        import sys, zipfile
        with zipfile.ZipFile(sys.argv[1], 'w') as zf:
            zf.writestr('../escape.txt', 'evil')
        """
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/python3",
            arguments: ["-c", script, badZip.path],
            timeoutSeconds: 15
        )
        XCTAssertEqual(res.exitCode, 0)

        XCTAssertThrowsError(try AutoUpdateManager.validateZipArchiveBeforeExtraction(zipURL: badZip)) { error in
            guard case AutoUpdateError.unsafeArchive = error else {
                XCTFail("Expected unsafeArchive, got \(error)")
                return
            }
        }
    }

    // MARK: - 6. Installability Preflight

    func testInstallabilityPreflight() throws {
        let tempRoot = try makeTempDir("swiftflash-installability")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempRoot.appendingPathComponent("readonly-parent").path)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        // Not an app bundle
        XCTAssertEqual(
            AutoUpdateManager.checkInstallability(for: tempRoot.appendingPathComponent("SwiftFlash")),
            .notAnAppBundle
        )

        // AppTranslocation path
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/ABC/d/SwiftFlash.app")
        XCTAssertEqual(AutoUpdateManager.checkInstallability(for: translocated), .appTranslocated)

        // Writable app bundle
        let writableApp = tempRoot.appendingPathComponent("SwiftFlash.app", isDirectory: true)
        try FileManager.default.createDirectory(at: writableApp, withIntermediateDirectories: true)
        XCTAssertEqual(
            AutoUpdateManager.checkInstallability(for: writableApp),
            .canReplaceInPlace(targetAppURL: writableApp.standardizedFileURL)
        )

        // Non-writable parent directory
        let roParent = tempRoot.appendingPathComponent("readonly-parent", isDirectory: true)
        let roApp = roParent.appendingPathComponent("SwiftFlash.app", isDirectory: true)
        try FileManager.default.createDirectory(at: roApp, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roParent.path)
        if !FileManager.default.isWritableFile(atPath: roParent.path) {
            XCTAssertEqual(
                AutoUpdateManager.checkInstallability(for: roApp),
                .notWritable(path: roApp.path)
            )
        }
    }

    // MARK: - 7. Swap Helper Script Syntax & Atomic Swap (With Spaces in Path)

    func testSwapHelperScriptSyntaxAndAtomicSwap() throws {
        let tempRoot = try makeTempDir("swiftflash swap test")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let scriptURL = tempRoot.appendingPathComponent("apply-update.sh")
        try AutoUpdateManager.swapHelperScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        // Validate POSIX shell syntax
        let syntaxRes = ProcessRunner.run(executablePath: "/bin/sh", arguments: ["-n", scriptURL.path], timeoutSeconds: 10)
        XCTAssertEqual(syntaxRes.exitCode, 0, "sh -n failed: \(syntaxRes.stderr)")

        let targetApp = tempRoot.appendingPathComponent("My Apps/SwiftFlash.app", isDirectory: true)
        let versionDir = tempRoot.appendingPathComponent("staged/v1.5.0", isDirectory: true)
        let stagedApp = versionDir.appendingPathComponent("SwiftFlash.app", isDirectory: true)
        let logFile = tempRoot.appendingPathComponent("logs/update.log")

        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try "1.4.2".write(to: targetApp.appendingPathComponent("version.txt"), atomically: true, encoding: .utf8)
        try "1.5.0".write(to: stagedApp.appendingPathComponent("version.txt"), atomically: true, encoding: .utf8)

        let env = ProcessInfo.processInfo.environment.merging([
            "SWIFTFLASH_UPDATE_SKIP_CODESIGN": "1",
            "SWIFTFLASH_UPDATE_SKIP_LAUNCH": "1"
        ]) { _, new in new }

        let runRes = ProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: [scriptURL.path, "0", stagedApp.path, targetApp.path, versionDir.path, logFile.path],
            environment: env,
            timeoutSeconds: 15
        )
        XCTAssertEqual(runRes.exitCode, 0, "Swap script failed: \(runRes.stderr)")
        let updatedVersion = try String(contentsOf: targetApp.appendingPathComponent("version.txt"), encoding: .utf8)
        XCTAssertEqual(updatedVersion, "1.5.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: versionDir.path))
    }

    // MARK: - 8. Localization Key Parity

    @MainActor
    func testAutoUpdateLocalizationKeysParity() {
        let keys = [
            "menu.app.checkForUpdates",
            "menu.app.restartToUpdateFormat",
            "command.checkForUpdates",
            "command.restartToUpdateFormat",
            "update.restartToUpdate",
            "update.restartToUpdateHelpFormat",
            "update.downloadingShortFormat",
            "update.downloadingPercentFormat",
            "update.viewReleaseNotes",
            "update.dismissForNow",
            "update.checkNow",
            "update.checking",
            "update.status.upToDateFormat",
            "update.status.readyFormat",
            "update.status.downloadingFormat",
            "update.status.failedFormat",
            "update.status.currentVersionFormat",
            "update.alert.cannotReplaceTitle",
            "update.alert.notAppBundle",
            "update.alert.appTranslocated",
            "update.alert.readOnlyVolume",
            "update.alert.notWritableFormat",
            "update.alert.revealUpdate",
            "update.alert.openReleasePage",
            "update.alert.applyFailedTitle",
            "settings.nav.updates",
            "settings.page.updates.subtitle",
            "settings.section.updates",
            "settings.updates.autoCheck",
            "settings.updates.autoCheckDesc"
        ]
        for key in keys {
            let en = LocalizationManager.defaultEnglishStrings[key]
            let zh = LocalizationManager.fallbackSimplifiedChineseStrings[key]
            XCTAssertNotNil(en, "Missing EN key: \(key)")
            XCTAssertNotNil(zh, "Missing ZH key: \(key)")
            if let en, let zh {
                XCTAssertTrue(
                    LocalizationManager.hasMatchingFormatSpecifiers(zh, reference: en),
                    "Format specifier mismatch for \(key): en='\(en)' zh='\(zh)'"
                )
            }
        }
    }

    // MARK: - 9. Cancellation Cleanup & Stale Callback Guards

    @MainActor
    func testCancellationDuringReleaseFetchRestoresIdleAndAllowsSubsequentCheck() async throws {
        let tempRoot = try makeTempDir("swiftflash-cancel-fetch")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fetchGate = AsyncGate()
        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.fetchGates = [fetchGate]
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in }
        )

        let cancelledTask = Task {
            await manager.checkForUpdates(userInitiated: true)
        }

        await fetchGate.waitUntilEntered()
        XCTAssertEqual(manager.state, .checking)
        XCTAssertTrue(manager.isManualCheckActive)

        cancelledTask.cancel()
        fetchGate.release()
        await cancelledTask.value

        XCTAssertEqual(manager.state, .idle)
        XCTAssertFalse(manager.isManualCheckActive)

        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(transport.fetchCallCount, 2)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }

    @MainActor
    func testCancellationDuringChecksumFetchRestoresPreviousReadyReleaseAndResetsManualFlag() async throws {
        let tempRoot = try makeTempDir("swiftflash-cancel-checksum")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let zip150 = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let zip160 = try makeDummyZip(version: "1.6.0", in: zipBuildDir)
        let release150JSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(zip150.sha256)")
        let release160JSON = makeReleaseJSON(tagName: "v1.6.0", version: "1.6.0", digest: nil, includeSHAAsset: true)

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checksumGate = AsyncGate()
        let transport = MockTransport()
        transport.downloadData = zip150.data
        transport.checksumTextResult = .success("\(zip160.sha256)  SwiftFlash-v1.6.0.zip\n")
        transport.fetchResultQueue = [
            .success(.fetched(data: release150JSON, etag: "\"etag-150\"")),
            .success(.fetched(data: release160JSON, etag: "\"etag-160\"")),
            .success(.fetched(data: release160JSON, etag: "\"etag-160-retry\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in }
        )

        // Stage v1.5.0 first so previousReadyRelease is non-nil.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")

        // Next check fetches v1.6.0 and pauses in fetchText for .sha256.
        transport.downloadData = zip160.data
        transport.fetchTextGates = [checksumGate]

        let bgTask = Task {
            await manager.checkForUpdates(userInitiated: false)
        }
        await checksumGate.waitUntilEntered()
        XCTAssertEqual(manager.state, .checking)

        // Escalate the in-flight background check via a manual check call.
        await manager.checkForUpdates(userInitiated: true)
        XCTAssertTrue(manager.isManualCheckActive)

        bgTask.cancel()
        checksumGate.release()
        await bgTask.value

        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)

        // Subsequent check proceeds and stages v1.6.0.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(transport.fetchCallCount, 3)
        XCTAssertEqual(manager.readyRelease?.version, "1.6.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }

    @MainActor
    func testCancellationDuringDownloadRestoresIdleAndAllowsSubsequentCheck() async throws {
        let tempRoot = try makeTempDir("swiftflash-cancel-download")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let downloadGate = AsyncGate()
        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.downloadGates = [downloadGate]
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in }
        )

        let cancelledTask = Task {
            await manager.checkForUpdates(userInitiated: true)
        }

        await downloadGate.waitUntilEntered()
        XCTAssertEqual(manager.state, .downloading(version: "1.5.0", progress: nil))
        XCTAssertTrue(manager.isManualCheckActive)

        cancelledTask.cancel()
        downloadGate.release()
        await cancelledTask.value

        XCTAssertEqual(manager.state, .idle)
        XCTAssertFalse(manager.isManualCheckActive)

        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(transport.fetchCallCount, 2)
        XCTAssertEqual(transport.downloadCallCount, 2)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }

    @MainActor
    func testCancellationDuringDetachedExtractionRestoresState() async throws {
        let tempRoot = try makeTempDir("swiftflash-cancel-extract")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let verifyGate = BlockingGate(armed: true)

        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in
                verifyGate.enterAndBlockIfArmed()
            }
        )

        let extractTask = Task {
            await manager.checkForUpdates(userInitiated: true)
        }
        await verifyGate.waitUntilEntered()
        if case .downloading(let version, _) = manager.state {
            XCTAssertEqual(version, "1.5.0")
        } else {
            XCTFail("Expected .downloading during extraction, got \(manager.state)")
        }

        extractTask.cancel()
        verifyGate.release()
        await extractTask.value

        XCTAssertEqual(manager.state, .idle)
        XCTAssertFalse(manager.isManualCheckActive)

        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(transport.fetchCallCount, 2)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }

    @MainActor
    func testCancellationDuringDetachedStagedVerificationRestoresState() async throws {
        let tempRoot = try makeTempDir("swiftflash-cancel-staged-verify")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let verifyGate = BlockingGate(armed: false)

        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-3\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in
                verifyGate.enterAndBlockIfArmed()
            }
        )

        // Stage v1.5.0 on disk first.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")

        // Next check enters Task.detached hasValidStagedUpdate and pauses in bundleVerifier.
        verifyGate.arm()
        let stagedVerifyTask = Task {
            await manager.checkForUpdates(userInitiated: true)
        }
        await verifyGate.waitUntilEntered()
        XCTAssertEqual(manager.state, .checking)
        XCTAssertTrue(manager.isManualCheckActive)

        stagedVerifyTask.cancel()
        verifyGate.release()
        await stagedVerifyTask.value

        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)

        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(transport.fetchCallCount, 3)
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }

    @MainActor
    func testStaleDownloadProgressFromCancelledTaskDoesNotOverwriteNewerTask() async throws {
        let tempRoot = try makeTempDir("swiftflash-stale-progress")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let zipBuildDir = tempRoot.appendingPathComponent("zip-build", isDirectory: true)
        try FileManager.default.createDirectory(at: zipBuildDir, withIntermediateDirectories: true)

        let dummyZip = try makeDummyZip(version: "1.5.0", in: zipBuildDir)
        let releaseJSON = makeReleaseJSON(tagName: "v1.5.0", version: "1.5.0", digest: "sha256:\(dummyZip.sha256)")

        let suiteName = "AutoUpdateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let downloadGate1 = AsyncGate()
        let downloadGate2 = AsyncGate()
        let transport = MockTransport()
        transport.downloadData = dummyZip.data
        transport.emitDefaultDownloadProgress = false
        transport.downloadGates = [downloadGate1, downloadGate2]
        transport.fetchResultQueue = [
            .success(.fetched(data: releaseJSON, etag: "\"etag-1\"")),
            .success(.fetched(data: releaseJSON, etag: "\"etag-2\""))
        ]

        let manager = AutoUpdateManager(
            releaseAPIURL: AutoUpdateManager.officialReleaseAPIURL,
            userDefaults: defaults,
            updatesDirectory: updatesDir,
            currentVersion: SemanticVersion(major: 1, minor: 4, patch: 2),
            currentAppBundleURL: tempRoot.appendingPathComponent("SwiftFlash.app"),
            transport: transport,
            bundleVerifier: { _, _, _, _ in }
        )

        // Task 1 enters downloadFile and exits via CancellationError (even when transport throws CancellationError).
        let task1 = Task {
            await manager.checkForUpdates(userInitiated: true)
        }
        await downloadGate1.waitUntilEntered()
        let staleProgress = transport.capturedProgressCallbacks[0]

        transport.downloadError = CancellationError()
        task1.cancel()
        downloadGate1.release()
        await task1.value
        XCTAssertEqual(manager.state, .idle)
        guard manager.state == .idle else { return }

        // Task 2 enters downloadFile for the exact same version.
        transport.downloadError = nil
        let task2 = Task {
            await manager.checkForUpdates(userInitiated: true)
        }
        await downloadGate2.waitUntilEntered()
        let currentProgress = transport.capturedProgressCallbacks[1]

        currentProgress(0.25)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(manager.state, .downloading(version: "1.5.0", progress: 0.25))

        // Late progress callback from cancelled Task 1 must NOT overwrite Task 2's progress.
        staleProgress(0.95)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(manager.state, .downloading(version: "1.5.0", progress: 0.25))

        downloadGate2.release()
        await task2.value
        XCTAssertEqual(manager.readyRelease?.version, "1.5.0")
        XCTAssertFalse(manager.isManualCheckActive)
    }
}
