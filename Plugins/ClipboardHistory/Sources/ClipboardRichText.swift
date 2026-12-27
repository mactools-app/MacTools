import AppKit
import Foundation

enum ClipboardRichText {
    static func attributedString(for payload: ClipboardHistoryPayload) -> NSAttributedString? {
        attributedString(for: payload.representations)
    }

    static func attributedString(
        for representations: some Sequence<ClipboardStoredRepresentation>
    ) -> NSAttributedString? {
        for representation in representations {
            if let attributedString = attributedString(for: representation) {
                return attributedString
            }
        }
        return nil
    }

    /// Decodes RTF and RTFD representations only. HTML returns `nil` here and must be
    /// converted out-of-process through `PasteboardReaderHelper`.
    static func attributedString(
        for representation: ClipboardStoredRepresentation
    ) -> NSAttributedString? {
        let documentType: NSAttributedString.DocumentType
        switch representation.typeIdentifier {
        case ClipboardRepresentationType.rtfd:
            documentType = .rtfd
        case ClipboardRepresentationType.rtf:
            documentType = .rtf
        case ClipboardRepresentationType.html:
            return nil
        default:
            return nil
        }
        return try? NSAttributedString(
            data: representation.data,
            options: [.documentType: documentType],
            documentAttributes: nil
        )
    }
}

enum ClipboardRichTextColorVerification: Sendable, Equatable {
    case unchecked
    case retryableFailure
    case checked(String?, htmlHelperResponded: Bool = false)
}

enum ClipboardRichTextColorDetection {
    static func validatedLiteral(_ text: String?) -> String? {
        guard let literal = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              ClipboardColorValue(hex: literal) != nil else { return nil }
        return literal
    }

    static func needsImport(_ payload: ClipboardHistoryPayload) -> Bool {
        payload.pasteboardItems.count == 1
            && payload.kind == .richText
            && ClipboardRichTextInterpretation.allowsFormattedImport(payload)
    }

    static func verify(
        _ payload: ClipboardHistoryPayload,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> ClipboardRichTextColorVerification {
        guard needsImport(payload) else { return .checked(nil) }
        let resolution = await ClipboardRichTextInterpretation.resolve(payload, for: .color, htmlReader: htmlReader)
        switch resolution.outcome {
        case let .imported(literal, _, _): return .checked(literal, htmlHelperResponded: resolution.htmlHelperResponded)
        case .noDocument: return .checked(nil, htmlHelperResponded: resolution.htmlHelperResponded)
        case .retryableFailure: return .retryableFailure
        case .unavailable: return .unchecked
        }
    }
}

/// Selects the authoritative rich representation for color verification and previews.
enum ClipboardRichTextInterpretation {
    static let maximumFormattedByteCount = 128 * 1_024

    enum Purpose {
        case color
        case plainText
        case preview(fallbackText: String)

        var previewFallbackText: String? {
            if case let .preview(fallbackText) = self { return fallbackText }
            return nil
        }

        var requestKind: ClipboardPasteboardReaderRequest.Kind {
            switch self {
            case .color: .verifyHTMLColor
            case .plainText: .extractHTMLPlainText
            case .preview: .renderHTMLPreview
            }
        }
    }

    enum Outcome {
        case imported(colorLiteral: String?, preview: ClipboardRichTextPreviewResult?, plainText: String? = nil)
        case noDocument(exceedsLimit: Bool)
        case retryableFailure
        case unavailable
    }

    struct Resolution {
        let outcome: Outcome
        let htmlHelperResponded: Bool
    }

    static func resolve(
        _ payload: ClipboardHistoryPayload,
        for purpose: Purpose,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> Resolution {
        let representations = richRepresentations(in: payload)
        let bounded = boundedPrefix(of: representations)
        let fallback = purpose.previewFallbackText
        var htmlHelperResponded = false
        for representation in bounded {
            guard !Task.isCancelled else { return .init(outcome: .unavailable, htmlHelperResponded: false) }
            if representation.typeIdentifier == ClipboardRepresentationType.html {
                guard let htmlReader else { return .init(outcome: .unavailable, htmlHelperResponded: false) }
                let response: ClipboardPasteboardReaderResponse
                do {
                    response = try await htmlReader.read(.init(
                        kind: purpose.requestKind,
                        pasteboardName: "",
                        maximumByteCount: purpose.requestKind == .renderHTMLPreview
                            ? ClipboardPasteboardReaderWire.maximumHTMLPreviewByteCount
                            : (purpose.requestKind == .extractHTMLPlainText ? representation.data.count : 0),
                        expectedChangeCount: 0, html: representation.data
                    ))
                } catch is CancellationError {
                    return .init(outcome: .unavailable, htmlHelperResponded: false)
                } catch {
                    return .init(outcome: .retryableFailure, htmlHelperResponded: false)
                }
                htmlHelperResponded = true
                if response.status == .empty { continue }
                if case .plainText = purpose {
                    return .init(
                        outcome: response.status == .payload
                            ? .imported(colorLiteral: nil, preview: nil, plainText: response.formattedText)
                            : .unavailable,
                        htmlHelperResponded: true
                    )
                }
                return .init(outcome: interpretHTMLResponse(response, fallbackText: fallback), htmlHelperResponded: true)
            }
            if let imported = ClipboardRichText.attributedString(for: representation) {
                return .init(outcome: .imported(
                    colorLiteral: ClipboardRichTextColorDetection.validatedLiteral(imported.string),
                    preview: fallback.map { ClipboardRichTextPreviewPolicy.formatPreview(imported, fallbackText: $0) },
                    plainText: imported.string
                ), htmlHelperResponded: htmlHelperResponded)
            }
        }
        return .init(outcome: .noDocument(exceedsLimit: bounded.count < representations.count),
                     htmlHelperResponded: htmlHelperResponded)
    }

    private static func interpretHTMLResponse(
        _ response: ClipboardPasteboardReaderResponse, fallbackText: String?
    ) -> Outcome {
        let color = ClipboardRichTextColorDetection.validatedLiteral(response.colorCandidate)
        if let fallbackText, response.status == .oversized, let visibleText = response.formattedText {
            return .imported(colorLiteral: color, preview: ClipboardRichTextPreviewPolicy.simplifiedPreview(
                for: fallbackText.isEmpty ? visibleText : fallbackText
            ))
        }
        guard response.status == .payload else { return .unavailable }
        guard let fallbackText else { return .imported(colorLiteral: color, preview: nil) }
        // Only the helper imports HTML. The host decodes its bounded native preview on the worker.
        guard let rendered = response.items.first?.representations.first,
              rendered.typeIdentifier == ClipboardRepresentationType.rtfd,
              rendered.data.count <= ClipboardPasteboardReaderWire.maximumHTMLPreviewByteCount,
              let document = ClipboardRichText.attributedString(for: .init(
                typeIdentifier: rendered.typeIdentifier, data: rendered.data
              )) else { return .unavailable }
        return .imported(colorLiteral: color, preview: ClipboardRichTextPreviewPolicy.formatPreview(
            document, fallbackText: fallbackText
        ))
    }

    static func allowsFormattedImport(_ payload: ClipboardHistoryPayload) -> Bool {
        guard let first = payload.representations.first(where: { isRichRepresentation($0.typeIdentifier) }) else {
            return false
        }
        return first.data.count <= maximumFormattedByteCount
    }

    static func richRepresentations(in payload: ClipboardHistoryPayload) -> [ClipboardStoredRepresentation] {
        payload.representations.filter { isRichRepresentation($0.typeIdentifier) }
    }

    static func boundedPrefix(of representations: [ClipboardStoredRepresentation]) -> ArraySlice<ClipboardStoredRepresentation> {
        // Earlier formats are authoritative. Never bypass an oversized format to
        // interpret a later alternate that may contain different text.
        representations.prefix { $0.data.count <= maximumFormattedByteCount }
    }

    static func isRichRepresentation(_ typeIdentifier: String) -> Bool {
        [
            ClipboardRepresentationType.rtfd,
            ClipboardRepresentationType.rtf,
            ClipboardRepresentationType.html,
        ].contains(typeIdentifier)
    }

    private static func allowsPlainTextRichImport(_ representations: [ClipboardStoredRepresentation]) -> Bool {
        // Existing plain-text actions use the producer's plain fallback if any rich flavor is large.
        !representations.isEmpty && representations.allSatisfy { $0.data.count <= maximumFormattedByteCount }
    }

    static func allowsPlainTextRichImport(_ payload: ClipboardHistoryPayload) -> Bool {
        allowsPlainTextRichImport(richRepresentations(in: payload))
    }

    static func visibleTextForPlainTextConversion(_ payload: ClipboardHistoryPayload) -> String? {
        let representations = richRepresentations(in: payload)
        guard allowsPlainTextRichImport(representations) else { return nil }
        return ClipboardRichText.attributedString(for: representations)?.string
    }

    static func visibleTextForPlainTextConversion(
        _ payload: ClipboardHistoryPayload,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> String? {
        guard allowsPlainTextRichImport(richRepresentations(in: payload)) else { return nil }
        let resolution = await resolve(payload, for: .plainText, htmlReader: htmlReader)
        guard case let .imported(_, _, plainText) = resolution.outcome else { return nil }
        return plainText
    }
}

enum ClipboardRichTextPreviewResult: Sendable {
    case formatted(ClipboardRichTextPreviewDocument)
    case plainText(String, isSimplified: Bool)
    case unavailable
    case fallback(String, isTruncated: Bool)

    func showsSwatch(_ color: ClipboardColorValue) -> Bool {
        switch self {
        case let .formatted(document): ClipboardColorValue(hex: String(document.light.characters)) == color
        case let .plainText(text, _), let .fallback(text, _): ClipboardColorValue(hex: text) == color
        case .unavailable: false
        }
    }
}

enum ClipboardRichTextPreviewLoader {
    struct LoadResult: Sendable {
        let preview: ClipboardRichTextPreviewResult
        var colorMetadata: ClipboardHistoryItem? = nil
    }

    static func load(
        for item: ClipboardHistoryItem,
        fallbackText: String,
        htmlReader: ClipboardPasteboardReaderProcess? = nil
    ) async -> ClipboardRichTextPreviewResult {
        await loadWithMetadata(for: item, fallbackText: fallbackText, htmlReader: htmlReader).preview
    }

    static func loadWithMetadata(
        for item: ClipboardHistoryItem,
        fallbackText: String,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> LoadResult {
        guard !Task.isCancelled else { return .init(preview: .unavailable) }
        if item.kind == .richText, !item.mayHaveImportableRichText {
            return .init(preview: ClipboardRichTextPreviewPolicy.simplifiedPreview(for: fallbackText))
        }
        let worker = Task.detached(priority: .userInitiated) { () -> LoadResult in
            defer { item.discardCachedPayloadIfReloadable() }
            guard !Task.isCancelled else { return .init(preview: .unavailable) }
            let payload: ClipboardHistoryPayload
            do { payload = try item.loadPayload() }
            catch {
                guard !Task.isCancelled, !fallbackText.isEmpty else { return .init(preview: .unavailable) }
                let bounded = ClipboardRichTextPreviewPolicy.boundedPlainText(fallbackText)
                return .init(preview: .fallback(bounded.text, isTruncated: item.isSearchTextTruncated || bounded.wasTruncated))
            }
            let resolution = await ClipboardRichTextInterpretation.resolve(
                payload, for: .preview(fallbackText: fallbackText), htmlReader: htmlReader
            )
            guard !Task.isCancelled else { return .init(preview: .unavailable) }
            switch resolution.outcome {
            case let .imported(color, preview, _):
                guard let preview else { return .init(preview: .unavailable) }
                guard !item.hasCheckedRichTextColor,
                      color != nil || item.needsRichTextColorVerification,
                      ClipboardRichTextColorDetection.needsImport(payload) else {
                    return .init(preview: preview)
                }
                var metadata = item
                if metadata.needsRichTextSearchSummaryRecovery {
                    metadata.repairRichTextSearchSummary(payload.searchableText)
                }
                metadata.setRichTextColor(color, allowsRichTextImport: true)
                return .init(preview: preview, colorMetadata: metadata)
            case let .noDocument(exceedsLimit):
                return .init(preview: ClipboardRichTextPreviewPolicy.missingImport(fallbackText: fallbackText, exceedsLimit: exceedsLimit))
            case .retryableFailure, .unavailable:
                return .init(preview: ClipboardRichTextPreviewPolicy.missingImport(fallbackText: fallbackText, exceedsLimit: false))
            }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

enum ClipboardRichTextPreviewPolicy {
    static let maximumFormattedCharacterCount = ClipboardPasteboardReaderWire.maximumHTMLPreviewCharacterCount

    static func missingImport(fallbackText: String, exceedsLimit: Bool) -> ClipboardRichTextPreviewResult {
        if exceedsLimit { return simplifiedPreview(for: fallbackText) }
        guard !fallbackText.isEmpty else { return .unavailable }
        let bounded = boundedPlainText(fallbackText)
        return .fallback(bounded.text, isTruncated: bounded.wasTruncated)
    }

    static func formatPreview(_ imported: NSAttributedString, fallbackText: String) -> ClipboardRichTextPreviewResult {
        guard imported.length <= maximumFormattedCharacterCount,
              let formatted = try? AttributedString(imported, including: \.appKit) else {
            return simplifiedPreview(for: fallbackText.isEmpty ? imported.string : fallbackText)
        }
        return .formatted(ClipboardRichTextPreviewDocument(formatted))
    }

    static func boundedPlainText(_ text: String) -> (text: String, wasTruncated: Bool) {
        let candidate = text.prefix(maximumFormattedCharacterCount + 1)
        guard candidate.count > maximumFormattedCharacterCount else { return (text, false) }
        return (String(candidate.prefix(maximumFormattedCharacterCount)) + "\u{2026}", true)
    }

    static func simplifiedPreview(for text: String) -> ClipboardRichTextPreviewResult {
        guard !text.isEmpty else { return .unavailable }
        let bounded = boundedPlainText(text)
        return .plainText(bounded.text, isSimplified: true)
    }
}

enum ClipboardPlainTextConversion {
    /// Returns complete visible text from a safe rich representation when possible. Native plain
    /// text remains the fallback for plain-only, oversized, or unreadable rich clipboard content.
    static func visibleText(for payload: ClipboardHistoryPayload) -> String? {
        if let richText = ClipboardRichTextInterpretation.visibleTextForPlainTextConversion(payload),
           let text = nonempty(richText) {
            return text
        }
        return nonempty(payload.plainText ?? "")
    }

    static func visibleText(
        for payload: ClipboardHistoryPayload,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> String? {
        if let richText = await ClipboardRichTextInterpretation.visibleTextForPlainTextConversion(
            payload, htmlReader: htmlReader
        ), let text = nonempty(richText) {
            return text
        }
        return nonempty(payload.plainText ?? "")
    }

    static func isAvailable(for item: ClipboardHistoryItem) -> Bool {
        switch item.kind {
        case .richText:
            !item.text.isEmpty
                || item.allowsPlainTextRichImport == true
        case .image:
            !(item.imageSearchText ?? "").isEmpty
        case .files:
            !item.fileURLs.isEmpty
        case .link:
            !item.linkURLs.isEmpty || !item.text.isEmpty
        case .plainText, .pdf, .color, .media:
            !item.text.isEmpty
        }
    }

    static func text(for item: ClipboardHistoryItem) -> String? {
        let candidate: String
        switch item.kind {
        case .richText:
            let payload = try? item.loadPayload()
            candidate = payload.flatMap(visibleText(for:)) ?? item.text
        case .image:
            candidate = item.imageSearchText ?? ""
        case .files:
            let fileURLs = (try? item.loadPayload())?.fileURLs ?? item.fileURLs
            candidate = fileURLs.map(\.path).joined(separator: "\n")
        case .link:
            let payload = try? item.loadPayload()
            candidate = payload?.plainText
                ?? payload?.linkURLs.first?.absoluteString
                ?? item.linkURLs.first?.absoluteString
                ?? item.text
        case .plainText, .pdf, .color, .media:
            let payload = try? item.loadPayload()
            candidate = payload?.plainText ?? item.text
        }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : candidate
    }

    /// Produces text only after the item's complete payload has been loaded successfully.
    /// Multi-item operations use this path so a corrupt or unavailable payload cannot be
    /// silently replaced with the bounded metadata kept for search and list presentation.
    static func completeText(for item: ClipboardHistoryItem) throws -> String? {
        if item.kind == .image {
            return nonempty(item.imageSearchText ?? "")
        }

        return completeText(for: item, payload: try item.loadPayload())
    }

    static func completeText(for item: ClipboardHistoryItem, payload: ClipboardHistoryPayload) -> String? {
        let candidate: String
        switch item.kind {
        case .richText:
            candidate = visibleText(for: payload) ?? ""
        case .files:
            candidate = payload.fileURLs.map(\.path).joined(separator: "\n")
        case .link:
            candidate = payload.plainText
                ?? payload.linkURLs.first?.absoluteString
                ?? ""
        case .plainText, .pdf, .color, .media:
            candidate = payload.plainText ?? ""
        case .image:
            candidate = item.imageSearchText ?? ""
        }
        return nonempty(candidate)
    }

    static func text(
        for item: ClipboardHistoryItem,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> String? {
        if item.kind == .richText {
            if let payload = try? await item.loadPayloadAsync() {
                return await completeText(for: item, payload: payload, htmlReader: htmlReader)
            }
            return nonempty(item.text)
        }
        return text(for: item)
    }

    static func completeText(
        for item: ClipboardHistoryItem,
        payload: ClipboardHistoryPayload,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> String? {
        guard item.kind == .richText else {
            return completeText(for: item, payload: payload)
        }
        return await visibleText(for: payload, htmlReader: htmlReader)
    }

    private static func nonempty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
