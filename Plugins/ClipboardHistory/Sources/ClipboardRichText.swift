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
            return ClipboardHTMLImport.attributedString(from: representation.data)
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
            && ClipboardRichTextPreviewPolicy.allowsFormattedImport(payload)
    }

    static func verify(
        _ payload: ClipboardHistoryPayload,
        htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> ClipboardRichTextColorVerification {
        guard needsImport(payload) else { return .checked(nil) }
        // The plain-text alternative may differ from the formatted selection.
        let richRepresentations = ClipboardRichTextPreviewPolicy.richRepresentations(in: payload)
        var htmlHelperResponded = false
        for representation in ClipboardRichTextPreviewPolicy.boundedPrefix(of: richRepresentations) {
            guard !Task.isCancelled else { return .unchecked }
            if representation.typeIdentifier == ClipboardRepresentationType.html {
                // AppKit needs its main thread for HTML. Use the helper's main thread.
                guard let htmlReader else { return .unchecked }
                let response: ClipboardPasteboardReaderResponse
                do {
                    response = try await htmlReader.read(.init(
                        kind: .verifyHTMLColor, pasteboardName: "", maximumByteCount: 0,
                        expectedChangeCount: 0, html: representation.data
                    ))
                } catch is CancellationError {
                    return .unchecked
                } catch {
                    return .retryableFailure
                }
                htmlHelperResponded = true
                switch response.status {
                case .payload: return .checked(validatedLiteral(response.formattedText), htmlHelperResponded: true)
                case .empty: continue
                default: return .unchecked
                }
            } else if let text = ClipboardRichText.attributedString(for: representation)?.string {
                return .checked(validatedLiteral(text), htmlHelperResponded: htmlHelperResponded)
            }
        }
        return .checked(nil, htmlHelperResponded: htmlHelperResponded)
    }
}

enum ClipboardRichTextPreviewResult: Sendable {
    case formatted(ClipboardRichTextPreviewDocument)
    case plainText(String, isSimplified: Bool)
    case unavailable
    case fallback(String, isTruncated: Bool)

    func showsSwatch(_ color: ClipboardColorValue) -> Bool {
        switch self {
        case .formatted: true
        case let .plainText(text, _), let .fallback(text, _): ClipboardColorValue(hex: text) == color
        case .unavailable: false
        }
    }
}

enum ClipboardRichTextPreviewLoader {
    static func load(
        for item: ClipboardHistoryItem,
        fallbackText: String,
        htmlReader: ClipboardPasteboardReaderProcess? = nil
    ) async -> ClipboardRichTextPreviewResult {
        guard !Task.isCancelled else { return .unavailable }
        if item.kind == .richText, !item.mayHaveImportableRichText {
            return ClipboardRichTextPreviewPolicy.simplifiedPreview(for: fallbackText)
        }
        let worker = Task.detached(priority: .userInitiated) {
            defer { item.discardCachedPayloadIfReloadable() }
            guard !Task.isCancelled else { return ClipboardRichTextPreviewResult.unavailable }
            let payload: ClipboardHistoryPayload
            do { payload = try item.loadPayload() }
            catch {
                guard !Task.isCancelled, !fallbackText.isEmpty else { return .unavailable }
                let bounded = ClipboardRichTextPreviewPolicy.boundedPlainText(fallbackText)
                return .fallback(bounded.text, isTruncated: item.isSearchTextTruncated || bounded.wasTruncated)
            }
            guard !Task.isCancelled else { return .unavailable }
            let imported = await ClipboardRichTextPreviewPolicy.importPreview(
                payload: payload, fallbackText: fallbackText, htmlReader: htmlReader
            )
            guard !Task.isCancelled else { return .unavailable }
            return ClipboardRichTextPreviewPolicy.prepare(imported)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

enum ClipboardRichTextPreviewPolicy {
    enum ImportResult: Sendable {
        case formatted(AttributedString)
        case ready(ClipboardRichTextPreviewResult)
    }

    /// Rich document import and SwiftUI text layout can both become expensive. Keep formatted
    /// previews intentionally smaller than the storage limit and fall back to bounded plain text.
    static let maximumFormattedByteCount = 128 * 1_024
    static let maximumFormattedCharacterCount = ClipboardPasteboardReaderWire.maximumHTMLPreviewCharacterCount

    static func prepare(_ imported: ImportResult) -> ClipboardRichTextPreviewResult {
        switch imported {
        case let .formatted(formatted): .formatted(ClipboardRichTextPreviewDocument(formatted))
        case let .ready(result): result
        }
    }

    static func importPreview(
        payload: ClipboardHistoryPayload, fallbackText: String, htmlReader: ClipboardPasteboardReaderProcess?
    ) async -> ImportResult {
        let representations = richRepresentations(in: payload)
        guard !representations.isEmpty else { return .ready(.unavailable) }
        let bounded = boundedPrefix(of: representations)
        for representation in bounded {
            guard !Task.isCancelled else { return .ready(.unavailable) }
            if representation.typeIdentifier == ClipboardRepresentationType.html {
                // Only the helper enters AppKit's main-thread HTML importer. The host
                // decodes a bounded native rich-text document on this worker.
                let maximumByteCount = ClipboardPasteboardReaderWire.maximumHTMLPreviewByteCount
                guard let htmlReader, let response = try? await htmlReader.read(.init(
                    kind: .renderHTMLPreview, pasteboardName: "", maximumByteCount: maximumByteCount,
                    expectedChangeCount: 0, html: representation.data
                )) else { return missingImport(fallbackText: fallbackText, exceedsLimit: false) }
                switch response.status {
                case .empty:
                    continue
                case .oversized:
                    return .ready(simplifiedPreview(for: fallbackText.isEmpty ? response.formattedText ?? "" : fallbackText))
                case .payload:
                    guard let rendered = response.items.first?.representations.first,
                          rendered.typeIdentifier == ClipboardRepresentationType.rtfd,
                          rendered.data.count <= maximumByteCount,
                          let imported = ClipboardRichText.attributedString(for: .init(
                            typeIdentifier: rendered.typeIdentifier, data: rendered.data
                          )) else { return missingImport(fallbackText: fallbackText, exceedsLimit: false) }
                    return formatPreview(imported, fallbackText: fallbackText)
                default:
                    return missingImport(fallbackText: fallbackText, exceedsLimit: false)
                }
            } else if let imported = ClipboardRichText.attributedString(for: representation) {
                return formatPreview(imported, fallbackText: fallbackText)
            }
        }
        return missingImport(fallbackText: fallbackText, exceedsLimit: bounded.count < representations.count)
    }

    private static func missingImport(fallbackText: String, exceedsLimit: Bool) -> ImportResult {
        if exceedsLimit { return .ready(simplifiedPreview(for: fallbackText)) }
        guard !fallbackText.isEmpty else { return .ready(.unavailable) }
        let bounded = boundedPlainText(fallbackText)
        return .ready(.fallback(bounded.text, isTruncated: bounded.wasTruncated))
    }

    private static func formatPreview(_ imported: NSAttributedString, fallbackText: String) -> ImportResult {
        guard imported.length <= maximumFormattedCharacterCount,
              let formatted = try? AttributedString(imported, including: \.appKit) else {
            return .ready(simplifiedPreview(for: fallbackText.isEmpty ? imported.string : fallbackText))
        }
        return .formatted(formatted)
    }

    static func boundedPlainText(_ text: String) -> (text: String, wasTruncated: Bool) {
        let candidate = text.prefix(maximumFormattedCharacterCount + 1)
        guard candidate.count > maximumFormattedCharacterCount else { return (text, false) }
        return (String(candidate.prefix(maximumFormattedCharacterCount)) + "\u{2026}", true)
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
        let richRepresentations = ClipboardRichTextPreviewPolicy.richRepresentations(in: payload)
        let bounded = ClipboardRichTextPreviewPolicy.boundedPrefix(of: richRepresentations)
        if let richText = ClipboardRichText.attributedString(for: bounded)?.string,
           let text = nonempty(richText) {
            return text
        }
        return nonempty(payload.plainText ?? "")
    }

    static func isAvailable(for item: ClipboardHistoryItem) -> Bool {
        switch item.kind {
        case .richText:
            !item.text.isEmpty
                || item.mayHaveImportableRichText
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

        let payload = try item.loadPayload()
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
            candidate = ""
        }
        return nonempty(candidate)
    }

    private static func nonempty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
