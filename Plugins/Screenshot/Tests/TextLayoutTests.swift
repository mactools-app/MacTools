import CoreGraphics
import XCTest
@testable import ScreenshotPlugin

final class TextLayoutTests: XCTestCase {
    func testRestoresTableColumnsParagraphGapsAndIndentation() {
        let lines = TextLayout.lines(from: [
            fragment("indented", x: 0.14, width: 0.16, y: 0.58),
            fragment("Age", x: 0.30, width: 0.06, y: 0.90),
            fragment("30", x: 0.30, width: 0.04, y: 0.82),
            fragment("Name", x: 0.10, width: 0.08, y: 0.90),
            fragment("Bob", x: 0.10, width: 0.06, y: 0.82),
            fragment("Amy", x: 0.10, width: 0.06, y: 0.74),
            fragment("28", x: 0.30, width: 0.04, y: 0.74),
        ])
        XCTAssertEqual(lines, ["Name      Age", "Bob       30", "Amy       28", "", "  indented"])
        XCTAssertEqual(TextLayout.lines(from: [fragment("solo", x: 0.6, width: 0.08, y: 0.3)]), ["solo"])
    }

    func testKeepsAlignedTableRowsTogetherButSplitsOffsetSideBySidePanels() {
        let rows = [0.90, 0.82, 0.74, 0.66, 0.58]
        let table = rows.enumerated().flatMap { i, y in
            [fragment("row\(i)", x: 0.05, width: 0.20, y: y), fragment("val\(i)", x: 0.60, width: 0.20, y: y)]
        }
        let asTable = TextLayout.lines(from: table)
        XCTAssertEqual(asTable.count, 5, "A table must not be read column by column")
        XCTAssertTrue(asTable[0].hasPrefix("row0") && asTable[0].hasSuffix("val0"))

        let panels = rows.enumerated().flatMap { i, y in
            [fragment("Left row \(i)", x: 0.05, width: 0.30, y: y),
             fragment("Right col \(i)", x: 0.55, width: 0.30, y: y - 0.04)]
        }
        XCTAssertEqual(TextLayout.lines(from: panels),
                       (0...4).map { "Left row \($0)" } + [""] + (0...4).map { "Right col \($0)" })
    }

    func testIgnoresEmptyAndWhitespaceOnlyFragmentsAndNormalizesWhitespace() {
        XCTAssertEqual(TextLayout.lines(from: []), [])
        XCTAssertEqual(TextLayout.lines(from: [
            fragment("", x: 0.10, width: 0.10, y: 0.90),
            fragment("   \t\r\n ", x: 0.10, width: 0.10, y: 0.82),
        ]), [])

        let lines = TextLayout.lines(from: [
            fragment("", x: 0.02, width: 0.05, y: 0.90),
            fragment("   ", x: 0.02, width: 0.05, y: 0.82),
            fragment("  Hello  ", x: 0.10, width: 0.10, y: 0.90),
            fragment("World\nNext", x: 0.10, width: 0.20, y: 0.82),
        ])
        XCTAssertEqual(lines, ["Hello", "World Next"])
    }

    func testAlignsMixedCJKUnicodeAndEmojiColumnsByDisplayWidth() {
        let lines = TextLayout.lines(from: [
            fragment("名称", x: 0.10, width: 0.08, y: 0.90),
            fragment("状态", x: 0.30, width: 0.08, y: 0.90),
            fragment("cafe\u{0301}", x: 0.10, width: 0.08, y: 0.82),
            fragment("✅", x: 0.30, width: 0.04, y: 0.82),
            fragment("👨‍👩‍👧‍👦", x: 0.10, width: 0.04, y: 0.74),
            fragment("OK", x: 0.30, width: 0.04, y: 0.74),
            fragment("🇺🇸", x: 0.10, width: 0.04, y: 0.66),
            fragment("⚠️", x: 0.30, width: 0.04, y: 0.66),
            fragment("1️⃣", x: 0.10, width: 0.04, y: 0.58),
            fragment("👍🏽", x: 0.30, width: 0.04, y: 0.58),
        ])
        XCTAssertEqual(lines, [
            "名称      状态",
            "cafe\u{0301}      ✅",
            "👨‍👩‍👧‍👦        OK",
            "🇺🇸        ⚠️",
            "1️⃣        👍🏽",
        ])

        let zwspLines = TextLayout.lines(from: [
            fragment("\u{200B}", x: 0.10, width: 0.04, y: 0.90),
            fragment("\u{3099}", x: 0.10, width: 0.04, y: 0.82),
        ])
        XCTAssertEqual(zwspLines, ["\u{200B}", "\u{3099}"])
    }

    func testGuardsNonFiniteAndDegenerateBoxesWithoutCrashing() {
        let mixed = TextLayout.lines(from: [
            TextLayout.Fragment(text: "nan-origin", box: CGRect(x: .nan, y: 0.90, width: 0.10, height: 0.06)),
            TextLayout.Fragment(text: "nan-size", box: CGRect(x: 0.10, y: 0.90, width: .nan, height: 0.06)),
            TextLayout.Fragment(text: "inf-width", box: CGRect(x: 0.10, y: 0.90, width: .infinity, height: 0.06)),
            TextLayout.Fragment(text: "null-box", box: .null),
            TextLayout.Fragment(text: "inf-box", box: .infinite),
            TextLayout.Fragment(text: "First", box: CGRect(x: 0.20, y: 0.96, width: -0.10, height: -0.06)),
            TextLayout.Fragment(text: "Second", box: CGRect(x: 0.10, y: 0.82, width: 0.12, height: 0.06)),
        ])
        XCTAssertEqual(mixed, ["First", "Second"])

        let zeroHeight = TextLayout.lines(from: [
            TextLayout.Fragment(text: "Top", box: CGRect(x: 0.10, y: 0.90, width: 0.06, height: 0)),
            TextLayout.Fragment(text: "Bottom", box: CGRect(x: 0.10, y: 0.20, width: 0.12, height: 0)),
        ])
        XCTAssertEqual(zeroHeight, ["Top", "Bottom"])

        let zeroWidth = TextLayout.lines(from: [
            TextLayout.Fragment(text: "Left", box: CGRect(x: 0.10, y: 0.90, width: 0, height: 0)),
            TextLayout.Fragment(text: "Right", box: CGRect(x: 0.50, y: 0.90, width: 0, height: 0)),
        ])
        XCTAssertEqual(zeroWidth, ["Left Right"])

        let extremeRatios = TextLayout.lines(from: [
            TextLayout.Fragment(text: "A", box: CGRect(x: 0, y: 1e14, width: 1e-6, height: 1)),
            TextLayout.Fragment(text: "B", box: CGRect(x: 1e14, y: 1e14, width: 1e-6, height: 1)),
            TextLayout.Fragment(text: "C", box: CGRect(x: 0, y: 1e14 - 2, width: 1e-6, height: 1)),
            TextLayout.Fragment(text: "D", box: CGRect(x: 0, y: -1e20, width: 1e-6, height: 1)),
        ])
        XCTAssertEqual(extremeRatios.count, 5)
        XCTAssertEqual(extremeRatios[0], "A" + String(repeating: " ", count: 199) + "B")
        XCTAssertEqual(extremeRatios[1], "C")
        XCTAssertEqual(extremeRatios[2], "")
        XCTAssertEqual(extremeRatios[3], "")
        XCTAssertEqual(extremeRatios[4], "D")
    }

    func testPreservesWrappedParagraphGapsAndSplitsMultipleGuttersDeterministically() {
        let wrapped = TextLayout.lines(from: [
            fragment("First wrapped line", x: 0.10, width: 0.36, y: 0.90),
            fragment("continues right below", x: 0.10, width: 0.42, y: 0.82),
            fragment("Second paragraph", x: 0.10, width: 0.32, y: 0.66),
        ])
        XCTAssertEqual(wrapped, ["First wrapped line", "continues right below", "", "Second paragraph"])

        let rows = [0.90, 0.82, 0.74, 0.66]
        let threeCols = rows.enumerated().flatMap { i, y in
            [
                fragment("A\(i)", x: 0.02, width: 0.06, y: y),
                fragment("B\(i)", x: 0.18, width: 0.06, y: y - 0.03),
                fragment("C\(i)", x: 0.60, width: 0.06, y: y - 0.05),
            ]
        }
        XCTAssertEqual(
            TextLayout.lines(from: threeCols),
            (0...3).map { "A\($0)" } + [""] + (0...3).map { "B\($0)" } + [""] + (0...3).map { "C\($0)" }
        )
    }

    private func fragment(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat) -> TextLayout.Fragment {
        TextLayout.Fragment(text: text, box: CGRect(x: x, y: y, width: width, height: 0.06))
    }
}
