import AppKit
@preconcurrency import CodeEditTextView
import XCTest
@testable import SwiftFlash

@MainActor
final class EditorTypographyTests: XCTestCase {
    func testLilexEditorMatchesEighteenPointGrid() throws {
        let manager = ThemeManager.shared
        let previous = manager.editorFontFamily
        defer { manager.editorFontFamily = previous }
        manager.editorFontFamily = "Lilex"
        let font = manager.editorFont(size: 18, weight: .regular)
        XCTAssertEqual(font.familyName, "Lilex")
        XCTAssertTrue(font.isFixedPitch)
        XCTAssertEqual(manager.editorItalicFont(size: 18)?.familyName, "Lilex")
        let gutter = manager.gutterFont(editorSize: 18)
        XCTAssertEqual(gutter.familyName, font.familyName)
        XCTAssertEqual(gutter.pointSize, font.pointSize)
        XCTAssertEqual(manager.computedLineHeight(for: font, multiplier: EditorLineHeightPreset.comfortable.multiplier), 29)
        let view = FlashTextView(string: "from fastapi\nfrom sqlalchemy.exc", font: font, textColor: .labelColor,
                                 lineHeightMultiplier: EditorLineHeightPreset.comfortable.multiplier,
                                 wrapLines: false, isEditable: true, isSelectable: true,
                                 letterSpacing: 1, useSystemCursor: false, delegate: nil)
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        view.layoutManager.useUniformLineHeight = true
        view.layoutManager.layoutLines(in: view.bounds)
        let first = try XCTUnwrap(view.layoutManager.rectForOffset(0))
        let second = try XCTUnwrap(view.layoutManager.rectForOffset(13))
        let afterFrom = try XCTUnwrap(view.layoutManager.rectForOffset(5))
        XCTAssertEqual(second.minY - first.minY, 29, accuracy: 0.1)
        XCTAssertEqual(afterFrom.minX - first.minX, 54, accuracy: 0.1)
    }

    func testUniformLineHeightEliminatesCJKHeightJitter() {
        let font = NSFont(name: "Menlo-Regular", size: 14)
            ?? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let sample = """
        func renderFrame() -> Bool {
            // 中英文混排注释：确保行高与纯英文完全一致
            return true
        }
        """
        let textView = FlashTextView(
            string: sample,
            font: font,
            textColor: .labelColor,
            lineHeightMultiplier: EditorLineHeightPreset.comfortable.multiplier,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        textView.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        textView.layoutManager.useUniformLineHeight = true
        textView.layoutManager.layoutLines(in: NSRect(x: 0, y: 0, width: 800, height: 400))

        guard let line0 = textView.layoutManager.textLineForIndex(0),
              let line1 = textView.layoutManager.textLineForIndex(1),
              let line2 = textView.layoutManager.textLineForIndex(2),
              let metrics = textView.layoutManager.currentUniformLineMetrics() else {
            return XCTFail("Expected laid out lines and uniform line metrics")
        }

        XCTAssertEqual(line0.height, metrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(line1.height, metrics.lineHeight, accuracy: 0.001, "CJK comment line must share exact uniform height with ASCII lines")
        XCTAssertEqual(line2.height, metrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(line0.height, line0.height.rounded(), accuracy: 0.001, "Line height should be integer pixel aligned")

        let frag0 = line0.data.lineFragments.first?.data
        let frag1 = line1.data.lineFragments.first?.data
        XCTAssertEqual(frag0?.fixedBaselineOffset, metrics.baselineOffset)
        XCTAssertEqual(frag1?.fixedBaselineOffset, metrics.baselineOffset)
    }

    func testChangingLineHeightMultiplierInvalidatesCachedEstimate() {
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let textView = FlashTextView(
            string: "let a = 1\nlet b = 2\n",
            font: font,
            textColor: .labelColor,
            lineHeightMultiplier: EditorLineHeightPreset.standard.multiplier,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: false,
            delegate: nil
        )
        textView.layoutManager.useUniformLineHeight = true
        let standardHeight = textView.layoutManager.estimateLineHeight()

        textView.lineHeight = EditorLineHeightPreset.relaxed.multiplier
        let relaxedHeight = textView.layoutManager.estimateLineHeight()

        XCTAssertGreaterThan(relaxedHeight, standardHeight)
        XCTAssertEqual(relaxedHeight, (14.0 * EditorLineHeightPreset.relaxed.multiplier).rounded(), accuracy: 0.001)
    }

    func testZedLineHeightPresetsAndLegacyMigration() {
        XCTAssertEqual(ThemeManager.defaultLineHeight, 1.618, accuracy: 0.0001)
        XCTAssertEqual(EditorLineHeightPreset.matching(multiplier: 1.618), .comfortable)
        XCTAssertEqual(EditorLineHeightPreset.matching(multiplier: 1.35), .standard)
        XCTAssertEqual(EditorLineHeightPreset.matching(multiplier: 1.80), .relaxed)
        XCTAssertNil(EditorLineHeightPreset.matching(multiplier: 1.50))

        XCTAssertEqual(ThemeManager.migrateLegacyLineHeight(1.38), ThemeManager.defaultLineHeight, accuracy: 0.001)
        XCTAssertEqual(ThemeManager.migrateLegacyLineHeight(1.48), 1.75, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(ThemeManager.migrateLegacyLineHeight(0.8), ThemeManager.minLineHeightMultiplier)
        XCTAssertLessThanOrEqual(ThemeManager.migrateLegacyLineHeight(3.0), ThemeManager.maxLineHeightMultiplier)
    }

    func testThemeManagerComputedLineHeightMatchesLayoutManager() {
        let manager = ThemeManager.shared
        let prevSize = manager.editorFontSize
        let prevLineHeight = manager.lineHeightMultiplier
        let prevWeight = manager.editorFontWeight
        let prevLigatures = manager.enableFontLigatures
        defer {
            manager.editorFontSize = prevSize
            manager.lineHeightMultiplier = prevLineHeight
            manager.editorFontWeight = prevWeight
            manager.enableFontLigatures = prevLigatures
        }

        manager.editorFontSize = 15
        manager.lineHeightMultiplier = EditorLineHeightPreset.comfortable.multiplier
        manager.editorFontWeight = .regular
        manager.enableFontLigatures = true

        let suiteName = "EditorTypographyTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let workspace = WorkspaceState(initialURL: nil, userDefaults: defaults, restoreLastProjectIfNil: false)
        let container = HighPerformanceEditorContainerView(workspace: workspace)
        defer { container.teardown() }

        XCTAssertTrue(container.textView.layoutManager.useUniformLineHeight)
        XCTAssertEqual(container.textView.selectionManager.cursorWidth, 2.0, accuracy: 0.001)
        XCTAssertTrue(container.textView.selectionManager.fullWidthSelectedLineHighlight)
        XCTAssertNil(container.textView.selectionManager.selectedLineBorderColor)

        let layoutHeight = container.textView.layoutManager.estimateLineHeight()
        let managerHeight = manager.computedLineHeight()
        XCTAssertEqual(layoutHeight, managerHeight, accuracy: 0.001)
    }
}
