import Foundation
import XCTest
@testable import SwiftFlash

final class Phase5BufferTests: XCTestCase {
    @MainActor
    func testBufferVersionAndUnicodeDirtyTracking() async {
        var tab = EditorTab(id: UUID(), url: nil, title: "Test", content: "é", savedContent: "é", language: .plainText)
        XCTAssertTrue(tab.updateBufferContent("e\u{301}"))
        XCTAssertTrue(tab.isDirty)
        XCTAssertFalse(tab.updateBufferContent("e\u{301}"))
        XCTAssertEqual(tab.contentVersion, 1)
        XCTAssertTrue(tab.updateBufferContent("é"))
        XCTAssertFalse(tab.isDirty)
        _ = tab.updateBufferContent(String(repeating: "x", count: 65536))
        XCTAssertTrue(tab.isLargeFileMode)
        tab.replaceBufferAndMarkSaved("abc")
        XCTAssertFalse(tab.isLargeFileMode)
        XCTAssertFalse(tab.isDirty)
    }

    func testReadOnlyFileAndSymlinkSave() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("原始 file")
        let link = root.appendingPathComponent("shortcut")
        try Data("old".utf8).write(to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        XCTAssertThrowsError(try SafeTextFileIO.writeDocument(Data(), to: link))
        XCTAssertEqual(try Data(contentsOf: file), Data("old".utf8))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try SafeTextFileIO.writeDocument(Data("new".utf8), to: link)
        XCTAssertEqual(try Data(contentsOf: file), Data("new".utf8))
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o755)
        XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }
}
