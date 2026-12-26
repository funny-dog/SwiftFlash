import Darwin
import Foundation
import os

// MARK: - Opt-in Read-Only Performance Benchmark Harness (SWIFTFLASH_BENCH)

struct PerformanceBenchmarkReport: Codable, Equatable, Sendable {
    let coldStartToFirstFrameMs: Double?
    let fileOpenMs: Double?
    let fileByteCount: Int?
    let fileName: String?
    let physicalFootprintMB: Double
    let peakPhysicalFootprintMB: Double
    let highlightSampleCount: Int
    let highlightP50Ms: Double
    let highlightP95Ms: Double
    let scrollFrameSampleCount: Int
    let scrollFrameP50Ms: Double
    let scrollFrameP95Ms: Double
    let timestamp: TimeInterval
}

final class PerformanceBenchmark: @unchecked Sendable {
    static let shared = PerformanceBenchmark()

    static let isEnabled: Bool = {
        guard let raw = ProcessInfo.processInfo.environment["SWIFTFLASH_BENCH"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !raw.isEmpty && raw != "0" && raw.lowercased() != "false"
    }()

    static let isAutoScrollEnabled: Bool = {
        guard isEnabled,
              let raw = ProcessInfo.processInfo.environment["SWIFTFLASH_BENCH_AUTOSCROLL"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !raw.isEmpty && raw != "0" && raw.lowercased() != "false"
    }()

    static let shouldExitAfterBench: Bool = {
        guard isEnabled,
              let raw = ProcessInfo.processInfo.environment["SWIFTFLASH_BENCH_EXIT"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !raw.isEmpty && raw != "0" && raw.lowercased() != "false"
    }()

    static let outputPath: String? = {
        guard isEnabled,
              let raw = ProcessInfo.processInfo.environment["SWIFTFLASH_BENCH_OUT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }()

    private struct State {
        var processStartNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
        var firstFrameMs: Double?
        var fileOpenMs: Double?
        var fileByteCount: Int?
        var fileName: String?
        var peakFootprintMB: Double = 0
        var highlightSamplesMs: [Double] = []
        var scrollFrameSamplesMs: [Double] = []
        var autoScrollStarted = false
        var reportEmitted = false
    }

    private static let maxSamples = 512
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private init() {}

    static func markProcessStart() {
        guard isEnabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        shared.lock.withLock { state in
            state.processStartNanos = now
            let fp = currentPhysicalFootprintMB()
            if fp > state.peakFootprintMB { state.peakFootprintMB = fp }
        }
    }

    static func markFirstFrame() {
        guard isEnabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        shared.lock.withLock { state in
            guard state.firstFrameMs == nil else { return }
            state.firstFrameMs = Double(now &- state.processStartNanos) / 1_000_000.0
            let fp = currentPhysicalFootprintMB()
            if fp > state.peakFootprintMB { state.peakFootprintMB = fp }
        }
    }

    static func markFileOpened(fileName: String, byteCount: Int, durationMs: Double) {
        guard isEnabled else { return }
        let fp = currentPhysicalFootprintMB()
        shared.lock.withLock { state in
            state.fileName = fileName
            state.fileByteCount = byteCount
            state.fileOpenMs = durationMs
            if fp > state.peakFootprintMB { state.peakFootprintMB = fp }
        }
    }

    static func sampleFootprint() {
        guard isEnabled else { return }
        let fp = currentPhysicalFootprintMB()
        shared.lock.withLock { state in
            if fp > state.peakFootprintMB { state.peakFootprintMB = fp }
        }
    }

    static func recordHighlight(durationMs: Double) {
        guard isEnabled, durationMs.isFinite, durationMs >= 0 else { return }
        shared.lock.withLock { state in
            if state.highlightSamplesMs.count < maxSamples {
                state.highlightSamplesMs.append(durationMs)
            }
        }
    }

    static func recordScrollFrame(durationMs: Double) {
        guard isEnabled, durationMs.isFinite, durationMs >= 0 else { return }
        shared.lock.withLock { state in
            if state.scrollFrameSamplesMs.count < maxSamples {
                state.scrollFrameSamplesMs.append(durationMs)
            }
        }
    }

    static func claimAutoScrollSlot() -> Bool {
        guard isAutoScrollEnabled else { return false }
        return shared.lock.withLock { state in
            if state.autoScrollStarted { return false }
            state.autoScrollStarted = true
            return true
        }
    }

    static func snapshotReport() -> PerformanceBenchmarkReport {
        let currentFP = currentPhysicalFootprintMB()
        return shared.lock.withLock { state in
            let peak = max(state.peakFootprintMB, currentFP)
            state.peakFootprintMB = peak
            return PerformanceBenchmarkReport(
                coldStartToFirstFrameMs: state.firstFrameMs,
                fileOpenMs: state.fileOpenMs,
                fileByteCount: state.fileByteCount,
                fileName: state.fileName,
                physicalFootprintMB: currentFP,
                peakPhysicalFootprintMB: peak,
                highlightSampleCount: state.highlightSamplesMs.count,
                highlightP50Ms: percentile(state.highlightSamplesMs, p: 50),
                highlightP95Ms: percentile(state.highlightSamplesMs, p: 95),
                scrollFrameSampleCount: state.scrollFrameSamplesMs.count,
                scrollFrameP50Ms: percentile(state.scrollFrameSamplesMs, p: 50),
                scrollFrameP95Ms: percentile(state.scrollFrameSamplesMs, p: 95),
                timestamp: Date().timeIntervalSince1970
            )
        }
    }

    @discardableResult
    static func emitReportIfNeeded(force: Bool = false) -> PerformanceBenchmarkReport? {
        guard isEnabled else { return nil }
        let shouldEmit = shared.lock.withLock { state -> Bool in
            if !force && state.reportEmitted { return false }
            state.reportEmitted = true
            return true
        }
        guard shouldEmit else { return nil }
        let report = snapshotReport()
        if let json = encodeJSON(report) {
            if let path = outputPath {
                try? json.write(toFile: path, atomically: true, encoding: .utf8)
            }
            print("SWIFTFLASH_BENCH_JSON:\(json)")
            fflush(stdout)
        }
        return report
    }

    static func encodeJSON(_ report: PerformanceBenchmarkReport) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(report) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clampedP = max(0, min(100, p))
        if sorted.count == 1 { return sorted[0] }
        let rank = (clampedP / 100.0) * Double(sorted.count - 1)
        let lo = Int(floor(rank))
        let hi = Int(ceil(rank))
        if lo == hi { return sorted[lo] }
        let fraction = rank - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * fraction
    }

    /// Reads the process's actual physical footprint via Mach `task_vm_info`,
    /// matching Apple's `footprint` utility without spawning a subprocess.
    static func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    // Test-only helper to reset state cleanly between XCTest assertions.
    func _resetForTesting() {
        lock.withLock { state in
            state = State()
        }
    }
}
