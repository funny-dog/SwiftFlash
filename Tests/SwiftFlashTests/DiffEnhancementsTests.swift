import XCTest
@testable import SwiftFlash

final class DiffEnhancementsTests: XCTestCase {
    func testWordLevelDiffHighlightsOnlyChangedTokens() {
        let pair = DiffWordDiffer.computePair(
            old: "let count = oldValue + 1",
            new: "let count = newValue + 1"
        )
        let oldChanged = pair.old.filter(\.isChanged).map(\.text).joined()
        let newChanged = pair.new.filter(\.isChanged).map(\.text).joined()
        XCTAssertEqual(oldChanged, "oldValue")
        XCTAssertEqual(newChanged, "newValue")

        let oldUnchanged = pair.old.filter { !$0.isChanged }.map(\.text).joined()
        XCTAssertEqual(oldUnchanged, "let count =  + 1")
    }

    func testWordLevelDiffHandlesEmptyAndLongMinifiedLines() {
        let emptyPair = DiffWordDiffer.computePair(old: "", new: "hello world")
        XCTAssertTrue(emptyPair.old.isEmpty)
        XCTAssertEqual(emptyPair.new, [DiffWordSegment(text: "hello world", isChanged: true)])

        let longOld = "prefix " + (0..<300).map { "a\($0)" }.joined(separator: " ") + " suffix"
        let longNew = "prefix " + (0..<300).map { "b\($0)" }.joined(separator: " ") + " suffix"
        let longPair = DiffWordDiffer.computePair(old: longOld, new: longNew)
        XCTAssertEqual(longPair.old.first?.text, "prefix ")
        XCTAssertEqual(longPair.old.first?.isChanged, false)
        XCTAssertEqual(longPair.old.last?.text, " suffix")
        XCTAssertEqual(longPair.old.last?.isChanged, false)
    }

    func testDiffFolderCollapsesLongContextAndRetainsFourLinesAroundChanges() {
        var rows: [GitSideBySideRow] = [
            GitSideBySideRow(id: 0, oldLineNumber: nil, oldText: "@@ -1,22 +1,22 @@", oldKind: .header,
                             newLineNumber: nil, newText: "@@ -1,22 +1,22 @@", newKind: .header)
        ]
        // 1 changed line
        rows.append(GitSideBySideRow(id: 1, oldLineNumber: 1, oldText: "old1", oldKind: .deleted,
                                     newLineNumber: 1, newText: "new1", newKind: .added))
        // 20 unchanged context lines
        for i in 2...21 {
            rows.append(GitSideBySideRow(id: i, oldLineNumber: i, oldText: "ctx \(i)", oldKind: .context,
                                         newLineNumber: i, newText: "ctx \(i)", newKind: .context))
        }
        // Another change at the end
        rows.append(GitSideBySideRow(id: 22, oldLineNumber: 22, oldText: "oldEnd", oldKind: .deleted,
                                     newLineNumber: 22, newText: "newEnd", newKind: .added))

        let folded = DiffFolder.foldRows(rows, contextLines: 4, expandedIDs: [])
        let regions = folded.compactMap { item -> (String, Int)? in
            if case .foldedRegion(let id, let count, _, _) = item { return (id, count) }
            return nil
        }
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].1, 12) // 20 - 4 top - 4 bottom = 12 hidden

        // Expanding restores all 23 original rows.
        let expanded = DiffFolder.foldRows(rows, contextLines: 4, expandedIDs: [regions[0].0])
        XCTAssertEqual(expanded.count, rows.count)

        // Visible index lookup maps original row ID cleanly.
        let endIdx = DiffFolder.visibleIndex(forOriginalRowIndex: 22, in: folded)
        XCTAssertEqual(endIdx, folded.count - 1)
    }

    func testUnifiedEntriesIncludeFoldAndWordSegments() {
        var rows: [GitSideBySideRow] = []
        for i in 0..<12 {
            rows.append(GitSideBySideRow(id: i, oldLineNumber: i + 1, oldText: "same \(i)", oldKind: .context,
                                         newLineNumber: i + 1, newText: "same \(i)", newKind: .context))
        }
        rows.append(GitSideBySideRow(id: 12, oldLineNumber: 13, oldText: "var x = 1", oldKind: .deleted,
                                     newLineNumber: 13, newText: "var x = 2", newKind: .added))

        let unified = DiffFolder.unifiedItems(from: rows, contextLines: 4, expandedIDs: [])
        XCTAssertTrue(unified.contains { if case .foldedRegion(_, let c, _, _) = $0 { return c == 4 } else { return false } })
        let added = unified.first { if case .line(_, .added, _, _, _, _, _) = $0 { return true } else { return false } }
        if case .line(_, .added, _, _, _, let segs, _) = added {
            XCTAssertEqual(segs?.filter(\.isChanged).map(\.text).joined(), "2")
        } else {
            XCTFail("Expected added unified line with word segments")
        }
    }
}
