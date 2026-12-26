import XCTest
@testable import SwiftFlash

@MainActor
final class Phase3TerminalTests: XCTestCase {
    func testScrollbackSearchCaseSensitivityAndClearScrollback() {
        let emu = VT100TerminalEmulator(cols: 40, rows: 4)
        for i in 1...10 {
            emu.feed(string: "Line \(i): NeedleWord\r\n")
        }
        XCTAssertTrue(emu.scrollback.count > 0)

        let ci = emu.search(query: "needleword", caseSensitive: false)
        XCTAssertEqual(ci.count, 10)
        let cs = emu.search(query: "needleword", caseSensitive: true)
        XCTAssertEqual(cs.count, 0)

        emu.clearScrollback()
        XCTAssertEqual(emu.scrollback.count, 0)
    }

    func testSplitUTF8AndWideCJKAndEmojiAcrossChunks() {
        let emu = VT100TerminalEmulator(cols: 40, rows: 4)
        let raw = Data("中文🚀组合a\u{0301}".utf8)
        // Feed 1 byte at a time to stress cross-chunk UTF-8 decoding
        for b in raw {
            emu.feed(Data([b]))
        }
        let text = emu.plainScreenText()
        XCTAssertTrue(text.contains("中文"))
        XCTAssertTrue(text.contains("🚀"))
    }

    func testTerminalSplitLayoutRenameReorderAndClose() {
        let dirA = URL(fileURLWithPath: "/tmp/termA")
        let dirB = URL(fileURLWithPath: "/tmp/termB")
        let mgr = TerminalTabManager(workingDirectory: dirA)
        let first = mgr.tabs[0]
        let second = mgr.createTab(in: dirB, title: "Build")

        XCTAssertEqual(mgr.tabs.count, 2)
        mgr.renameTab(id: first.id, to: "Server")
        XCTAssertEqual(first.title, "Server")
        XCTAssertTrue(first.isCustomTitle)

        mgr.moveTab(id: second.id, to: first.id)
        XCTAssertEqual(mgr.tabs[0].id, second.id)

        mgr.splitTerminal(axis: .horizontal, fallbackDirectory: dirA)
        XCTAssertEqual(mgr.splitAxis, .horizontal)
        XCTAssertNotNil(mgr.secondarySession)

        mgr.closeSecondarySplit(confirmActiveTask: false)
        XCTAssertEqual(mgr.splitAxis, .single)
        XCTAssertNil(mgr.secondarySession)

        mgr.closeOtherTabs(keeping: second.id, fallbackDirectory: dirA)
        XCTAssertEqual(mgr.tabs.count, 1)
        XCTAssertEqual(mgr.tabs[0].id, second.id)
        mgr.shutdownAll()
    }

    func testURLDetectionWordSelectionAndMultilinePasteGuard() {
        XCTAssertEqual(
            PTYTerminalNSView.extractWebURL(in: "Visit https://example.com/docs?a=1.")?.absoluteString,
            "https://example.com/docs?a=1"
        )
        XCTAssertNil(PTYTerminalNSView.extractWebURL(in: "no url here"))

        XCTAssertFalse(PTYTerminalNSView.requiresMultilinePasteConfirmation("echo hi\n"))
        XCTAssertTrue(PTYTerminalNSView.requiresMultilinePasteConfirmation("echo 1\necho 2"))

        let cells = Array("hello world_123!").map { TerminalCell(char: $0) }
        let range = PTYTerminalNSView.wordRange(at: 8, in: cells)
        XCTAssertEqual(range, 6...14)
    }

    func testPersistedTerminalLayoutRestoresOnlyDirectories() {
        let dir = FileManager.default.temporaryDirectory
        let mgr = TerminalTabManager(workingDirectory: dir)
        let layout = PersistedTerminalLayout(
            tabDirectories: [dir.path, "/nonexistent-dir-xyz"],
            tabTitles: ["Main", ""],
            activeTabIndex: 1,
            splitAxis: "vertical",
            splitRatio: 0.4,
            secondaryDirectory: dir.path
        )
        mgr.restoreLayout(layout, fallbackDirectory: dir)
        XCTAssertEqual(mgr.tabs.count, 2)
        XCTAssertEqual(mgr.tabs[0].title, "Main")
        XCTAssertEqual(mgr.tabs[1].currentDirectory.standardized.path, dir.standardized.path)
        XCTAssertEqual(mgr.splitAxis, .vertical)
        XCTAssertNotNil(mgr.secondarySession)
        mgr.shutdownAll()
    }

    // MARK: - Wide-Character Grid Invariant Helpers & Regression Tests

    private func assertValidWideCellGrid(
        _ emu: VT100TerminalEmulator,
        context: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let prefix = context.isEmpty ? "" : "[\(context)] "
        for (r, row) in emu.grid.enumerated() {
            XCTAssertEqual(row.count, emu.cols, "\(prefix)row \(r) width mismatch", file: file, line: line)
            for (c, cell) in row.enumerated() {
                XCTAssertTrue(
                    cell.width == 0 || cell.width == 1 || cell.width == 2,
                    "\(prefix)invalid cell width \(cell.width) at (\(r),\(c))",
                    file: file,
                    line: line
                )
                if cell.width == 0 {
                    XCTAssertTrue(
                        c > 0 && row[c - 1].width == 2,
                        "\(prefix)orphan continuation cell (width=0) at (\(r),\(c)); prev width=\(c > 0 ? Int(row[c - 1].width) : -1)",
                        file: file,
                        line: line
                    )
                } else if cell.width == 2 {
                    XCTAssertTrue(
                        c + 1 < row.count && row[c + 1].width == 0,
                        "\(prefix)dangling wide lead cell (width=2) at (\(r),\(c)); next width=\(c + 1 < row.count ? Int(row[c + 1].width) : -1)",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }

    func testWideCharacterOverwriteCleansIntersectingSpanAndPreservesNeighbors() {
        // Case 1: "a中b" + CR + "汉" — wide char overwrites narrow + lead half of existing wide char
        let emu = VT100TerminalEmulator(cols: 20, rows: 4)
        emu.feed(string: "a中b\r汉")
        assertValidWideCellGrid(emu, context: "a中b + CR + 汉")
        XCTAssertEqual(Array(emu.grid[0].prefix(5)).map(\.width), [2, 0, 1, 1, 1])
        XCTAssertEqual(emu.grid[0][0].char, "汉")
        XCTAssertEqual(emu.grid[0][2].char, " ")
        XCTAssertEqual(emu.grid[0][3].char, "b")
        XCTAssertEqual(emu.rowText(emu.grid[0]), "汉 b")
        XCTAssertEqual(emu.plainScreenText().split(separator: "\n", omittingEmptySubsequences: false).first, "汉 b")
        XCTAssertEqual(emu.cursorRow, 0)
        XCTAssertEqual(emu.cursorCol, 2)

        // Case 2: wide char spanning continuation of first wide char and lead of second wide char
        let emu2 = VT100TerminalEmulator(cols: 20, rows: 4)
        emu2.feed(string: "中文x\u{1B}[2G汉")
        assertValidWideCellGrid(emu2, context: "中文x overwrite at col 1")
        XCTAssertEqual(Array(emu2.grid[0].prefix(5)).map(\.width), [1, 2, 0, 1, 1])
        XCTAssertEqual(emu2.rowText(emu2.grid[0]), " 汉 x")
        XCTAssertEqual(emu2.cursorRow, 0)
        XCTAssertEqual(emu2.cursorCol, 3)

        // Case 3: narrow char overwriting continuation half and lead half
        let emu3 = VT100TerminalEmulator(cols: 20, rows: 4)
        emu3.feed(string: "a中b\u{1B}[3Gc")
        assertValidWideCellGrid(emu3, context: "narrow over continuation")
        XCTAssertEqual(emu3.rowText(emu3.grid[0]), "a cb")
        XCTAssertEqual(emu3.cursorCol, 3)

        let emu4 = VT100TerminalEmulator(cols: 20, rows: 4)
        emu4.feed(string: "a中b\u{1B}[2Gc")
        assertValidWideCellGrid(emu4, context: "narrow over lead")
        XCTAssertEqual(emu4.rowText(emu4.grid[0]), "ac b")
        XCTAssertEqual(emu4.cursorCol, 2)

        // Case 4: wide char written at cols-1 where cols-1 holds continuation of a wide char at cols-2
        let emu5 = VT100TerminalEmulator(cols: 20, rows: 4)
        emu5.feed(string: String(repeating: "a", count: 18) + "中\u{1B}[20G汉")
        assertValidWideCellGrid(emu5, context: "wide char wrap at cols-1 over continuation")
        XCTAssertEqual(emu5.rowText(emu5.grid[0]), String(repeating: "a", count: 18))
        XCTAssertEqual(emu5.rowText(emu5.grid[1]), "汉")
        XCTAssertEqual(emu5.cursorRow, 1)
        XCTAssertEqual(emu5.cursorCol, 2)
    }

    func testWideCharacterEraseOperationsMaintainGridInvariant() {
        // EL 0 starting on continuation cell
        let el0 = VT100TerminalEmulator(cols: 20, rows: 4)
        el0.feed(string: "中a\u{1B}[2G\u{1B}[0K")
        assertValidWideCellGrid(el0, context: "EL 0 on continuation")
        XCTAssertEqual(el0.rowText(el0.grid[0]), "")
        XCTAssertEqual(el0.cursorCol, 1)

        // EL 1 ending on lead cell
        let el1 = VT100TerminalEmulator(cols: 20, rows: 4)
        el1.feed(string: "a中b\u{1B}[2G\u{1B}[1K")
        assertValidWideCellGrid(el1, context: "EL 1 on lead")
        XCTAssertEqual(el1.rowText(el1.grid[0]), "   b")
        XCTAssertEqual(el1.cursorCol, 1)

        // ED 0 starting on continuation cell
        let ed0 = VT100TerminalEmulator(cols: 20, rows: 4)
        ed0.feed(string: "中a\r\nxy\u{1B}[1;2H\u{1B}[0J")
        assertValidWideCellGrid(ed0, context: "ED 0 on continuation")
        XCTAssertEqual(ed0.rowText(ed0.grid[0]), "")
        XCTAssertEqual(ed0.rowText(ed0.grid[1]), "")

        // ED 1 ending on lead cell
        let ed1 = VT100TerminalEmulator(cols: 20, rows: 4)
        ed1.feed(string: "xy\r\na中b\u{1B}[2;2H\u{1B}[1J")
        assertValidWideCellGrid(ed1, context: "ED 1 on lead")
        XCTAssertEqual(ed1.rowText(ed1.grid[0]), "")
        XCTAssertEqual(ed1.rowText(ed1.grid[1]), "   b")

        // ECH intersecting both left (continuation) and right (lead) wide boundaries
        let ech = VT100TerminalEmulator(cols: 20, rows: 4)
        ech.feed(string: "中文z\u{1B}[2G\u{1B}[2X")
        assertValidWideCellGrid(ech, context: "ECH across two wide chars")
        XCTAssertEqual(ech.rowText(ech.grid[0]), "    z")
        XCTAssertEqual(ech.cursorCol, 1)
    }

    func testWideCharacterInsertAndDeleteCharsMaintainGridInvariant() {
        // ICH at continuation cell splits wide char
        let ichMid = VT100TerminalEmulator(cols: 20, rows: 4)
        ichMid.feed(string: "中a\u{1B}[2G\u{1B}[1@")
        assertValidWideCellGrid(ichMid, context: "ICH at continuation")
        XCTAssertEqual(ichMid.rowText(ichMid.grid[0]), "   a")
        XCTAssertEqual(ichMid.cursorCol, 1)

        // ICH pushing wide char at cols-2..cols-1 off right edge
        let ichEdge = VT100TerminalEmulator(cols: 20, rows: 4)
        ichEdge.feed(string: String(repeating: "a", count: 18) + "中\u{1B}[1G\u{1B}[1@")
        assertValidWideCellGrid(ichEdge, context: "ICH pushing wide char off right edge")
        XCTAssertEqual(ichEdge.rowText(ichEdge.grid[0]), " " + String(repeating: "a", count: 18))

        // DCH starting at continuation cell
        let dchCont = VT100TerminalEmulator(cols: 20, rows: 4)
        dchCont.feed(string: "中a\u{1B}[2G\u{1B}[1P")
        assertValidWideCellGrid(dchCont, context: "DCH at continuation")
        XCTAssertEqual(dchCont.rowText(dchCont.grid[0]), " a")
        XCTAssertEqual(dchCont.cursorCol, 1)

        // DCH ending at lead cell
        let dchLead = VT100TerminalEmulator(cols: 20, rows: 4)
        dchLead.feed(string: "a中b\u{1B}[1G\u{1B}[2P")
        assertValidWideCellGrid(dchLead, context: "DCH ending at lead")
        XCTAssertEqual(dchLead.rowText(dchLead.grid[0]), " b")
        XCTAssertEqual(dchLead.cursorCol, 0)
    }

    func testWideCharacterResizeNarrowingMaintainsGridInvariant() {
        // Primary screen resize narrowing right through a wide character
        let emu = VT100TerminalEmulator(cols: 22, rows: 4)
        emu.feed(string: String(repeating: "a", count: 19) + "中b")
        emu.resize(cols: 20, rows: 4)
        assertValidWideCellGrid(emu, context: "primary resize narrowing mid-wide-char")
        XCTAssertEqual(emu.rowText(emu.grid[0]), String(repeating: "a", count: 19))

        // Alternate screen restore after narrowing resize
        let alt = VT100TerminalEmulator(cols: 22, rows: 4)
        alt.feed(string: String(repeating: "a", count: 19) + "中b\u{1B}[?1049h")
        alt.resize(cols: 20, rows: 4)
        alt.feed(string: "\u{1B}[?1049l")
        assertValidWideCellGrid(alt, context: "alt screen exit resize narrowing mid-wide-char")
        XCTAssertEqual(alt.rowText(alt.grid[0]), String(repeating: "a", count: 19))
    }
}
