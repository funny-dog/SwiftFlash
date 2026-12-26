import XCTest
@testable import SwiftFlash

final class PerformanceBenchmarkTests: XCTestCase {
    func testPercentileCalculations() {
        XCTAssertEqual(PerformanceBenchmark.percentile([], p: 50), 0)
        XCTAssertEqual(PerformanceBenchmark.percentile([42.0], p: 50), 42.0)
        XCTAssertEqual(PerformanceBenchmark.percentile([42.0], p: 95), 42.0)

        let samples = [10.0, 2.0, 8.0, 4.0, 6.0]
        XCTAssertEqual(PerformanceBenchmark.percentile(samples, p: 0), 2.0, accuracy: 0.001)
        XCTAssertEqual(PerformanceBenchmark.percentile(samples, p: 50), 6.0, accuracy: 0.001)
        XCTAssertEqual(PerformanceBenchmark.percentile(samples, p: 100), 10.0, accuracy: 0.001)
        XCTAssertEqual(PerformanceBenchmark.percentile(samples, p: 95), 9.6, accuracy: 0.001)
    }

    func testDisabledByDefaultInTests() {
        XCTAssertFalse(PerformanceBenchmark.isEnabled)
        XCTAssertFalse(PerformanceBenchmark.isAutoScrollEnabled)
        XCTAssertNil(PerformanceBenchmark.emitReportIfNeeded())
    }

    func testPhysicalFootprintReturnsPositiveMB() {
        let mb = PerformanceBenchmark.currentPhysicalFootprintMB()
        XCTAssertGreaterThan(mb, 0.0)
        XCTAssertLessThan(mb, 16_384.0)
    }

    func testReportJSONRoundTrip() throws {
        let report = PerformanceBenchmarkReport(
            coldStartToFirstFrameMs: 123.4,
            fileOpenMs: 56.7,
            fileByteCount: 1024,
            fileName: "sample.swift",
            physicalFootprintMB: 88.5,
            peakPhysicalFootprintMB: 96.2,
            highlightSampleCount: 10,
            highlightP50Ms: 2.1,
            highlightP95Ms: 5.4,
            scrollFrameSampleCount: 20,
            scrollFrameP50Ms: 1.5,
            scrollFrameP95Ms: 4.2,
            timestamp: 1_700_000_000
        )
        let json = try XCTUnwrap(PerformanceBenchmark.encodeJSON(report))
        let decoded = try JSONDecoder().decode(PerformanceBenchmarkReport.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, report)
    }
}
