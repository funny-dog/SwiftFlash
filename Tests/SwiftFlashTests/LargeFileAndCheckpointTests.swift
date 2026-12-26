import Foundation
import XCTest
@testable import SwiftFlash

final class LargeFileAndCheckpointTests: XCTestCase {
    private var tempFiles: [URL] = []

    override func tearDownWithError() throws {
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        tempFiles.removeAll()
    }

    private func makeTempFile(_ content: String, ext: String = "log") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashSparse-\(UUID().uuidString).\(ext)")
        try Data(content.utf8).write(to: url)
        tempFiles.append(url)
        return url
    }

    func testFarJumpUsesApproximateLookbackThenConvergesToExact() {
        // Construct a Swift file with > 400 lines where a long block comment opens at line 10
        // and stays open past line 350 (far past the partial frontier of 128 lines and >96 lines lookback).
        var lines: [String] = []
        for i in 0..<10 {
            lines.append("let header\(i) = \(i)")
        }
        lines.append("/*")
        for i in 11..<380 {
            lines.append("   func insideComment\(i)() { let x = \(i) }")
        }
        lines.append("*/")
        lines.append("let afterComment = 999")
        let doc = lines.joined(separator: "\n") as NSString

        var table = LexicalCheckpointTable.initialPartial(for: doc, language: .swift, maxInitialLines: 128)
        XCTAssertFalse(table.isComplete)

        let farRange = doc.range(of: "func insideComment300")
        let farLineStart = doc.lineRange(for: farRange).location

        // Before background convergence: far jump returns immediately with isExact == false.
        let approx = table.lookupEntryState(
            atUTF16Offset: farLineStart,
            in: doc,
            language: .swift,
            approximateLookbackLines: 96
        )
        XCTAssertFalse(approx.isExact)

        // Advance checkpoints until complete.
        var iterations = 0
        while !table.isComplete && iterations < 10 {
            _ = table.advanceCheckpoints(batchLines: 128, in: doc, language: .swift)
            iterations += 1
        }
        XCTAssertTrue(table.isComplete)

        // After convergence: lookup at line 300 is exact AND recognizes .blockComment!
        let exact = table.lookupEntryState(
            atUTF16Offset: farLineStart,
            in: doc,
            language: .swift,
            approximateLookbackLines: 96
        )
        XCTAssertTrue(exact.isExact)
        XCTAssertEqual(exact.state, .blockComment)
    }

    func testSparseFileReaderLineStrideAndRandomSeek() throws {
        var lines: [String] = []
        for i in 0..<500 {
            lines.append("LINE_\(String(format: "%04d", i)): payload-value-\(i * 7)")
        }
        let content = lines.joined(separator: "\n") + "\n"
        let url = try makeTempFile(content)

        let reader = SparseFileReader(url: url)
        try reader.buildIndex()
        let snap = reader.snapshot()

        XCTAssertTrue(snap.isComplete)
        XCTAssertEqual(snap.totalLineCount, 500)
        // Checkpoints placed at least every 64 lines.
        XCTAssertGreaterThanOrEqual(snap.checkpoints.count, 500 / SparseFileReader.lineCheckpointStride)

        // Random seek checks (start, middle boundary, deep line, end).
        XCTAssertEqual(reader.readLine(at: 0), lines[0])
        XCTAssertEqual(reader.readLine(at: 64), lines[64])
        XCTAssertEqual(reader.readLine(at: 257), lines[257])
        XCTAssertEqual(reader.readLine(at: 499), lines[499])

        // Range read matches exact slice.
        let slice = reader.readLines(range: 190..<205)
        XCTAssertEqual(slice, Array(lines[190..<205]))
    }

    func testSparseFileReaderByteStrideForLongLines() throws {
        // 3 lines of ~100 KiB each: byte stride (64 KiB) should still create checkpoints.
        let bigLine0 = "A" + String(repeating: "x", count: 100_000)
        let bigLine1 = "B" + String(repeating: "y", count: 100_000)
        let bigLine2 = "C-short-tail"
        let content = [bigLine0, bigLine1, bigLine2].joined(separator: "\n") + "\n"
        let url = try makeTempFile(content)

        let reader = SparseFileReader(url: url)
        try reader.buildIndex()
        let snap = reader.snapshot()

        XCTAssertTrue(snap.isComplete)
        XCTAssertEqual(snap.totalLineCount, 3)
        XCTAssertGreaterThanOrEqual(snap.checkpoints.count, 3)
        XCTAssertEqual(reader.readLine(at: 2), bigLine2)
        // Oversized lines are safely truncated for display.
        let truncated = reader.readLine(at: 0, maxLineBytes: 1024)
        XCTAssertTrue(truncated.hasSuffix(" …"))
        XCTAssertLessThanOrEqual(truncated.utf8.count, 1040)
    }

    func testSparseFileReaderEmptyFile() throws {
        let url = try makeTempFile("")
        let reader = SparseFileReader(url: url)
        try reader.buildIndex()
        let snap = reader.snapshot()
        XCTAssertTrue(snap.isComplete)
        XCTAssertEqual(snap.totalLineCount, 0)
        XCTAssertEqual(reader.readLine(at: 0), "")
    }
}
