import Foundation
import XCTest
@testable import SwiftFlash

final class Phase5ProtocolTests: XCTestCase {
    func testEmptyEditBatchAndSurrogateBoundaries() throws {
        let text = "a\r\n🌏e\u{301}"
        XCTAssertEqual(try LSPTextUtilities.validateAndResolveEdits([], in: text).get(), [])
        func insertion(_ column: Int) -> LSPTextEdit {
            let p = LSPPosition(line: 1, character: column)
            return LSPTextEdit(range: LSPRange(start: p, end: p), newText: "!")
        }
        for column in [-1, 1, Int.max] {
            XCTAssertThrowsError(try LSPTextUtilities.validateAndResolveEdits([insertion(column)], in: text).get()) {
                XCTAssertFalse($0.localizedDescription.isEmpty)
            }
        }
        let edit = try LSPTextUtilities.validateAndResolveEdits([insertion(2)], in: text).get()
        XCTAssertEqual(LSPTextUtilities.applyResolvedEdits(edit, to: text), "a\r\n🌏!e\u{301}")
        XCTAssertEqual(LSPTextUtilities.clampedUTF16Offset(for: .init(line: 1, character: .max), in: text),
                       text.utf16.count)
    }

    func testRejectsRemoteFileAuthorityAndRedactsAuthorization() {
        XCTAssertNil(LSPTextUtilities.fileURL(fromURI: "file://elsewhere/tmp/test"))
        XCTAssertNil(LSPTextUtilities.fileURL(fromURI: "file:///tmp/file%00other"))
        XCTAssertFalse(LSPTextUtilities.sanitizeLogMessage("Authorization: Bearer sample-value").contains("sample-value"))
    }

    func testSettingsDistinguishNumbersFromBooleans() {
        let result = ProjectSettingsLoader.parse(Data(#"{"tabWidth":true,"formatOnSave":1,"wordWrap":false}"#.utf8))
        XCTAssertNil(result.settings.tabWidth)
        XCTAssertNil(result.settings.formatOnSave)
        XCTAssertEqual(result.settings.wordWrap, false)
        XCTAssertEqual(result.errors.count, 2)
    }
}
