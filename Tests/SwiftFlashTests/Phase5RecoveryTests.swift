import Foundation
import XCTest
@testable import SwiftFlash

final class Phase5RecoveryTests: XCTestCase {
    private func isolatedStore() -> RecoveryStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return RecoveryStore(directory: directory, pid: Int32.max)
    }

    private func draft(_ text: String, path: String? = nil) -> RecoveryDraft {
        RecoveryDraft(title: "测试.swift", path: path, project: "/example", text: text,
                      language: "Swift", encoding: String.Encoding.utf8.rawValue, date: Date())
    }

    func testAtomicRewriteDoesNotTouchOriginalAndUsesPrivatePermissions() throws {
        let store = isolatedStore(), id = UUID()
        try store.write(draft("untitled"), id: id)
        let source = store.directory.appendingPathComponent("source.txt")
        try Data("external".utf8).write(to: source)
        let revision = draft("编辑🌏\r\n", path: source.path)
        try store.write(revision, id: id)
        XCTAssertEqual(try RecoveryStore.read(store.location(id)), revision)
        XCTAssertEqual(try Data(contentsOf: source), Data("external".utf8))
        let fm = FileManager.default
        XCTAssertEqual(try fm.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fm.attributesOfItem(atPath: store.location(id).path)[.posixPermissions] as? Int, 0o600)
        try fm.removeItem(at: source)
        XCTAssertEqual(try RecoveryStore.read(store.location(id)).text, revision.text)
    }

    func testRecoverySkipsLiveOwnersAndSymlinksAndIsolatesCorruption() throws {
        let store = isolatedStore(), a = UUID(), b = UUID()
        let current = RecoveryStore(directory: store.directory, pid: ProcessInfo.processInfo.processIdentifier)
        try current.write(draft("live"), id: a)
        try store.write(draft(""), id: a)
        try store.write(draft("old"), id: b)
        try Data([0xff]).write(to: store.location(b))
        try FileManager.default.createSymbolicLink(at: store.location(UUID()), withDestinationURL: store.location(a))
        XCTAssertEqual(
            Set(try current.candidates().map { $0.resolvingSymlinksInPath().standardized.path }),
            Set([store.location(a), store.location(b)].map { $0.resolvingSymlinksInPath().standardized.path })
        )
        XCTAssertThrowsError(try RecoveryStore.read(store.location(b)))
        XCTAssertEqual(try RecoveryStore.read(store.location(a)).text, "")
        try FileManager.default.removeItem(at: store.location(a))
        XCTAssertEqual(
            try current.candidates().map { $0.resolvingSymlinksInPath().standardized.path },
            [store.location(b).resolvingSymlinksInPath().standardized.path]
        )
    }

    func testReducedModeThresholdsAndLineEndings() {
        XCTAssertFalse(DocumentPolicy.requiresReducedMode(String(repeating: "a", count: 65535)))
        XCTAssertTrue(DocumentPolicy.requiresReducedMode(String(repeating: "a", count: 65536)))
        XCTAssertFalse(DocumentPolicy.requiresReducedMode(String(repeating: "\r\n", count: 99999)))
        XCTAssertTrue(DocumentPolicy.requiresReducedMode(String(repeating: "\r", count: 100000)))
        XCTAssertTrue(DocumentPolicy.requiresReducedMode(String(repeating: "a", count: DocumentPolicy.byteLimit + 1)))
        XCTAssertFalse(DocumentPolicy.requiresReducedMode("short"))
    }

    func testExactUnicodeEdits() {
        XCTAssertEqual("é", "e\u{301}")
        XCTAssertFalse(DocumentPolicy.identical("é", "e\u{301}"))
        XCTAssertTrue(DocumentPolicy.identical("🌏中文", "🌏中文"))
        XCTAssertFalse(DocumentPolicy.identical("\r\n", "\n"))
    }
}
