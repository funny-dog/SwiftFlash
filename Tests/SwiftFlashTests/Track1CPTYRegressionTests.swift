import Foundation
import XCTest
@testable import SwiftFlash

final class Track1CPTYRegressionTests: XCTestCase {

    // MARK: - V-P1-15b: Private CSI & Intermediate Byte Sequences Must Not Corrupt State

    func testVT100IgnoresPrivateAndIntermediateCSISequences() {
        let emu = VT100TerminalEmulator(cols: 40, rows: 10)
        // Save cursor at (0, 0), move to (3, 5)
        emu.feed(string: "\u{1B}[s\u{1B}[4;6H")
        XCTAssertEqual(emu.cursorRow, 3)
        XCTAssertEqual(emu.cursorCol, 5)

        // ESC[>4;2m (xterm modifyOtherKeys) must NOT turn on SGR 4 underline
        // ESC[>1u (Kitty keyboard protocol) must NOT restore cursor to (0, 0)
        // ESC[2 q (DECSCUSR cursor style with space intermediate) must NOT fail/corrupt
        emu.feed(string: "\u{1B}[>4;2m\u{1B}[>1u\u{1B}[2 qA")

        XCTAssertEqual(emu.cursorRow, 3)
        XCTAssertEqual(emu.cursorCol, 6)
        XCTAssertEqual(emu.grid[3][5].char, "A")
        XCTAssertFalse(emu.grid[3][5].attrs.underline)
    }

    // MARK: - V-P1-15b: Shrinking Height Preserves Bottom Prompt Line

    func testVT100ResizeShrinkPreservesActiveCursorLineInView() {
        let emu = VT100TerminalEmulator(cols: 40, rows: 10)
        for i in 1...10 {
            let suffix = (i < 10) ? "\r\n" : ""
            emu.feed(string: "line \(i)\(suffix)")
        }
        XCTAssertEqual(emu.cursorRow, 9)
        XCTAssertEqual(emu.rowText(emu.grid[9]), "line 10")

        // Shrink from 10 rows to 5 rows: top 5 rows go to scrollback, line 10 stays visible at cursorRow 4
        emu.resize(cols: 40, rows: 5)
        XCTAssertEqual(emu.rows, 5)
        XCTAssertEqual(emu.cursorRow, 4)
        XCTAssertEqual(emu.rowText(emu.grid[4]), "line 10")
        XCTAssertEqual(emu.scrollback.count, 5)
        XCTAssertEqual(emu.rowText(emu.scrollback[0]), "line 1")
    }

    // MARK: - V-P1-15b: UTF-8 Overlong & Invalid Boundary Recovery

    func testUTF8StreamDecoderRejectsOverlongAndRecoversAtChunkBoundary() {
        var decoder = UTF8StreamDecoder()

        // Overlong 3-byte '/' (E0 80 AF) must produce replacement chars, never '/'
        let overlong = decoder.decode(Data([0xE0, 0x80, 0xAF]))
        XCTAssertFalse(overlong.contains("/"))
        XCTAssertTrue(overlong.contains("\u{FFFD}"))

        // Invalid continuation byte followed immediately by ASCII at chunk boundary must emit U+FFFD + 'A' right away
        let recovered = decoder.decode(Data([0xE2, 0x41]))
        XCTAssertEqual(recovered, "\u{FFFD}A")

        // Valid multi-byte Chinese character split across two chunks still decodes cleanly
        let part1 = decoder.decode(Data([0xE4, 0xB8]))
        XCTAssertEqual(part1, "")
        let part2 = decoder.decode(Data([0xAD]))
        XCTAssertEqual(part2, "中")
    }

    // MARK: - V-P0-05: Large 16KB Paste Into PTY Does Not Deadlock

    func testPTYWrite16KBPayloadDoesNotDeadlock() throws {
        final class OutputCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var text = ""
            private var readyFulfilled = false
            private var markerFulfilled = false

            func append(_ data: Data, readyMarker: String, finalMarker: String) -> (ready: Bool, final: Bool) {
                lock.lock()
                defer { lock.unlock() }
                text.append(String(decoding: data, as: UTF8.self))
                var hitReady = false
                var hitFinal = false
                if !readyFulfilled && text.contains(readyMarker) {
                    readyFulfilled = true
                    hitReady = true
                }
                if !markerFulfilled && text.contains(finalMarker) {
                    markerFulfilled = true
                    hitFinal = true
                }
                return (hitReady, hitFinal)
            }

            var byteCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return text.utf8.count
            }
        }

        let pty = PTYProcessController()
        let collector = OutputCollector()
        let readyMarker = "__PTY_READY__"
        let marker = "__PTY_16KB_OK__"
        let readyExp = expectation(description: "PTY interactive shell initializes and responds")
        let exp = expectation(description: "PTY drains >16KB write and executes trailing marker without deadlock")

        pty.onOutput = { chunk in
            let hits = collector.append(chunk, readyMarker: readyMarker, finalMarker: marker)
            if hits.ready {
                readyExp.fulfill()
            }
            if hits.final {
                exp.fulfill()
            }
        }

        try pty.start(workingDirectory: FileManager.default.temporaryDirectory, cols: 80, rows: 24)
        defer { pty.stop() }

        // Wait for login shell startup before flooding the PTY so startup rc scripts / zle init cannot flush early input.
        pty.write(Data("printf '%s\\n' '\(readyMarker)'\r".utf8))
        wait(for: [readyExp], timeout: 10.0)

        // Build >16KB multi-line payload using POSIX `:` no-op builtin (works in both zsh and bash without interactivecomments)
        let noopLine = ": " + String(repeating: "x", count: 80) + "\r"
        let payload = String(repeating: noopLine, count: 220) + "printf '%s\\n' '\(marker)'\r"
        XCTAssertGreaterThan(payload.utf8.count, 16_384)
        pty.write(Data(payload.utf8))

        wait(for: [exp], timeout: 10.0)
        XCTAssertGreaterThan(collector.byteCount, 0)
    }
}
