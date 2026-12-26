import AppKit
import Foundation
import XCTest
@testable import SwiftFlash

final class Batch5AITermOptTests: XCTestCase {

    // MARK: - Helpers

    private func makeFakeConfig(
        sourceLabel: String = "OfflineMock",
        provider: String = "offline-provider",
        apiURL: String = "http://127.0.0.1:11434/v1",
        model: String = "mock-model",
        apiKeyEnvVar: String = ""
    ) -> CommitMessageAIConfig {
        CommitMessageAIConfig(
            sourceLabel: sourceLabel,
            providerName: provider,
            apiURL: apiURL,
            model: model,
            apiKeyEnvVar: apiKeyEnvVar
        )
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Int = 0

        @discardableResult
        func increment(by delta: Int = 1) -> Int {
            lock.lock()
            storage += delta
            let val = storage
            lock.unlock()
            return val
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Bool = false

        func set(_ newValue: Bool = true) {
            lock.lock()
            storage = newValue
            lock.unlock()
        }

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private actor AsyncSignal {
        private var signaled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            signaled = true
            let pending = waiters
            waiters.removeAll()
            for w in pending { w.resume() }
        }

        func wait() async {
            if signaled { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if signaled {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    private func assertValidWideCells(_ rows: [[TerminalCell]], context: String) {
        for (r, row) in rows.enumerated() {
            for (c, cell) in row.enumerated() {
                XCTAssertTrue(cell.width == 0 || cell.width == 1 || cell.width == 2, "\(context) invalid width at (\(r),\(c))")
                if cell.width == 0 {
                    XCTAssertTrue(c > 0 && row[c - 1].width == 2, "\(context) orphan continuation at (\(r),\(c))")
                } else if cell.width == 2 {
                    XCTAssertTrue(c + 1 < row.count && row[c + 1].width == 0, "\(context) dangling lead at (\(r),\(c))")
                }
            }
        }
    }

    // MARK: - 1A: Terminal Search Match Index Equivalence & Measured Lookup Reduction

    @MainActor
    func testTerminalSearchMatchIndexEquivalenceAndLookupReduction() {
        // 1. Equivalence including unsorted & overlapping spans + active match precedence
        let rawMatches: [TerminalSearchMatch] = [
            TerminalSearchMatch(combinedRow: 2, startCol: 10, endCol: 15),
            TerminalSearchMatch(combinedRow: 2, startCol: 13, endCol: 18), // overlaps 10...15
            TerminalSearchMatch(combinedRow: 2, startCol: 3, endCol: 5),   // out-of-order
            TerminalSearchMatch(combinedRow: 7, startCol: 0, endCol: 0),
            TerminalSearchMatch(combinedRow: 7, startCol: 20, endCol: 25)
        ]
        let index = TerminalSearchMatchIndex(matches: rawMatches)
        XCTAssertEqual(index.spans(inRow: 2), [3...5, 10...18])
        XCTAssertEqual(index.spans(inRow: 7), [0...0, 20...25])
        XCTAssertTrue(index.spans(inRow: 99).isEmpty)

        for row in 0..<10 {
            let linearRowMatches = rawMatches.filter { $0.combinedRow == row }
            var cursor = index.makeRowCursor(forRow: row)
            for col in 0..<40 {
                let expected = linearRowMatches.contains { col >= $0.startCol && col <= $0.endCol }
                let actual = cursor.contains(column: col)
                XCTAssertEqual(actual, expected, "Highlight mismatch at row=\(row) col=\(col)")
            }
        }

        // 2. PTYTerminalTabSession keeps searchMatchIndex in sync with searchMatches
        let session = PTYTerminalTabSession(workingDirectory: FileManager.default.temporaryDirectory)
        session.emulator.feed(string: "alpha beta alpha\r\ngamma\r\nalpha\r\n")
        session.searchQuery = "alpha"
        session.updateSearchMatches()
        XCTAssertEqual(session.searchMatches.count, 3)
        XCTAssertEqual(session.searchMatchIndex.spans(inRow: 0), [0...4, 11...15])
        XCTAssertTrue(session.searchMatchIndex.spans(inRow: 1).isEmpty)
        XCTAssertEqual(session.searchMatchIndex.spans(inRow: 2), [0...4])

        session.closeSearch()
        XCTAssertTrue(session.searchMatches.isEmpty)
        XCTAssertTrue(session.searchMatchIndex.isEmpty)

        // 3. Small-sample measurement: 2,000 matches across 1,000 rows, 40 visible rows x 120 cols, 30 frames
        var sampleMatches: [TerminalSearchMatch] = []
        sampleMatches.reserveCapacity(2_000)
        for r in 0..<1_000 {
            sampleMatches.append(TerminalSearchMatch(combinedRow: r * 2, startCol: 10, endCol: 15))
            sampleMatches.append(TerminalSearchMatch(combinedRow: r * 2, startCol: 60, endCol: 68))
        }
        let sampleIndex = TerminalSearchMatchIndex(matches: sampleMatches)

        let frames = 30
        let visRows = 40
        let cols = 120
        let topRow = 500

        var linearComparisons = 0
        var linearHits = 0
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<frames {
            for vis in 0..<visRows {
                let rowIdx = topRow + vis
                var rowMatches: [TerminalSearchMatch] = []
                for m in sampleMatches {
                    linearComparisons += 1
                    if m.combinedRow == rowIdx { rowMatches.append(m) }
                }
                for col in 0..<cols {
                    for m in rowMatches {
                        linearComparisons += 1
                        if col >= m.startCol && col <= m.endCol {
                            linearHits += 1
                            break
                        }
                    }
                }
            }
        }
        let linearMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        var indexedComparisons = 0
        var indexedHits = 0
        let t1 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<frames {
            for vis in 0..<visRows {
                let rowIdx = topRow + vis
                var cursor = sampleIndex.makeRowCursor(forRow: rowIdx)
                guard !cursor.isEmpty else { continue }
                for col in 0..<cols {
                    if cursor.contains(column: col, comparisonCount: &indexedComparisons) {
                        indexedHits += 1
                    }
                }
            }
        }
        let indexedMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0

        XCTAssertEqual(indexedHits, linearHits, "Indexed and linear search highlights must match exactly")
        XCTAssertLessThan(
            indexedComparisons * 10,
            linearComparisons,
            "Row-indexed lookup should cut comparisons by >10x (linear=\(linearComparisons), indexed=\(indexedComparisons))"
        )
        print(String(
            format: "[Batch5 Measure] Terminal search highlights (30 frames, 40x120, 2000 matches): linear=%d comps (%.2f ms) vs indexed=%d comps (%.2f ms), hits=%d",
            linearComparisons, linearMs, indexedComparisons, indexedMs, indexedHits
        ))
    }

    // MARK: - 1B: Terminal Scrollback Ring Buffer Invariants & Measured Eviction Benefit

    func testTerminalScrollbackRingBufferPreservesHistoryCapAltScreenAndWideChars() {
        let emu = VT100TerminalEmulator(cols: 32, rows: 6)
        let totalLines = 2_700

        for i in 1...totalLines {
            // Mix ASCII and wide CJK characters to ensure Batch 4 wide-char invariants hold in scrollback too.
            let line = (i % 50 == 0) ? "L\(i)中文测试" : "L\(i) row"
            emu.feed(string: "\(line)\r\n")
        }

        // Scrollback strictly capped at 2,500 lines
        XCTAssertEqual(emu.scrollback.count, VT100TerminalEmulator.defaultMaxScrollback)
        XCTAssertEqual(emu.totalHistoryRows, VT100TerminalEmulator.defaultMaxScrollback + emu.rows)

        // After 2,700 CRLF writes on a 6-row screen:
        // rows 0..4 hold lines 2696..2700, row 5 is cursor blank row -> 2695 lines scrolled off ->
        // oldest retained scrollback line is 2695 - 2500 + 1 = 196, newest scrollback line is 2695.
        XCTAssertEqual(emu.rowText(emu.scrollback[0]), "L196 row")
        XCTAssertEqual(emu.rowText(emu.rowAtCombinedIndex(0)), "L196 row")
        XCTAssertEqual(emu.rowText(emu.scrollback[emu.scrollback.count - 1]), "L2695 row")
        XCTAssertEqual(emu.rowText(emu.rowAtCombinedIndex(2_499)), "L2695 row")
        XCTAssertEqual(emu.rowText(emu.rowAtCombinedIndex(2_500)), "L2696 row")
        XCTAssertEqual(emu.rowText(emu.rowAtCombinedIndex(2_504)), "L2700中文测试")

        // Search finds exact combinedRow across wrapped ring buffer and active grid
        let hitsOld = emu.search(query: "L196 row", caseSensitive: true)
        XCTAssertEqual(hitsOld, [TerminalSearchMatch(combinedRow: 0, startCol: 0, endCol: 7)])
        let hitsMid = emu.search(query: "L2500中文", caseSensitive: true)
        XCTAssertEqual(hitsMid.first?.combinedRow, 2_500 - 196)
        let hitsScreen = emu.search(query: "L2700中文", caseSensitive: true)
        XCTAssertEqual(hitsScreen.first?.combinedRow, 2_504)

        // Wide-char invariants across active grid and sampled scrollback rows (including wide CJK lines)
        assertValidWideCells(emu.grid, context: "active grid")
        let wideScrollbackRows = [emu.scrollback[4], emu.scrollback[54], emu.scrollback[2_500 - 196]]
        assertValidWideCells(wideScrollbackRows, context: "scrollback wide rows")

        // Alternate screen must NOT modify or evict scrollback
        let oldestBeforeAlt = emu.rowText(emu.scrollback[0])
        let newestBeforeAlt = emu.rowText(emu.scrollback[emu.scrollback.count - 1])
        emu.feed(string: "\u{1B}[?1049h")
        XCTAssertTrue(emu.isUsingAlternateScreen)
        for i in 1...20 {
            emu.feed(string: "alt-line-\(i)\r\n")
        }
        emu.feed(string: "\u{1B}[?1049l")
        XCTAssertFalse(emu.isUsingAlternateScreen)
        XCTAssertEqual(emu.scrollback.count, VT100TerminalEmulator.defaultMaxScrollback)
        XCTAssertEqual(emu.rowText(emu.scrollback[0]), oldestBeforeAlt)
        XCTAssertEqual(emu.rowText(emu.scrollback[emu.scrollback.count - 1]), newestBeforeAlt)

        // Resize shrink pushes overflow rows into scrollback while keeping cap = 2,500
        emu.resize(cols: 32, rows: 4)
        XCTAssertEqual(emu.scrollback.count, VT100TerminalEmulator.defaultMaxScrollback)
        XCTAssertEqual(emu.rowText(emu.scrollback[0]), "L198 row")

        // Clear scrollback resets cleanly and allows normal refill
        emu.clearScrollback()
        XCTAssertEqual(emu.scrollback.count, 0)
        for i in 1...10 {
            emu.feed(string: "after-clear-\(i)\r\n")
        }
        XCTAssertGreaterThan(emu.scrollback.count, 0)
        XCTAssertTrue(emu.rowText(emu.scrollback[0]).contains("after-clear-") || emu.rowText(emu.scrollback[0]).hasPrefix("L"))

        // Small-sample eviction cost check: ring buffer vs Array.removeFirst at cap=2500
        let cap = VT100TerminalEmulator.defaultMaxScrollback
        let appends = 6_000
        let sampleRow = Array(repeating: TerminalCell(char: "a"), count: 80)

        var legacyArray: [[TerminalCell]] = []
        var legacyShifts = 0
        let tLegacy = CFAbsoluteTimeGetCurrent()
        for _ in 0..<appends {
            legacyArray.append(sampleRow)
            if legacyArray.count > cap {
                legacyArray.removeFirst(legacyArray.count - cap)
                legacyShifts += cap
            }
        }
        let legacyMs = (CFAbsoluteTimeGetCurrent() - tLegacy) * 1000.0

        var ring = TerminalScrollbackBuffer(capacity: cap)
        let tRing = CFAbsoluteTimeGetCurrent()
        for _ in 0..<appends {
            ring.append(sampleRow)
        }
        let ringMs = (CFAbsoluteTimeGetCurrent() - tRing) * 1000.0

        XCTAssertEqual(ring.count, cap)
        XCTAssertEqual(legacyArray.count, cap)
        XCTAssertGreaterThan(legacyShifts, 0)
        print(String(
            format: "[Batch5 Measure] Scrollback eviction (%d appends, cap=%d): Array.removeFirst=%.2f ms (shifts=%d) vs RingBuffer=%.2f ms (shifts=0)",
            appends, cap, legacyMs, legacyShifts, ringMs
        ))
    }

    // MARK: - 2A: AI Model List & Balance Refresh Cancellation, Stale Guard & Cross-Account Failure Isolation

    @MainActor
    func testAIChatStoreMetadataCancellationStaleWriteBackAndCrossAccountIsolation() async {
        let store = AIChatStore()

        let configA = makeFakeConfig(
            sourceLabel: "AccountA",
            provider: "custom:openAI",
            apiURL: "http://127.0.0.1:1111/v1",
            model: "model-a",
            apiKeyEnvVar: "FAKE_KEY_A"
        )
        let configB = makeFakeConfig(
            sourceLabel: "AccountB",
            provider: "custom:deepSeek",
            apiURL: "http://127.0.0.1:2222/v1",
            model: "model-b",
            apiKeyEnvVar: "FAKE_KEY_B"
        )
        let configSameURLDifferentAccount = makeFakeConfig(
            sourceLabel: "AccountA2",
            provider: "custom:custom",
            apiURL: "http://127.0.0.1:1111/v1",
            model: "model-a2",
            apiKeyEnvVar: "FAKE_KEY_A2"
        )
        XCTAssertNotEqual(
            AIChatClient.metadataSignature(for: configA),
            AIChatClient.metadataSignature(for: configSameURLDifferentAccount),
            "Same endpoint URL with different account/provider/envVar must have distinct metadata signatures"
        )

        // 1. Cancellation propagation when config becomes invalid while detached fetches are running
        var liveConfig: CommitMessageAIConfig? = configA
        store.configProvider = { liveConfig }

        let modelsStarted = AsyncSignal()
        let balanceStarted = AsyncSignal()
        let modelsCancelled = AtomicFlag()
        let balanceCancelled = AtomicFlag()

        store.modelsFetcher = { _ in
            await modelsStarted.signal()
            return try await withTaskCancellationHandler {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return [AIModelInfo(id: "stale-a", displayName: "Stale A", rate: nil)]
            } onCancel: {
                modelsCancelled.set(true)
            }
        }
        store.balanceFetcher = { _ in
            await balanceStarted.signal()
            return await withTaskCancellationHandler {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return Task.isCancelled ? nil : AIBalanceInfo(label: "$99.99")
            } onCancel: {
                balanceCancelled.set(true)
            }
        }

        let inFlightTask = store.refreshMetadata(force: true)
        await modelsStarted.wait()
        await balanceStarted.wait()
        XCTAssertTrue(store.isRefreshingMeta)

        // Config becomes invalid -> refreshMetadata() must cancel both detached child tasks and clear state
        liveConfig = nil
        store.refreshMetadata()
        await inFlightTask?.value

        XCTAssertTrue(modelsCancelled.value, "Cancelling refreshMetadata must propagate cancellation to detached models task")
        XCTAssertTrue(balanceCancelled.value, "Cancelling refreshMetadata must propagate cancellation to detached balance task")
        XCTAssertTrue(store.availableModels.isEmpty)
        XCTAssertNil(store.balance)
        XCTAssertFalse(store.isRefreshingMeta)

        // 2. Load Account A successfully, then switch to Account B where fetch fails -> NEVER show Account A's cache!
        liveConfig = configA
        store.modelsFetcher = { cfg in
            if cfg == configA {
                return [AIModelInfo(id: "model-a-1", displayName: "Model A1", rate: "1x")]
            }
            throw CommitMessageGeneratorError.invalidHTTPResponse
        }
        store.balanceFetcher = { cfg in
            cfg == configA ? AIBalanceInfo(label: "$12.34") : nil
        }

        await store.refreshMetadata(force: true)?.value
        XCTAssertEqual(store.availableModels.map(\.id), ["model-a-1"])
        XCTAssertEqual(store.balance, AIBalanceInfo(label: "$12.34"))

        // Switch to Account B (failing)
        liveConfig = configB
        await store.refreshMetadata()?.value
        XCTAssertTrue(store.availableModels.isEmpty, "Failed Account B fetch must NEVER display Account A's cached models")
        XCTAssertNil(store.balance, "Failed Account B fetch must NEVER display Account A's cached balance")
        XCTAssertFalse(store.isRefreshingMeta)

        // After total failure on Account B, non-forced retry must NOT be suppressed for 30 seconds
        let retryCalls = AtomicCounter()
        store.modelsFetcher = { _ in
            retryCalls.increment()
            return [AIModelInfo(id: "model-b-1", displayName: "Model B1", rate: nil)]
        }
        store.balanceFetcher = { _ in AIBalanceInfo(label: "¥8.00") }
        await store.refreshMetadata(force: false)?.value
        XCTAssertEqual(retryCalls.value, 1, "Complete failure must not poison 30s metadata cache")
        XCTAssertEqual(store.availableModels.map(\.id), ["model-b-1"])
        XCTAssertEqual(store.balance, AIBalanceInfo(label: "¥8.00"))

        // 3. Stale request write-back prevention when liveConfig changes mid-flight without calling refreshMetadata again
        let slowEntered = AsyncSignal()
        let slowRelease = AsyncSignal()
        liveConfig = configA
        store.modelsFetcher = { _ in
            await slowEntered.signal()
            await slowRelease.wait()
            return [AIModelInfo(id: "late-a", displayName: "Late A", rate: nil)]
        }
        store.balanceFetcher = { _ in
            await slowRelease.wait()
            return AIBalanceInfo(label: "$55.00")
        }

        let slowTask = store.refreshMetadata(force: true)
        await slowEntered.wait()
        // Immediately cleared when switching away from B to A
        XCTAssertTrue(store.availableModels.isEmpty)
        XCTAssertNil(store.balance)

        // Live config changes to nil while slowTask is still in flight
        liveConfig = nil
        await slowRelease.signal()
        await slowTask?.value

        XCTAssertTrue(store.availableModels.isEmpty, "Stale response must not write back after config became invalid")
        XCTAssertNil(store.balance, "Stale balance must not write back after config became invalid")
        XCTAssertFalse(store.isRefreshingMeta)
    }

    // MARK: - 2B: Bounded Streaming Response Abort & Distinct Redirect Policies (100% Offline URLProtocol)

    private final class Batch5MockURLProtocol: URLProtocol, @unchecked Sendable {
        enum Scenario: Sendable {
            case streamedChunks(chunkSize: Int, chunkCount: Int, sendContentLength: Bool)
            case fixedResponse(statusCode: Int, headers: [String: String], body: Data)
            case redirect(location: String, finalBody: Data)
        }

        static let lock = NSLock()
        nonisolated(unsafe) static var scenario: Scenario = .fixedResponse(statusCode: 200, headers: [:], body: Data())
        nonisolated(unsafe) static var totalChunksSent: Int = 0
        nonisolated(unsafe) static var totalBytesSent: Int = 0
        nonisolated(unsafe) static var stopLoadingCalled: Bool = false
        nonisolated(unsafe) static var requestedPaths: [String] = []

        private let cancelled = AtomicFlag()

        static func reset(_ newScenario: Scenario) {
            lock.lock()
            scenario = newScenario
            totalChunksSent = 0
            totalBytesSent = 0
            stopLoadingCalled = false
            requestedPaths = []
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let currentScenario: Scenario = Self.lock.withLock {
                Self.requestedPaths.append(request.url?.path ?? "")
                return Self.scenario
            }

            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            switch currentScenario {
            case .streamedChunks(let chunkSize, let chunkCount, let sendContentLength):
                var headers: [String: String] = ["Content-Type": "application/json"]
                if sendContentLength {
                    headers["Content-Length"] = "\(chunkSize * chunkCount)"
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

                let chunk = Data(repeating: UInt8(ascii: "x"), count: chunkSize)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    for _ in 0..<chunkCount {
                        if self.cancelled.value { return }
                        Self.lock.withLock {
                            Self.totalChunksSent += 1
                            Self.totalBytesSent += chunk.count
                        }
                        self.client?.urlProtocol(self, didLoad: chunk)
                        // Small yield between chunks so consumer cancellation takes effect mid-stream.
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                    if !self.cancelled.value {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }

            case .fixedResponse(let statusCode, let headers, let body):
                let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)

            case .redirect(let location, let finalBody):
                if url.path.hasSuffix("/redirected") {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: finalBody)
                    client?.urlProtocolDidFinishLoading(self)
                } else {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 302,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Location": location]
                    )!
                    if let targetURL = URL(string: location, relativeTo: url)?.absoluteURL {
                        var redirectedReq = request
                        redirectedReq.url = targetURL
                        client?.urlProtocol(self, wasRedirectedTo: redirectedReq, redirectResponse: response)
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) { [weak self] in
                            guard let self, !self.cancelled.value else { return }
                            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                            self.client?.urlProtocolDidFinishLoading(self)
                        }
                    } else {
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocolDidFinishLoading(self)
                    }
                }
            }
        }

        override func stopLoading() {
            cancelled.set(true)
            Self.lock.withLock {
                Self.stopLoadingCalled = true
            }
        }
    }

    private func makeMockSessionConfig() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Batch5MockURLProtocol.self]
        return cfg
    }

    func testAIChatClientBoundedStreamingAbortsOversizedAndPreservesDistinctRedirectPolicies() async throws {
        let offlineConfig = makeFakeConfig(apiURL: "http://127.0.0.1:11434/v1")

        // 1. Streaming oversized chunked body (no Content-Length): 100 x 2KB = 200KB, limit = 4KB
        Batch5MockURLProtocol.reset(.streamedChunks(chunkSize: 2_048, chunkCount: 100, sendContentLength: false))
        do {
            _ = try await AIChatClient.chatDetailed(
                config: offlineConfig,
                messages: [["role": "user", "content": "hi"]],
                maxTokens: 64,
                timeout: 10,
                sessionConfiguration: makeMockSessionConfig(),
                maxResponseBytes: 4_096,
                apiKeyOverride: ""
            )
            XCTFail("Expected invalidHTTPResponse for oversized streaming response")
        } catch CommitMessageGeneratorError.invalidHTTPResponse {
            // Expected!
        }
        // Wait briefly for stopLoading callback to settle on URLSession thread
        try await Task.sleep(nanoseconds: 30_000_000)
        let (streamChunks, streamBytes, didStop) = Batch5MockURLProtocol.lock.withLock {
            (Batch5MockURLProtocol.totalChunksSent, Batch5MockURLProtocol.totalBytesSent, Batch5MockURLProtocol.stopLoadingCalled)
        }
        XCTAssertTrue(didStop, "Session cancellation should trigger URLProtocol.stopLoading() on oversized stream")
        XCTAssertLessThan(streamChunks, 50, "Oversized stream must abort well before downloading all 100 chunks (sent=\(streamChunks))")
        print("[Batch5 Measure] Bounded chat stream abort (limit=4096B, total=204800B): aborted after \(streamChunks) chunks (\(streamBytes) bytes), stopLoading=\(didStop)")

        // 2. Oversized Content-Length header aborts immediately
        Batch5MockURLProtocol.reset(.streamedChunks(chunkSize: 4_096, chunkCount: 100, sendContentLength: true))
        do {
            _ = try await AIChatClient.chatDetailed(
                config: offlineConfig,
                messages: [["role": "user", "content": "hi"]],
                maxTokens: 64,
                timeout: 10,
                sessionConfiguration: makeMockSessionConfig(),
                maxResponseBytes: 4_096,
                apiKeyOverride: ""
            )
            XCTFail("Expected invalidHTTPResponse for oversized Content-Length")
        } catch CommitMessageGeneratorError.invalidHTTPResponse {
            // Expected!
        }

        // 3. Valid chatDetailed, fetchModels, and fetchBalance offline responses succeed
        let okChatBody = Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"Hello offline!"}}]}"#.utf8)
        Batch5MockURLProtocol.reset(.fixedResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: okChatBody))
        let chatReply = try await AIChatClient.chatDetailed(
            config: offlineConfig,
            messages: [["role": "user", "content": "hi"]],
            maxTokens: 64,
            timeout: 10,
            sessionConfiguration: makeMockSessionConfig(),
            maxResponseBytes: 4_096,
            apiKeyOverride: ""
        )
        XCTAssertEqual(chatReply, AIChatResponse(content: "Hello offline!", finishReason: "stop"))

        let okModelsBody = Data(#"{"data":[{"id":"gpt-mock","display_name":"GPT Mock","rate":"1x"}]}"#.utf8)
        Batch5MockURLProtocol.reset(.fixedResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: okModelsBody))
        let models = try await AIChatClient.fetchModels(
            config: offlineConfig,
            timeout: 10,
            sessionConfiguration: makeMockSessionConfig(),
            maxResponseBytes: 4_096,
            apiKeyOverride: "fake-offline-token"
        )
        XCTAssertEqual(models, [AIModelInfo(id: "gpt-mock", displayName: "GPT Mock", rate: "1x")])

        let okCreditsBody = Data(#"{"total":42.5,"plan":"Pro","groups":[{"name":"Monthly","remain":42.5}]}"#.utf8)
        Batch5MockURLProtocol.reset(.fixedResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: okCreditsBody))
        let bal = await AIChatClient.fetchBalance(
            config: offlineConfig,
            timeout: 10,
            sessionConfiguration: makeMockSessionConfig(),
            maxResponseBytes: 4_096,
            apiKeyOverride: "fake-offline-token"
        )
        XCTAssertEqual(bal, AIBalanceInfo(label: "42.5", isCredits: true, detail: "Pro\nMonthly: 42.5"))

        // 4. Preserve distinct redirect rules:
        // AIChatClient MUST block even same-origin redirects (NoRedirectDelegate)
        let redirectTarget = "http://127.0.0.1:11434/v1/redirected"
        Batch5MockURLProtocol.reset(.redirect(location: redirectTarget, finalBody: okChatBody))
        do {
            _ = try await AIChatClient.chatDetailed(
                config: offlineConfig,
                messages: [["role": "user", "content": "hi"]],
                maxTokens: 64,
                timeout: 10,
                sessionConfiguration: makeMockSessionConfig(),
                apiKeyOverride: ""
            )
            XCTFail("AIChatClient must NOT follow redirects")
        } catch CommitMessageGeneratorError.httpError(let statusCode, _) {
            XCTAssertEqual(statusCode, 302)
        }
        let chatPaths = Batch5MockURLProtocol.lock.withLock { Batch5MockURLProtocol.requestedPaths }
        XCTAssertFalse(chatPaths.contains("/v1/redirected"), "AIChatClient NoRedirectDelegate must never hit redirect target")

        // CommitMessageGenerator MUST follow same-origin redirects (SameOriginRedirectDelegate)
        let okCommitBody = Data(#"{"choices":[{"message":{"content":"feat: follow same-origin redirect"}}]}"#.utf8)
        Batch5MockURLProtocol.reset(.redirect(location: redirectTarget, finalBody: okCommitBody))
        let commitMsg = try await CommitMessageGenerator.generate(
            config: offlineConfig,
            diffContext: "diff --git a/A.swift b/A.swift\n+let a = 1",
            preferredLocale: "en",
            sessionConfiguration: makeMockSessionConfig()
        )
        XCTAssertEqual(commitMsg, "feat: follow same-origin redirect")

        // CommitMessageGenerator MUST block cross-origin redirects
        Batch5MockURLProtocol.reset(.redirect(location: "http://127.0.0.1:9999/v1/redirected", finalBody: okCommitBody))
        do {
            _ = try await CommitMessageGenerator.generate(
                config: offlineConfig,
                diffContext: "diff --git a/A.swift b/A.swift\n+let a = 1",
                preferredLocale: "en",
                sessionConfiguration: makeMockSessionConfig()
            )
            XCTFail("CommitMessageGenerator must block cross-origin redirects")
        } catch CommitMessageGeneratorError.httpError(let statusCode, _) {
            XCTAssertEqual(statusCode, 302)
        }
    }

    // MARK: - 3: AI Chat Shared Helpers & Preserved Isolation Semantics

    @MainActor
    func testAIChatSharedHelpersAndPreservedSidebarVsInlineSemantics() {
        // 1. Reply sanitization
        let normal = AICodeText.sanitizeReply(AIChatResponse(
            content: "<think>hidden reasoning</think>\n  ```swift\nlet x = 1\n```  ",
            finishReason: "stop"
        ))
        XCTAssertEqual(normal.text, "```swift\nlet x = 1\n```")
        XCTAssertFalse(normal.isTruncated)
        XCTAssertFalse(normal.isEmpty)

        let truncatedByReason = AICodeText.sanitizeReply(AIChatResponse(
            content: "```swift\nlet x = 1\n```",
            finishReason: "max_tokens"
        ))
        XCTAssertTrue(truncatedByReason.isTruncated)

        let truncatedByFence = AICodeText.sanitizeReply(AIChatResponse(
            content: "```swift\nlet x = 1",
            finishReason: "stop"
        ))
        XCTAssertTrue(truncatedByFence.isTruncated)

        let emptyAfterStrip = AICodeText.sanitizeReply(AIChatResponse(
            content: "<think>only thoughts</think>   ",
            finishReason: "stop"
        ))
        XCTAssertTrue(emptyAfterStrip.isEmpty)

        // 2. AIChatMessage.fromResponse maps empty to .error and preserves intent/selection metadata
        let emptyMsg = AIChatMessage.fromResponse(
            AIChatResponse(content: "<think>x</think>", finishReason: "stop"),
            intent: .edit,
            selectionContextState: .notSent,
            endpointSignature: "sig"
        )
        XCTAssertEqual(emptyMsg.role, .error)
        XCTAssertEqual(emptyMsg.text, L10n("ai.chat.emptyReply"))

        // 3. History trimming respects boundary, drops errors, caps count, and drops orphaned leading assistant turns
        let historyInput: [AIChatMessage] = [
            AIChatMessage(role: .user, text: "old-u0"),
            AIChatMessage(role: .assistant, text: "old-a0"),
            AIChatMessage(role: .error, text: "err"),
            AIChatMessage(role: .assistant, text: "orphan-a1"),
            AIChatMessage(role: .user, text: "u1"),
            AIChatMessage(role: .assistant, text: "a1"),
            AIChatMessage(role: .user, text: "u2")
        ]
        let trimmed = AICodeText.trimmedHistoryMessages(from: historyInput, boundaryIndex: 2, maxCount: 4)
        XCTAssertEqual(trimmed.map(\.text), ["u1", "a1", "u2"])

        // 4. Shared pasteboard helper works cleanly on an isolated pasteboard (never touches real user clipboard)
        let testPB = NSPasteboard.withUniqueName()
        defer { testPB.releaseGlobally() }
        AICodeText.copyToPasteboard("let copied = 42", pasteboard: testPB)
        XCTAssertEqual(testPB.string(forType: .string), "let copied = 42")

        // 5. Shared inline markdown helper preserves content
        XCTAssertEqual(String(AICodeText.inlineMarkdown("Use `foo` here").characters), "Use foo here")

        // 6. Sidebar vs inline apply semantics stay strictly distinct
        let explainMsg = AIChatMessage(
            role: .assistant,
            text: "```swift\nlet demo = 1\n```",
            requestIntent: .explain,
            selectionContextState: .notSent
        )
        XCTAssertEqual(AICodeText.evaluateSidebarApply(message: explainMsg, code: "let demo = 1"), .allowed)
        XCTAssertEqual(
            AICodeText.evaluateInlineApply(message: explainMsg, code: "let demo = 1"),
            .blocked(reasonKey: "ai.apply.blockedExplanationOnly")
        )
    }
}
