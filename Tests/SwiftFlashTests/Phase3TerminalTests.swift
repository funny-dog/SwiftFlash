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
}
