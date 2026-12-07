import Foundation
import XCTest
@testable import ClipboardHistoryPlugin

@MainActor
final class ClipboardRichTextPreviewCacheTests: XCTestCase {
    func testSwitchingReusesRecentPreviewsWithinCapacityAndRetriesFailures() async {
        let first = item("First"), second = item("Second"), third = item("Third")
        var reads: [UUID: Int] = [:]
        let cache = ClipboardRichTextPreviewCache(maximumCount: 2) { item in
            reads[item.id, default: 0] += 1
            if item.id == third.id, reads[item.id] == 1 {
                return .fallback(item.text, isTruncated: false)
            }
            return .plainText(item.text, isSimplified: true)
        }

        _ = await cache.preview(for: first)
        _ = await cache.preview(for: second)
        _ = await cache.preview(for: first)
        XCTAssertEqual(reads[first.id], 1)

        _ = await cache.preview(for: third)
        XCTAssertNil(cache.cachedPreview(for: third))
        _ = await cache.preview(for: third)
        XCTAssertEqual(reads[third.id], 2)
        XCTAssertNil(cache.cachedPreview(for: second))
        XCTAssertNotNil(cache.cachedPreview(for: first))

        let edited = item("Edited", id: first.id)
        XCTAssertNil(cache.cachedPreview(for: edited))
        _ = await cache.preview(for: edited)
        XCTAssertNil(cache.cachedPreview(for: first))
        XCTAssertNotNil(cache.cachedPreview(for: edited))
        cache.retain { $0.itemID != edited.id }
        XCTAssertNil(cache.cachedPreview(for: edited))
    }

    func testInvalidatedInFlightPreviewCannotReturnOrRetainDeletedContent() async {
        let selected = item("Removed during preview")
        let started = expectation(description: "Preview started")
        var completion: CheckedContinuation<ClipboardRichTextPreviewResult, Never>?
        let cache = ClipboardRichTextPreviewCache { _ in
            await withCheckedContinuation {
                completion = $0
                started.fulfill()
            }
        }
        let request = Task { await cache.preview(for: selected) }
        await fulfillment(of: [started], timeout: 5)
        cache.retain { _ in false }
        completion?.resume(returning: .plainText(selected.text, isSimplified: true))
        let result = await request.value
        guard case .unavailable = result else {
            return XCTFail("An invalidated preview must not be presented")
        }
        XCTAssertNil(cache.cachedPreview(for: selected))
    }

    func testOversizedRichTextPreviewUsesMetadataWithoutReadingOriginalPayload() async {
        let payload = ClipboardHistoryPayload(pasteboardItems: [.init(representations: [
            .init(typeIdentifier: ClipboardRepresentationType.html,
                  data: Data(repeating: 32, count: ClipboardRichTextInterpretation.maximumFormattedByteCount + 1)),
            .init(typeIdentifier: ClipboardRepresentationType.plainText,
                  data: Data("Saved text summary".utf8)),
        ])])
        let selected = ClipboardHistoryItem(id: UUID(), payload: payload, capturedAt: .now,
            sourceApplication: nil, isPinned: false, lastUsedAt: nil)
        selected.configurePayloadLoader({
            XCTFail("A simplified preview must not read the original rich-text payload")
            throw CocoaError(.fileReadNoSuchFile)
        }, discardCachedPayload: true)

        let result = await ClipboardRichTextPreviewCache().preview(for: selected)
        guard case let .plainText(text, isSimplified) = result else {
            return XCTFail("Expected the saved text summary")
        }
        XCTAssertEqual(text, "Saved text summary")
        XCTAssertTrue(isSimplified)
    }

    func testHTMLPreviewHelperRetainsLinksAndFallsBackForOversizedFormattedOutput() async throws {
        let helperURL = try XCTUnwrap(ClipboardPasteboardReaderProcessTests.helperURL)
        let reader = ClipboardPasteboardReaderProcess.htmlPreviewReader { helperURL }
        defer { reader.stopImmediately() }
        let cache = ClipboardRichTextPreviewCache(htmlReader: reader)
        let link = "https://example.com/"
        let linkedHTML = htmlItem("<a href=\"\(link)\">Linked title</a>", fallback: "Plain alternative")
        guard case let .formatted(document) = await cache.preview(for: linkedHTML) else {
            return XCTFail("Expected the rendered HTML preview")
        }
        let rendered = document.text(for: .light)
        XCTAssertEqual(String(rendered.characters).trimmingCharacters(in: .whitespacesAndNewlines), "Linked title")
        XCTAssertTrue(rendered.runs.contains { $0.link?.absoluteString == link })

        let cell = "<td>A</td>"
        let styledRow = "<tr>" + String(repeating: cell, count: 8) + "</tr>"
        let firstRow = "<tr><td><a href=\"\(link)\">Alpha</a></td>"
            + String(repeating: cell, count: 7) + "</tr>"
        let style = "<style>table { border-collapse:collapse } td { padding:3px; border:1px solid black; color:red; }</style>"
        let styledTable = htmlItem(
            "\(style)<table>\(firstRow)\(String(repeating: styledRow, count: 499))</table>", fallback: "Table alternative"
        )
        guard case let .formatted(tableDocument) = await cache.preview(for: styledTable) else {
            return XCTFail("AppKit table layout metadata must not displace a supported formatted preview")
        }
        XCTAssertTrue(tableDocument.light.runs.contains { $0.link?.absoluteString == link })
        XCTAssertTrue(String(tableDocument.light.characters).contains("Alpha"))

        let rows = String(repeating: "<tr><td>Ordinary text</td><td>Another entry</td></tr>", count: 2_200)
        let alternate = ClipboardStoredRepresentation(
            typeIdentifier: ClipboardRepresentationType.rtf,
            data: Data(("{\\rtf1 " + String(repeating: "Large alternate", count: 10_000) + "}").utf8)
        )
        let table = htmlItem("<table>\(rows)</table>", fallback: "Table alternative", alternate: alternate)
        guard case let .plainText(text, isSimplified: true) = await cache.preview(for: table) else {
            return XCTFail("Expected the simplified table preview")
        }
        XCTAssertEqual(text, "Table alternative")
        let launchCount = await reader.launchCountForTesting
        XCTAssertEqual(launchCount, 1)
    }

    func testPreviewSwatchIsSuppressedWhenSimplifiedTextShowsADifferentHex() async throws {
        let actualColor = try XCTUnwrap(ClipboardColorValue(hex: "#FF6600"))
        let rtf = "{\\rtf1 #FF6600" + String(repeating: "\\par ", count: 12_001) + "}"
        let payload = ClipboardHistoryPayload(pasteboardItems: [.init(representations: [
            .init(typeIdentifier: ClipboardRepresentationType.rtf, data: Data(rtf.utf8)),
            .init(typeIdentifier: ClipboardRepresentationType.plainText, data: Data("#1499C3".utf8)),
        ])])
        let selected = ClipboardHistoryItem(
            id: UUID(), payload: payload, capturedAt: .now, sourceApplication: nil, isPinned: false,
            lastUsedAt: nil, richTextColorLiteral: "#FF6600", richTextColorVerificationState: .verified
        )
        let result = await ClipboardRichTextPreviewCache().preview(for: selected)
        guard case let .plainText(text, isSimplified: true) = result else {
            return XCTFail("Expected the plain-text alternative")
        }
        XCTAssertEqual(text, "#1499C3")
        XCTAssertFalse(result.showsSwatch(actualColor))
    }

    func testFormattedHTMLPreviewSurvivesPublishingItsOwnColor() async throws {
        let helperURL = try XCTUnwrap(ClipboardPasteboardReaderProcessTests.helperURL)
        let reader = ClipboardPasteboardReaderProcess.htmlPreviewReader { helperURL }
        defer { reader.stopImmediately() }
        let pending = ClipboardHistoryItem(id: UUID(), payload: .init(pasteboardItems: [.init(representations: [
            .init(typeIdentifier: ClipboardRepresentationType.html, data: Data("<b>#123ABC</b>".utf8)),
        ])]), capturedAt: .now, sourceApplication: nil, isPinned: false, lastUsedAt: nil,
            richTextColorVerificationState: .pending)
        var metadata: ClipboardHistoryItem?
        let cache = ClipboardRichTextPreviewCache(htmlReader: reader, publishColorMetadata: { metadata = $0 })

        let preview = await cache.preview(for: pending)
        let verified = try XCTUnwrap(metadata)
        let color = try XCTUnwrap(ClipboardColorValue.literal(for: verified))
        XCTAssertTrue(preview.showsSwatch(color))
        XCTAssertEqual(verified.previewFallbackText, "#123ABC")
        guard case let .formatted(document)? = cache.cachedPreview(for: verified) else {
            return XCTFail("The formatted preview should still be cached for the same payload")
        }
        XCTAssertTrue(ClipboardRichTextPreviewKey(verified).canReuse(.formatted(document), from: .init(pending)))
    }

    private func htmlItem(
        _ html: String, fallback: String, alternate: ClipboardStoredRepresentation? = nil
    ) -> ClipboardHistoryItem {
        var formats = [
            ClipboardStoredRepresentation(typeIdentifier: ClipboardRepresentationType.html, data: Data(html.utf8)),
            ClipboardStoredRepresentation(typeIdentifier: ClipboardRepresentationType.plainText, data: Data(fallback.utf8)),
        ]
        if let alternate { formats.append(alternate) }
        return ClipboardHistoryItem(
            id: UUID(), payload: .init(pasteboardItems: [.init(representations: formats)]),
            capturedAt: .now, sourceApplication: nil, isPinned: false, lastUsedAt: nil
        )
    }

    private func item(_ text: String, id: UUID = UUID()) -> ClipboardHistoryItem {
        ClipboardHistoryItem(id: id, text: text, capturedAt: .now,
            sourceApplication: nil, isPinned: false, lastUsedAt: nil)
    }
}
