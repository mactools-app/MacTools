import AppKit
import ApplicationServices
import Combine
import Foundation
import MacToolsPluginKit

enum ClipboardSavedItemKind: String, Codable, CaseIterable, Sendable {
    case snippet
    case clip
}

struct ClipboardSavedItem: Identifiable, Equatable, Sendable {
    static let maximumTitleCharacterCount = 160
    static let maximumTagCount = 24
    static let maximumTagCharacterCount = 48
    static let maximumKeywordCharacterCount = 64
    static let maximumSnippetUTF8ByteCount = 5 * 1_024 * 1_024
    static let maximumKeywordExpansionCacheByteCount = 16 * 1_024 * 1_024

    let id: UUID
    private(set) var title: String
    private(set) var tags: [String]
    private(set) var keyword: String?
    let savedKind: ClipboardSavedItemKind
    let createdAt: Date
    private(set) var updatedAt: Date
    var lastUsedAt: Date? {
        didSet { cachedHistoryPresentation?.lastUsedAt = lastUsedAt }
    }
    var lastActivityAt: Date {
        max(updatedAt, lastUsedAt ?? updatedAt)
    }
    let sourceApplication: ClipboardSourceApplication?
    let contentKind: ClipboardHistoryContentKind
    let payloadByteCount: Int
    let fileURLs: [URL]
    let fileReferenceCount: Int
    let linkURLs: [URL]
    let representationTypeIdentifiers: [String]
    let payloadDigest: Data
    private(set) var templateText: String?
    private(set) var templateSearchText: String?
    private(set) var hasDynamicTemplateContent: Bool
    private(set) var clipSearchText: String?
    private(set) var imageSearchText: String?
    private(set) var searchIndex: ClipboardHistorySearchIndex
    private let payloadReference: ClipboardHistoryPayloadReference
    // Metadata is loaded off-main. Prepare classification/indexing there once instead of
    // repeating it for every filter snapshot and every candidate of every search.
    private var cachedHistoryPresentation: ClipboardHistoryItem?

    init(
        id: UUID = UUID(),
        title: String,
        tags: [String] = [],
        keyword: String? = nil,
        savedKind: ClipboardSavedItemKind,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastUsedAt: Date? = nil,
        sourceApplication: ClipboardSourceApplication? = nil,
        payload: ClipboardHistoryPayload,
        templateText: String? = nil,
        clipSearchText: String? = nil,
        imageSearchText: String? = nil
    ) {
        self.id = id
        self.title = Self.normalizedTitle(title, fallback: payload.searchableText)
        self.tags = Self.normalizedTags(tags)
        self.keyword = Self.normalizedKeyword(keyword)
        self.savedKind = savedKind
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastUsedAt = lastUsedAt
        self.sourceApplication = sourceApplication
        contentKind = payload.kind
        payloadByteCount = payload.byteCount
        fileURLs = payload.metadataFileURLs
        fileReferenceCount = payload.fileURLs.count
        linkURLs = payload.metadataLinkURLs
        representationTypeIdentifiers = payload.metadataRepresentationTypeIdentifiers
        payloadDigest = ClipboardHistoryItem.digest(payload)
        self.templateText = templateText
        templateSearchText = templateText.map {
            String($0.prefix(ClipboardHistoryItem.maximumSearchableCharacterCount))
        }
        hasDynamicTemplateContent = ClipboardSnippetTemplateEngine.containsDynamicContent(
            templateText ?? ""
        )
        let literalSearchText = clipSearchText ?? (savedKind == .clip ? payload.searchableText : nil)
        self.clipSearchText = literalSearchText.map {
            String($0.prefix(ClipboardHistoryItem.maximumSearchableCharacterCount))
        }
        self.imageSearchText = imageSearchText.map {
            String($0.prefix(ClipboardHistoryItem.maximumSearchableCharacterCount))
        }
        searchIndex = ClipboardHistorySearch.makeIndex(
            text: Self.searchableText(
                title: self.title,
                tags: self.tags,
                keyword: self.keyword,
                templateText: templateSearchText,
                clipSearchText: self.clipSearchText
            ),
            sourceApplication: sourceApplication,
            fileURLs: payload.metadataFileURLs,
            linkURLs: payload.metadataLinkURLs,
            imageSearchText: self.imageSearchText
        )
        payloadReference = ClipboardHistoryPayloadReference(payload: payload)
        cachedHistoryPresentation = makeHistoryPresentationItem()
    }

    init(
        id: UUID,
        title: String,
        tags: [String],
        keyword: String?,
        savedKind: ClipboardSavedItemKind,
        createdAt: Date,
        updatedAt: Date,
        lastUsedAt: Date?,
        sourceApplication: ClipboardSourceApplication?,
        contentKind: ClipboardHistoryContentKind,
        payloadByteCount: Int,
        fileURLs: [URL],
        fileReferenceCount: Int,
        linkURLs: [URL],
        representationTypeIdentifiers: [String],
        payloadDigest: Data,
        templateSearchText: String?,
        hasDynamicTemplateContent: Bool,
        clipSearchText: String?,
        imageSearchText: String?,
        payloadLoader: @escaping @Sendable () throws -> ClipboardHistoryPayload
    ) {
        self.id = id
        self.title = Self.normalizedTitle(title, fallback: "")
        self.tags = Self.normalizedTags(tags)
        self.keyword = Self.normalizedKeyword(keyword)
        self.savedKind = savedKind
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastUsedAt = lastUsedAt
        self.sourceApplication = sourceApplication
        self.contentKind = contentKind
        self.payloadByteCount = payloadByteCount
        self.fileURLs = fileURLs
        self.fileReferenceCount = fileReferenceCount
        self.linkURLs = linkURLs
        self.representationTypeIdentifiers = representationTypeIdentifiers
        self.payloadDigest = payloadDigest
        templateText = nil
        self.templateSearchText = templateSearchText
        self.hasDynamicTemplateContent = hasDynamicTemplateContent
        self.clipSearchText = clipSearchText
        self.imageSearchText = imageSearchText
        searchIndex = ClipboardHistorySearch.makeIndex(
            text: Self.searchableText(
                title: self.title,
                tags: self.tags,
                keyword: self.keyword,
                templateText: templateSearchText,
                clipSearchText: clipSearchText
            ),
            sourceApplication: sourceApplication,
            fileURLs: fileURLs,
            linkURLs: linkURLs,
            imageSearchText: imageSearchText
        )
        payloadReference = ClipboardHistoryPayloadReference(loader: payloadLoader)
        cachedHistoryPresentation = makeHistoryPresentationItem()
    }

    var isSnippet: Bool { savedKind == .snippet }

    var searchableText: String {
        ([title] + tags + [keyword, templateSearchText, clipSearchText, imageSearchText].compactMap { $0 })
            .joined(separator: "\n")
    }

    func loadPayload() throws -> ClipboardHistoryPayload {
        try payloadReference.load()
    }

    func loadPayloadAsync() async throws -> ClipboardHistoryPayload {
        try await payloadReference.loadAsync()
    }

    func discardCachedPayloadIfReloadable() {
        payloadReference.discardCachedPayloadIfReloadable()
    }

    var isPayloadCachedForTesting: Bool { payloadReference.isCached }
    var waitingPayloadLoaderCountForTesting: Int {
        payloadReference.waitingLoaderCountForTesting
    }

    mutating func updateMetadata(
        title: String,
        tags: [String],
        keyword: String?,
        templateText: String?,
        updatedAt: Date
    ) {
        self.title = Self.normalizedTitle(title, fallback: templateText ?? clipSearchText ?? "")
        self.tags = Self.normalizedTags(tags)
        self.keyword = Self.normalizedKeyword(keyword)
        self.templateText = templateText
        templateSearchText = templateText.map {
            String($0.prefix(ClipboardHistoryItem.maximumSearchableCharacterCount))
        }
        hasDynamicTemplateContent = ClipboardSnippetTemplateEngine.containsDynamicContent(
            templateText ?? ""
        )
        self.updatedAt = updatedAt
        refreshSearchIndex()
        cachedHistoryPresentation = makeHistoryPresentationItem()
    }

    func reloadingPayload(using persistence: any ClipboardSavedLibraryPersisting) -> Self {
        let id = id
        return Self(
            id: id,
            title: title,
            tags: tags,
            keyword: keyword,
            savedKind: savedKind,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastUsedAt: lastUsedAt,
            sourceApplication: sourceApplication,
            contentKind: contentKind,
            payloadByteCount: payloadByteCount,
            fileURLs: fileURLs,
            fileReferenceCount: fileReferenceCount,
            linkURLs: linkURLs,
            representationTypeIdentifiers: representationTypeIdentifiers,
            payloadDigest: payloadDigest,
            templateSearchText: templateSearchText,
            hasDynamicTemplateContent: hasDynamicTemplateContent,
            clipSearchText: clipSearchText,
            imageSearchText: imageSearchText,
            payloadLoader: { try persistence.loadPayload(id: id) }
        )
    }

    func historyPresentationItem() -> ClipboardHistoryItem {
        cachedHistoryPresentation ?? makeHistoryPresentationItem()
    }

    private func makeHistoryPresentationItem() -> ClipboardHistoryItem {
        // Capture only the payload reference, not this value and its previous cached
        // presentation, so metadata edits cannot retain a chain of old snapshots.
        let payloadReference = payloadReference
        return ClipboardHistoryItem(
            id: id,
            text: templateText ?? templateSearchText ?? title,
            capturedAt: updatedAt,
            sourceApplication: sourceApplication,
            kind: contentKind,
            payloadByteCount: payloadByteCount,
            filterContentKinds: [contentKind],
            fileURLs: fileURLs,
            fileReferenceCount: fileReferenceCount,
            linkURLs: linkURLs,
            representationTypeIdentifiers: representationTypeIdentifiers,
            searchIndex: searchIndex,
            payloadDigest: payloadDigest,
            allowsRichTextImport: contentKind == .richText,
            allowsPlainTextRichImport: contentKind == .richText,
            textCharacterCount: templateText?.count ?? templateSearchText?.count ?? title.count,
            textLineCount: max(1, (templateText ?? templateSearchText)?.split(separator: "\n", omittingEmptySubsequences: false).count ?? 1),
            isSearchTextTruncated: false,
            isPinned: false,
            lastUsedAt: lastUsedAt,
            imageSearchText: imageSearchText,
            hasCompletedImageTextIndexing: imageSearchText != nil,
            payloadLoader: { try payloadReference.load() }
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.tags == rhs.tags
            && lhs.keyword == rhs.keyword
            && lhs.savedKind == rhs.savedKind
            && lhs.createdAt == rhs.createdAt
            && lhs.updatedAt == rhs.updatedAt
            && lhs.lastUsedAt == rhs.lastUsedAt
            && lhs.sourceApplication == rhs.sourceApplication
            && lhs.contentKind == rhs.contentKind
            && lhs.payloadByteCount == rhs.payloadByteCount
            && lhs.fileURLs == rhs.fileURLs
            && lhs.fileReferenceCount == rhs.fileReferenceCount
            && lhs.linkURLs == rhs.linkURLs
            && lhs.representationTypeIdentifiers == rhs.representationTypeIdentifiers
            && lhs.payloadDigest == rhs.payloadDigest
            && lhs.templateText == rhs.templateText
            && lhs.templateSearchText == rhs.templateSearchText
            && lhs.hasDynamicTemplateContent == rhs.hasDynamicTemplateContent
            && lhs.clipSearchText == rhs.clipSearchText
            && lhs.imageSearchText == rhs.imageSearchText
    }

    static func normalizedTitle(_ title: String, fallback: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackLine = fallback.split(whereSeparator: \Character.isNewline).first.map(String.init) ?? ""
        let candidate = trimmed.isEmpty ? fallbackLine : trimmed
        return String((candidate.isEmpty ? "—" : candidate).prefix(maximumTitleCharacterCount))
    }

    static func normalizedTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []
        normalized.reserveCapacity(min(tags.count, maximumTagCount))

        for tag in tags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let candidate = String(trimmed.prefix(maximumTagCharacterCount))
            guard seen.insert(candidate.lowercased()).inserted else { continue }
            normalized.append(candidate)
            if normalized.count == maximumTagCount { break }
        }
        return normalized
    }

    static func normalizedKeyword(_ keyword: String?) -> String? {
        guard let keyword else { return nil }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \Character.isWhitespace) else { return nil }
        return String(trimmed.prefix(maximumKeywordCharacterCount))
    }

    private mutating func refreshSearchIndex() {
        searchIndex = ClipboardHistorySearch.makeIndex(
            text: Self.searchableText(
                title: title,
                tags: tags,
                keyword: keyword,
                templateText: templateSearchText,
                clipSearchText: clipSearchText
            ),
            sourceApplication: sourceApplication,
            fileURLs: fileURLs,
            linkURLs: linkURLs,
            imageSearchText: imageSearchText
        )
    }

    private static func searchableText(
        title: String,
        tags: [String],
        keyword: String?,
        templateText: String?,
        clipSearchText: String?
    ) -> String {
        ([title] + tags + [keyword, templateText, clipSearchText].compactMap { $0 })
            .joined(separator: "\n")
    }
}

struct ClipboardSnippetDraft: Equatable, Sendable {
    var id: UUID?
    var title: String
    var content: String
    var tags: [String]
    var keyword: String?
    var isNew = false

    static var empty: Self {
        Self(
            id: UUID(),
            title: "",
            content: "",
            tags: [],
            keyword: nil,
            isNew: true
        )
    }
}

struct ClipboardSavedMetadataDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var tags: [String]
}

enum ClipboardSavedLibraryError: Error, Equatable, LocalizedError, Sendable {
    case duplicateKeyword(String)
    case invalidKeyword
    case snippetTooLarge(maximumByteCount: Int)
    case keywordExpansionCacheFull(maximumByteCount: Int)
    case plainTextUnavailable

    var errorDescription: String? {
        switch self {
        case let .duplicateKeyword(keyword):
            "The keyword \(keyword) is already assigned to another snippet."
        case .invalidKeyword:
            "A keyword cannot contain spaces or line breaks."
        case let .snippetTooLarge(maximumByteCount):
            "A snippet cannot exceed \(ByteCountFormatter.string(fromByteCount: Int64(maximumByteCount), countStyle: .file))."
        case let .keywordExpansionCacheFull(maximumByteCount):
            "Keyword-enabled snippets cannot exceed \(ByteCountFormatter.string(fromByteCount: Int64(maximumByteCount), countStyle: .file)) in total."
        case .plainTextUnavailable:
            "This saved item doesn’t contain pasteable text."
        }
    }
}

enum ClipboardSnippetTemplateError: Error, Equatable, LocalizedError, Sendable {
    case unknownMacro(String)
    case invalidMacroSyntax
    case invalidDateFormat
    case invalidVariableOptions
    case multipleCursorMarkers
    case expandedTextTooLarge(maximumByteCount: Int)

    var errorDescription: String? {
        switch self {
        case let .unknownMacro(name): "Unknown snippet variable: \(name)"
        case .invalidMacroSyntax: "The snippet contains an invalid variable expression."
        case .invalidDateFormat: "The snippet contains an invalid date or time format."
        case .invalidVariableOptions: "Check the variable options, offset, and time zone."
        case .multipleCursorMarkers: "A snippet can contain only one cursor marker."
        case let .expandedTextTooLarge(limit): "Expanded text exceeds the configured limit of \(limit / 1_024 / 1_024) MB."
        }
    }

    func localizedMessage(_ localization: PluginLocalization) -> String {
        switch self {
        case let .unknownMacro(name):
            localization.format(
                "saved.error.unknownMacro",
                defaultValue: "Unknown snippet variable: %@",
                name
            )
        case .invalidDateFormat:
            localization.string(
                "saved.error.invalidDateFormat",
                defaultValue: "The snippet contains an invalid date or time format."
            )
        case .invalidVariableOptions:
            localization.string(
                "saved.error.invalidVariableOptions",
                defaultValue: "Check the variable options, offset, and time zone."
            )
        case .invalidMacroSyntax:
            localization.string(
                "saved.error.invalidMacroSyntax",
                defaultValue: "The snippet contains an invalid variable expression."
            )
        case .multipleCursorMarkers:
            localization.string(
                "saved.error.multipleCursorMarkers",
                defaultValue: "A snippet can contain only one cursor marker."
            )
        case let .expandedTextTooLarge(limit):
            localization.format("saved.error.expandedTextTooLarge", defaultValue: "Expanded text exceeds the %lld MB limit. Change it in Snippets → Advanced.", limit / 1_024 / 1_024)
        }
    }
}

struct ClipboardSnippetExpansionContext: Sendable {
    static let defaultMaximumUTF8ByteCount = 5 * 1_024 * 1_024
    var date: Date
    var locale: Locale
    var timeZone: TimeZone
    var clipboardText: String?
    var maximumUTF8ByteCount: Int = defaultMaximumUTF8ByteCount

    static func current(clipboardText: String?) -> Self {
        Self(
            date: Date(),
            locale: .current,
            timeZone: .current,
            clipboardText: clipboardText
        )
    }
}

struct ClipboardSnippetExpansion: Equatable, Sendable {
    let text: String
    let cursorOffsetFromEnd: Int?

    var cursorUTF16OffsetFromEnd: Int? {
        guard let cursorOffsetFromEnd,
              let cursorIndex = text.index(
                  text.endIndex,
                  offsetBy: -cursorOffsetFromEnd,
                  limitedBy: text.startIndex
              ) else { return nil }
        return text[cursorIndex...].utf16.count
    }
}

enum ClipboardSnippetTemplateEngine {
    static func expandAsync(_ template: String, context: ClipboardSnippetExpansionContext) async throws -> ClipboardSnippetExpansion {
        let task = Task.detached(priority: .userInitiated) { try expand(template, context: context) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    private static let expression = try! NSRegularExpression(
        pattern: #"\{\{\s*([A-Za-z][A-Za-z0-9-]*)((?:\s+[A-Za-z][A-Za-z0-9-]*="(?:[^"\\]|\\.)*")*)\s*\}\}"#
    )
    private static let optionExpression = try! NSRegularExpression(
        pattern: #"([A-Za-z][A-Za-z0-9-]*)=("(?:[^"\\]|\\.)*")"#
    )

    static func expand(
        _ template: String,
        context: ClipboardSnippetExpansionContext
    ) throws -> ClipboardSnippetExpansion {
        let matches = try validatedMatches(template)
        var output = ""
        var literalStart = template.startIndex
        let cursorSentinel = "\u{F8FF}MACTOOLS-CLIPBOARD-CURSOR-\(UUID().uuidString)\u{F8FF}"
        var hasCursor = false
        var outputByteCount = 0
        func append(_ value: String, isCursor: Bool = false) throws {
            try Task.checkCancellation()
            let count = isCursor ? 0 : value.utf8.count
            guard count <= max(0, context.maximumUTF8ByteCount) - outputByteCount else {
                throw ClipboardSnippetTemplateError.expandedTextTooLarge(maximumByteCount: context.maximumUTF8ByteCount)
            }
            outputByteCount += count
            output += value
        }

        for match in matches {
            guard let wholeRange = Range(match.range(at: 0), in: template),
                  let nameRange = Range(match.range(at: 1), in: template),
                  let optionsRange = Range(match.range(at: 2), in: template) else { continue }
            try append(template[literalStart..<wholeRange.lowerBound]
                .replacingOccurrences(of: #"\{{"#, with: "{{"))
            let name = String(template[nameRange]).lowercased()
            let options = try parseOptions(String(template[optionsRange]))
            let replacement: String
            switch name {
            case "date", "time", "datetime":
                try requireOptions(options, allowed: ["format", "offset", "timezone"])
                let zone: TimeZone
                if let identifier = options["timezone"] {
                    guard let requestedZone = TimeZone(identifier: identifier) else {
                        throw ClipboardSnippetTemplateError.invalidVariableOptions
                    }
                    zone = requestedZone
                } else {
                    zone = context.timeZone
                }
                replacement = try formattedDate(
                    adjustedDate(context.date, offset: options["offset"], timeZone: zone),
                    format: options["format"],
                    locale: context.locale,
                    timeZone: zone,
                    kind: name == "date" ? .date : name == "time" ? .time : .dateTime
                )
            case "clipboard":
                try requireOptions(options, allowed: ["trim", "case", "fallback"])
                guard options["trim"] == nil || ["true", "false"].contains(options["trim"]!),
                      options["case"] == nil || ["upper", "lower"].contains(options["case"]!) else {
                    throw ClipboardSnippetTemplateError.invalidVariableOptions
                }
                var value = context.clipboardText ?? ""
                if options["trim"] == "true" { value = value.trimmingCharacters(in: .whitespacesAndNewlines) }
                if value.isEmpty { value = options["fallback"] ?? "" }
                if options["case"] == "upper" { value = value.uppercased(with: context.locale) }
                if options["case"] == "lower" { value = value.lowercased(with: context.locale) }
                replacement = value
            case "cursor":
                try requireOptions(options, allowed: [])
                guard !hasCursor else {
                    throw ClipboardSnippetTemplateError.multipleCursorMarkers
                }
                replacement = cursorSentinel
                hasCursor = true
            default:
                throw ClipboardSnippetTemplateError.unknownMacro(name)
            }
            try append(replacement, isCursor: name == "cursor")
            literalStart = wholeRange.upperBound
        }

        // Only template literals are unescaped; clipboard/fallback content is never interpreted.
        try append(template[literalStart...].replacingOccurrences(of: #"\{{"#, with: "{{"))
        let cursorOffset: Int?
        if let cursorRange = output.range(of: cursorSentinel) {
            cursorOffset = output.distance(from: cursorRange.upperBound, to: output.endIndex)
            output.removeSubrange(cursorRange)
        } else {
            cursorOffset = nil
        }
        return ClipboardSnippetExpansion(text: output, cursorOffsetFromEnd: cursorOffset)
    }

    static func containsDynamicContent(_ template: String) -> Bool {
        (try? validatedMatches(template).isEmpty == false) ?? false
    }

    static func requiresClipboardText(_ template: String) -> Bool {
        guard let matches = try? validatedMatches(template) else { return false }
        return matches.contains { match in
            guard let range = Range(match.range(at: 1), in: template) else { return false }
            return template[range].lowercased() == "clipboard"
        }
    }

    private static func validatedMatches(_ template: String) throws -> [NSTextCheckingResult] {
        let source = template as NSString
        var matches: [NSTextCheckingResult] = []
        var location = 0
        while location < source.length {
            try Task.checkCancellation()
            let remaining = NSRange(location: location, length: source.length - location)
            let opening = source.range(of: "{{", options: [], range: remaining)
            let closing = source.range(of: "}}", options: [], range: remaining)
            if closing.location != NSNotFound,
               (opening.location == NSNotFound || closing.location < opening.location) {
                throw ClipboardSnippetTemplateError.invalidMacroSyntax
            }
            guard opening.location != NSNotFound else { return matches }

            if isEscaped(location: opening.location, in: source) {
                let literalRemainder = NSRange(
                    location: NSMaxRange(opening),
                    length: source.length - NSMaxRange(opening)
                )
                let literalClosing = source.range(of: "}}", options: [], range: literalRemainder)
                location = literalClosing.location == NSNotFound
                    ? NSMaxRange(opening)
                    : NSMaxRange(literalClosing)
                continue
            }

            let macroRange = NSRange(
                location: opening.location,
                length: source.length - opening.location
            )
            guard let match = expression.firstMatch(in: template, options: .anchored, range: macroRange) else {
                throw ClipboardSnippetTemplateError.invalidMacroSyntax
            }
            matches.append(match)
            location = NSMaxRange(match.range)
        }
        return matches
    }

    private static func parseOptions(_ source: String) throws -> [String: String] {
        var options: [String: String] = [:]
        for match in optionExpression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let nameRange = Range(match.range(at: 1), in: source),
                  let valueRange = Range(match.range(at: 2), in: source),
                  let value = try? JSONDecoder().decode(String.self, from: Data(source[valueRange].utf8)),
                  options[String(source[nameRange])] == nil else {
                throw ClipboardSnippetTemplateError.invalidVariableOptions
            }
            options[String(source[nameRange])] = value
        }
        return options
    }

    private static func requireOptions(_ options: [String: String], allowed: Set<String>) throws {
        guard Set(options.keys).isSubset(of: allowed) else {
            throw ClipboardSnippetTemplateError.invalidVariableOptions
        }
    }

    private static func adjustedDate(_ date: Date, offset: String?, timeZone: TimeZone) throws -> Date {
        guard let offset else { return date }
        let components: [Character: Calendar.Component] = [
            "s": .second, "m": .minute, "h": .hour, "d": .day,
            "w": .weekOfYear, "M": .month, "y": .year
        ]
        guard let unit = offset.last, let component = components[unit],
              let value = Int(offset.dropLast()), (-1_000_000...1_000_000).contains(value) else {
            throw ClipboardSnippetTemplateError.invalidVariableOptions
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let adjusted = calendar.date(byAdding: component, value: value, to: date),
              (1...9999).contains(calendar.component(.year, from: adjusted)) else {
            throw ClipboardSnippetTemplateError.invalidVariableOptions
        }
        return adjusted
    }

    private static func isEscaped(location: Int, in source: NSString) -> Bool {
        guard location > 0 else { return false }
        var cursor = location - 1
        var slashCount = 0
        while cursor >= 0, source.character(at: cursor) == 92 {
            slashCount += 1
            cursor -= 1
        }
        return slashCount.isMultiple(of: 2) == false
    }

    private enum DateKind {
        case date
        case time
        case dateTime
    }

    private static func formattedDate(
        _ date: Date,
        format: String?,
        locale: Locale,
        timeZone: TimeZone,
        kind: DateKind
    ) throws -> String {
        if let format {
            guard !format.isEmpty, format.count <= 128,
                  format.filter({ $0 == "'" }).count.isMultiple(of: 2) else {
                throw ClipboardSnippetTemplateError.invalidDateFormat
            }
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            return formatter.string(from: date)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        switch kind {
        case .date:
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
        case .time:
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        case .dateTime:
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
        }
        return formatter.string(from: date)
    }
}

protocol ClipboardSavedLibraryPersisting: Sendable {
    func prepare() throws
    func load() throws -> [ClipboardSavedItem]
    func save(_ item: ClipboardSavedItem, payloadChanged: Bool) throws
    func loadPayload(id: UUID) throws -> ClipboardHistoryPayload
    func updateLastUsedAt(id: UUID, date: Date) throws
    func delete(id: UUID) throws
    func delete(ids: Set<UUID>) throws
    func removeAll() throws
    func invalidate()
}

extension ClipboardSavedLibraryPersisting {
    func delete(ids: Set<UUID>) throws {
        for id in ids { try delete(id: id) }
    }

    func invalidate() {}
}

struct UnavailableClipboardSavedLibraryStore: ClipboardSavedLibraryPersisting {
    func prepare() throws { throw ClipboardHistoryStoreError.unavailableStorage }
    func load() throws -> [ClipboardSavedItem] { throw ClipboardHistoryStoreError.unavailableStorage }
    func save(_ item: ClipboardSavedItem, payloadChanged: Bool) throws {
        throw ClipboardHistoryStoreError.unavailableStorage
    }
    func loadPayload(id: UUID) throws -> ClipboardHistoryPayload {
        throw ClipboardHistoryStoreError.unavailableStorage
    }
    func updateLastUsedAt(id: UUID, date: Date) throws {
        throw ClipboardHistoryStoreError.unavailableStorage
    }
    func delete(id: UUID) throws { throw ClipboardHistoryStoreError.unavailableStorage }
    func removeAll() throws {}
}

private final class ClipboardSavedLibraryPersistenceWorker: @unchecked Sendable {
    private let persistence: any ClipboardSavedLibraryPersisting
    private let queue = DispatchQueue(label: "cc.ggbond.mactools.clipboard.saved-library.persistence")
    // Accessed only on queue; rejects work submitted after stop drained the queue.
    private var generation: UInt64 = 0

    init(persistence: any ClipboardSavedLibraryPersisting) {
        self.persistence = persistence
    }

    func load(generation: UInt64) async throws -> [ClipboardSavedItem] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard self.generation == generation else { throw CancellationError() }
                    return try persistence.load()
                })
            }
        }
    }

    func save(_ item: ClipboardSavedItem, payloadChanged: Bool, generation: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard self.generation == generation else { throw CancellationError() }
                    try persistence.save(item, payloadChanged: payloadChanged)
                })
            }
        }
    }

    func updateLastUsedAt(id: UUID, date: Date, generation: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard self.generation == generation else { throw CancellationError() }
                    try persistence.updateLastUsedAt(id: id, date: date)
                })
            }
        }
    }

    func delete(id: UUID, generation: UInt64) async throws {
        try await delete(ids: [id], generation: generation)
    }

    func delete(ids: Set<UUID>, generation: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard self.generation == generation else { throw CancellationError() }
                    try persistence.delete(ids: ids)
                })
            }
        }
    }

    func removeAll(generation: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard self.generation == generation else { throw CancellationError() }
                    try persistence.removeAll()
                })
            }
        }
    }

    func invalidateAndFlush() {
        queue.sync { generation &+= 1 }
    }
}

private actor ClipboardSavedLibraryMutationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard !isLocked else {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
            return
        }
        isLocked = true
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

enum ClipboardSavedLibrarySearch {
    struct Result: Equatable, Sendable {
        let items: [ClipboardSavedItem]
        let hasMore: Bool
    }

    static func result(
        items: [ClipboardSavedItem],
        query: String,
        limit: Int,
        itemsAreSorted: Bool = false
    ) -> Result {
        let preparedQuery = ClipboardHistorySearch.PreparedQuery(query)
        var matches: [ClipboardSavedItem] = []
        matches.reserveCapacity(min(items.count, max(limit + 1, 1)))
        for item in items {
            guard !Task.isCancelled else { return Result(items: [], hasMore: false) }
            guard ClipboardHistorySearch.matches(index: item.searchIndex, query: preparedQuery) else {
                continue
            }
            matches.append(item)
            if itemsAreSorted, matches.count > limit {
                return Result(items: Array(matches.prefix(limit)), hasMore: true)
            }
        }
        guard !Task.isCancelled else { return Result(items: [], hasMore: false) }
        let ordered = itemsAreSorted ? matches : sorted(matches)
        guard !Task.isCancelled else { return Result(items: [], hasMore: false) }
        return Result(
            items: Array(ordered.prefix(limit)),
            hasMore: ordered.count > limit
        )
    }

    static func sorted(_ items: [ClipboardSavedItem]) -> [ClipboardSavedItem] {
        items.sorted { lhs, rhs in
            let lhsActivity = lhs.lastUsedAt ?? lhs.updatedAt
            let rhsActivity = rhs.lastUsedAt ?? rhs.updatedAt
            if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }
}

@MainActor
final class ClipboardSavedLibraryController: ObservableObject {
    struct ItemsUpdate {
        let items: [ClipboardSavedItem]
        let revision: UInt64
    }

    let itemUpdates = PassthroughSubject<ItemsUpdate, Never>()
    private(set) var presentationRevision: UInt64 = 0
    private var itemIndicesByID: [UUID: Int] = [:]
    @Published private(set) var items: [ClipboardSavedItem] = [] {
        didSet {
            presentationRevision &+= 1
            itemIndicesByID = Dictionary(
                uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) }
            )
            itemUpdates.send(ItemsUpdate(items: items, revision: presentationRevision))
        }
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var fatalErrorMessage: String?
    @Published private(set) var itemLoadErrorMessages: [UUID: String] = [:]
    @Published private(set) var isLoaded = false

    var onChange: (() -> Void)?
    var onPasteboardWrite: (() -> Void)?
    var persistenceSaveCheckpointForTesting: (() -> Void)?
    var maximumExpandedTextByteCount: () -> Int = { ClipboardSnippetExpansionContext.defaultMaximumUTF8ByteCount }

    func expansionContext(clipboardText: String?) -> ClipboardSnippetExpansionContext {
        var context = ClipboardSnippetExpansionContext.current(clipboardText: clipboardText)
        context.maximumUTF8ByteCount = maximumExpandedTextByteCount()
        return context
    }

    func expansionContext(for template: String) async throws -> ClipboardSnippetExpansionContext {
        let generation = lifecycleGeneration
        let needsClipboard = try await ClipboardHistoryExportAsyncWork.run {
            ClipboardSnippetTemplateEngine.requiresClipboardText(template)
        }
        guard isCurrentMutation(generation) else { throw CancellationError() }
        var context = expansionContext(clipboardText: nil)
        guard needsClipboard else { return context }
        let expectedChangeCount = pasteboard.changeCount
        let result = await pasteboard.readPlainTextAsynchronously(
            maximumByteCount: max(0, context.maximumUTF8ByteCount),
            expectedChangeCount: expectedChangeCount
        )
        guard isCurrentMutation(generation), pasteboard.changeCount == expectedChangeCount else {
            throw CancellationError()
        }
        switch result {
        case let .payload(payload):
            context.clipboardText = payload.plainText
        case .empty:
            break
        case .oversized, .tooManyObjects:
            throw ClipboardSnippetTemplateError.expandedTextTooLarge(
                maximumByteCount: context.maximumUTF8ByteCount
            )
        case .changed:
            throw CancellationError()
        }
        return context
    }

    private let pasteboard: any ClipboardPasteboardAccess
    private let persistence: any ClipboardSavedLibraryPersisting
    private let worker: ClipboardSavedLibraryPersistenceWorker
    private let mutationGate = ClipboardSavedLibraryMutationGate()
    private let errorMessageProvider: (Error) -> String
    private var loadTask: Task<Void, Never>?
    private var keywordTemplateLoadTask: Task<Void, Never>?
    private var usageUpdateTask: Task<Void, Never>?
    private var pendingUsageDates: [UUID: Date] = [:]
    private var keywordCacheRevision: UInt64 = 0
    private var keywordTemplatesByID: [UUID: String] = [:]
    private var reservedKeywordIdentities: Set<String> = []
    private var lifecycleGeneration: UInt64 = 0
    private var isActive = false
    init(
        pasteboard: any ClipboardPasteboardAccess,
        persistence: any ClipboardSavedLibraryPersisting,
        errorMessageProvider: @escaping (Error) -> String = { $0.localizedDescription }
    ) {
        self.pasteboard = pasteboard
        self.persistence = persistence
        worker = ClipboardSavedLibraryPersistenceWorker(persistence: persistence)
        self.errorMessageProvider = errorMessageProvider
    }

    func start() {
        isActive = true
        guard loadTask == nil else { return }
        if isLoaded {
            reloadKeywordTemplateCache()
            return
        }
        let generation = lifecycleGeneration
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let loadedItems = try await worker.load(generation: generation)
                guard !Task.isCancelled else { return }
                let snippets = loadedItems.filter(\.isSnippet)
                items = ClipboardSavedLibrarySearch.sorted(snippets)
                for legacyClip in loadedItems where !legacyClip.isSnippet {
                    guard !Task.isCancelled else { return }
                    try? await worker.delete(id: legacyClip.id, generation: generation)
                }
                guard !Task.isCancelled else { return }
                errorMessage = nil
                fatalErrorMessage = nil
                isLoaded = true
                loadTask = nil
                onChange?()
                reloadKeywordTemplateCache()
            } catch {
                guard !Task.isCancelled else { return }
                fatalErrorMessage = errorMessageProvider(error)
                isLoaded = true
                loadTask = nil
                onChange?()
            }
        }
    }

    func stop(invalidatePersistence: Bool = false) {
        // Invalidate suspended and queued mutations before draining writes. Once
        // this returns, uninstall may safely remove the database and its key.
        isActive = false
        lifecycleGeneration &+= 1
        isLoaded = false
        loadTask?.cancel()
        loadTask = nil
        keywordTemplateLoadTask?.cancel()
        keywordTemplateLoadTask = nil
        usageUpdateTask?.cancel()
        usageUpdateTask = nil
        pendingUsageDates.removeAll()
        keywordCacheRevision &+= 1
        keywordTemplatesByID.removeAll()
        worker.invalidateAndFlush()
        if invalidatePersistence { persistence.invalidate() }
    }

    func clearError() {
        guard errorMessage != nil else { return }
        errorMessage = nil
        onChange?()
    }

    func reportExpansionError(_ error: Error) {
        errorMessage = errorMessageProvider(error)
        onChange?()
    }

    func reloadAfterExternalDatabaseReset() {
        stop()
        items = []
        errorMessage = nil
        fatalErrorMessage = nil
        itemLoadErrorMessages.removeAll()
        isLoaded = false
        onChange?()
        start()
    }

    func retryLoading() {
        guard loadTask == nil else { return }
        items = []
        keywordTemplateLoadTask?.cancel()
        keywordTemplateLoadTask = nil
        keywordTemplatesByID.removeAll()
        errorMessage = nil
        fatalErrorMessage = nil
        itemLoadErrorMessages.removeAll()
        isLoaded = false
        onChange?()
        start()
    }

    func templateForKeywordExpansion(id: UUID) -> String? {
        keywordTemplatesByID[id]
    }

    func templateText(id: UUID) async -> String? {
        guard let item = items.first(where: { $0.id == id }), item.isSnippet else { return nil }
        if let templateText = item.templateText { return templateText }
        let payload = await loadPayload(for: item)
        guard !Task.isCancelled else { return nil }
        defer { item.discardCachedPayloadIfReloadable() }
        return payload?.plainText
    }

    func saveSnippet(_ draft: ClipboardSnippetDraft) async -> ClipboardSavedItem? {
        await withLibraryMutation(cancelledResult: nil) { generation in
            await self.saveSnippetLocked(draft, generation: generation)
        }
    }

    private func saveSnippetLocked(_ draft: ClipboardSnippetDraft, generation: UInt64) async -> ClipboardSavedItem? {
        guard isLoaded else { return nil }
        let now = Date()
        let existing = draft.id.flatMap { id in items.first { $0.id == id } }
        let snippetByteCount = draft.content.lengthOfBytes(using: .utf8)
        guard snippetByteCount <= ClipboardSavedItem.maximumSnippetUTF8ByteCount else {
            errorMessage = errorMessageProvider(ClipboardSavedLibraryError.snippetTooLarge(
                maximumByteCount: ClipboardSavedItem.maximumSnippetUTF8ByteCount
            ))
            onChange?()
            return nil
        }
        let trimmedKeyword = draft.keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKeyword = ClipboardSavedItem.normalizedKeyword(draft.keyword)
        if let trimmedKeyword, !trimmedKeyword.isEmpty, normalizedKeyword == nil {
            errorMessage = errorMessageProvider(ClipboardSavedLibraryError.invalidKeyword)
            onChange?()
            return nil
        }
        if let normalizedKeyword,
           items.contains(where: {
               $0.id != existing?.id
                   && $0.keyword?.localizedCaseInsensitiveCompare(normalizedKeyword) == .orderedSame
           }) {
            errorMessage = errorMessageProvider(
                ClipboardSavedLibraryError.duplicateKeyword(normalizedKeyword)
            )
            onChange?()
            return nil
        }
        if normalizedKeyword != nil {
            let existingKeywordBytes = items.reduce(into: 0) { total, item in
                guard item.id != existing?.id, item.isSnippet, item.keyword != nil else { return }
                total += item.payloadByteCount
            }
            guard existingKeywordBytes + snippetByteCount
                <= ClipboardSavedItem.maximumKeywordExpansionCacheByteCount else {
                errorMessage = errorMessageProvider(
                    ClipboardSavedLibraryError.keywordExpansionCacheFull(
                        maximumByteCount: ClipboardSavedItem.maximumKeywordExpansionCacheByteCount
                    )
                )
                onChange?()
                return nil
            }
        }
        do {
            _ = try await ClipboardSnippetTemplateEngine.expandAsync(
                draft.content,
                context: expansionContext(clipboardText: nil)
            )
        } catch is CancellationError {
            return nil
        } catch {
            guard isCurrentMutation(generation) else { return nil }
            errorMessage = errorMessageProvider(error)
            onChange?()
            return nil
        }

        guard isCurrentMutation(generation) else { return nil }
        let reservedKeywordIdentity = normalizedKeyword.map(Self.keywordIdentity)
        if let reservedKeywordIdentity,
           reservedKeywordIdentities.contains(reservedKeywordIdentity) {
            errorMessage = errorMessageProvider(
                ClipboardSavedLibraryError.duplicateKeyword(normalizedKeyword ?? "")
            )
            onChange?()
            return nil
        }
        if let reservedKeywordIdentity {
            reservedKeywordIdentities.insert(reservedKeywordIdentity)
        }
        defer {
            if let reservedKeywordIdentity {
                reservedKeywordIdentities.remove(reservedKeywordIdentity)
            }
        }

        let draftPayload = ClipboardHistoryPayload.plainText(draft.content)
        let contentChanged = existing.map {
            $0.payloadDigest != ClipboardHistoryItem.digest(draftPayload)
        } ?? true
        let payloadChanged = existing == nil || contentChanged
        let item: ClipboardSavedItem
        if var existing, !contentChanged {
            existing.updateMetadata(
                title: draft.title,
                tags: draft.tags,
                keyword: normalizedKeyword,
                templateText: draft.content,
                updatedAt: now
            )
            item = existing
        } else {
            item = ClipboardSavedItem(
                id: existing?.id ?? draft.id ?? UUID(),
                title: draft.title,
                tags: draft.tags,
                keyword: normalizedKeyword,
                savedKind: .snippet,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
                lastUsedAt: existing?.lastUsedAt,
                sourceApplication: existing?.sourceApplication,
                payload: draftPayload,
                templateText: draft.content
            )
        }
        guard await persistNewOrUpdated(item, payloadChanged: payloadChanged, generation: generation) else { return nil }
        reloadKeywordTemplateCache()
        return items.first(where: { $0.id == item.id })
    }

    func updateMetadata(_ draft: ClipboardSavedMetadataDraft) async -> ClipboardSavedItem? {
        await withLibraryMutation(cancelledResult: nil) { generation in
            guard var item = self.items.first(where: { $0.id == draft.id }), !item.isSnippet else {
                return nil
            }
            item.updateMetadata(
                title: draft.title,
                tags: draft.tags,
                keyword: item.keyword,
                templateText: item.templateText,
                updatedAt: Date()
            )
            guard await self.persistNewOrUpdated(
                item,
                payloadChanged: false,
                generation: generation
            ) else { return nil }
            return self.items.first(where: { $0.id == item.id })
        }
    }

    func delete(id: UUID) async -> Bool {
        await delete(ids: [id])
    }

    func delete(ids: Set<UUID>) async -> Bool {
        guard !ids.isEmpty else { return false }
        return await withLibraryMutation(cancelledResult: false) { generation in
            let availableIDs = Set(self.items.lazy.map(\.id))
            guard ids.isSubset(of: availableIDs) else { return false }
            do {
                try await self.worker.delete(ids: ids, generation: generation)
                guard self.isCurrentMutation(generation) else { return false }
                self.items.removeAll { ids.contains($0.id) }
                for id in ids {
                    self.itemLoadErrorMessages.removeValue(forKey: id)
                    self.keywordTemplatesByID.removeValue(forKey: id)
                }
                self.errorMessage = nil
                self.reloadKeywordTemplateCache()
                self.onChange?()
                return true
            } catch {
                guard self.isCurrentMutation(generation) else { return false }
                self.errorMessage = self.errorMessageProvider(error)
                self.onChange?()
                return false
            }
        }
    }

    /// Holds the snippet mutation gate while another shared-database worker performs an atomic
    /// mixed deletion, then mirrors the committed result into the snippet presentation state.
    func removeAfterAtomicDeletion(
        ids: Set<UUID>,
        performDeletion: @MainActor () async -> Bool
    ) async -> Bool {
        guard !ids.isEmpty else { return false }
        return await withLibraryMutation(cancelledResult: false) { generation in
            let availableIDs = Set(self.items.lazy.map(\.id))
            guard ids.isSubset(of: availableIDs) else { return false }
            for id in ids { self.pendingUsageDates.removeValue(forKey: id) }
            guard await performDeletion(), self.isCurrentMutation(generation) else { return false }
            self.items.removeAll { ids.contains($0.id) }
            for id in ids {
                self.itemLoadErrorMessages.removeValue(forKey: id)
                self.keywordTemplatesByID.removeValue(forKey: id)
            }
            self.errorMessage = nil
            self.reloadKeywordTemplateCache()
            self.onChange?()
            return true
        }
    }

    func clearAll() async -> Bool {
        await withLibraryMutation(cancelledResult: false) { generation in
            self.keywordCacheRevision &+= 1
            self.keywordTemplateLoadTask?.cancel()
            self.keywordTemplateLoadTask = nil
            do {
                try await self.worker.removeAll(generation: generation)
                guard self.isCurrentMutation(generation) else { return false }
                self.items.removeAll()
                self.keywordTemplatesByID.removeAll()
                self.itemLoadErrorMessages.removeAll()
                self.errorMessage = nil
                self.fatalErrorMessage = nil
                self.onChange?()
                return true
            } catch {
                guard self.isCurrentMutation(generation) else { return false }
                self.errorMessage = self.errorMessageProvider(error)
                self.onChange?()
                return false
            }
        }
    }

    func copy(id: UUID, asPlainText: Bool = false) async -> ClipboardSnippetExpansion? {
        guard let preparedCopy = await copyForPaste(id: id, asPlainText: asPlainText) else {
            return nil
        }
        recordSuccessfulUse(id: id)
        return preparedCopy.expansion
    }

    struct PreparedCopy {
        let expansion: ClipboardSnippetExpansion
        let pasteboardVersion: Int
    }

    func copyForPaste(id: UUID, asPlainText: Bool = false) async -> PreparedCopy? {
        await withLibraryMutation(cancelledResult: nil) { generation in
            await self.copyLocked(id: id, asPlainText: asPlainText, generation: generation)
        }
    }

    func copyQueuedSnapshotForPaste(
        _ snapshot: ClipboardSequentialPasteSnapshot,
        plainText: String? = nil,
        canWrite: @MainActor () -> Bool = { true }
    ) async -> PreparedCopy? {
        await withLibraryMutation(cancelledResult: nil) { generation in
            guard self.isCurrentMutation(generation) else { return nil }
            let expansion: ClipboardSnippetExpansion?
            if snapshot.expandsSnippetVariables {
                guard let template = snapshot.payload.plainText else { return nil }
                do {
                    expansion = try await ClipboardSnippetTemplateEngine.expandAsync(
                        template,
                        context: try await self.expansionContext(for: template)
                    )
                } catch is CancellationError {
                    return nil
                } catch {
                    guard self.isCurrentMutation(generation) else { return nil }
                    self.errorMessage = self.errorMessageProvider(error)
                    self.onChange?()
                    return nil
                }
            } else {
                expansion = nil
            }
            guard self.isCurrentMutation(generation), canWrite() else { return nil }
            let wrote = if let expansion {
                self.pasteboard.writePlainText(expansion.text)
            } else if let plainText {
                self.pasteboard.writePlainText(plainText)
            } else {
                self.pasteboard.writePayload(snapshot.payload)
            }
            guard wrote else { return nil }
            let version = self.pasteboard.changeCount
            self.onPasteboardWrite?()
            return PreparedCopy(
                expansion: expansion ?? ClipboardSnippetExpansion(
                    text: snapshot.payload.plainText ?? "",
                    cursorOffsetFromEnd: nil
                ),
                pasteboardVersion: version
            )
        }
    }

    private func copyLocked(id: UUID, asPlainText: Bool, generation: UInt64) async -> PreparedCopy? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        let payload = await loadPayload(for: item)
        defer { item.discardCachedPayloadIfReloadable() }
        guard let payload, isCurrentMutation(generation) else { return nil }

        let expansion: ClipboardSnippetExpansion?
        if item.isSnippet, let template = payload.plainText {
            do {
                expansion = try await ClipboardSnippetTemplateEngine.expandAsync(
                    template,
                    context: try await expansionContext(for: template)
                )
            } catch is CancellationError {
                return nil
            } catch {
                guard isCurrentMutation(generation) else { return nil }
                errorMessage = errorMessageProvider(error)
                onChange?()
                return nil
            }
        } else {
            expansion = nil
        }

        let wrote: Bool
        guard isCurrentMutation(generation) else { return nil }
        if let expansion {
            wrote = pasteboard.writePlainText(expansion.text)
        } else if asPlainText {
            guard let text = ClipboardPlainTextConversion.text(for: item.historyPresentationItem()) else {
                errorMessage = errorMessageProvider(ClipboardSavedLibraryError.plainTextUnavailable)
                onChange?()
                return nil
            }
            wrote = pasteboard.writePlainText(text)
        } else {
            wrote = pasteboard.writePayload(payload)
        }
        guard wrote else { return nil }
        let pasteboardVersion = pasteboard.changeCount
        item.discardCachedPayloadIfReloadable()
        onPasteboardWrite?()
        return PreparedCopy(
            expansion: expansion ?? ClipboardSnippetExpansion(text: payload.plainText ?? "", cursorOffsetFromEnd: nil),
            pasteboardVersion: pasteboardVersion
        )
    }

    func recordSuccessfulUse(id: UUID, at date: Date = Date()) {
        recordSuccessfulUse(ids: [id], at: date)
    }

    func recordSuccessfulUse(ids: [UUID], at date: Date = Date()) {
        guard isActive, !ids.isEmpty else { return }
        var seenIDs = Set<UUID>()
        for id in ids where seenIDs.insert(id).inserted {
            guard let index = itemIndicesByID[id] else { continue }
            let item = items[index]
            let newestDate = max(item.lastUsedAt ?? date, date)
            if let pendingDate = pendingUsageDates[id] {
                pendingUsageDates[id] = max(pendingDate, newestDate)
            } else {
                pendingUsageDates[id] = newestDate
            }
        }
        startUsageUpdateDrainIfNeeded()
    }

    private func startUsageUpdateDrainIfNeeded() {
        guard usageUpdateTask == nil, !pendingUsageDates.isEmpty else { return }
        let generation = lifecycleGeneration
        usageUpdateTask = Task { @MainActor [weak self] in
            await self?.drainUsageUpdates(generation: generation)
        }
    }

    private func nextPendingUsageUpdate() -> (id: UUID, lastUsedAt: Date)? {
        while let entry = pendingUsageDates.first {
            guard itemIndicesByID[entry.key] == nil else {
                return (entry.key, entry.value)
            }
            pendingUsageDates.removeValue(forKey: entry.key)
        }
        return nil
    }

    private func drainUsageUpdates(generation: UInt64) async {
        defer {
            if lifecycleGeneration == generation {
                usageUpdateTask = nil
                startUsageUpdateDrainIfNeeded()
            }
        }
        while isCurrentMutation(generation),
              let update = nextPendingUsageUpdate() {
            let id = update.id
            let lastUsedAt = update.lastUsedAt
            do {
                try await worker.updateLastUsedAt(id: id, date: lastUsedAt, generation: generation)
                guard isCurrentMutation(generation) else { return }
                if let index = itemIndicesByID[id],
                   items[index].lastUsedAt.map({ $0 >= lastUsedAt }) != true {
                    items[index].lastUsedAt = lastUsedAt
                    items = ClipboardSavedLibrarySearch.sorted(items)
                    onChange?()
                }
                if pendingUsageDates[id] == lastUsedAt {
                    pendingUsageDates.removeValue(forKey: id)
                }
            } catch is CancellationError {
                return
            } catch {
                guard isCurrentMutation(generation) else { return }
                if pendingUsageDates[id] == lastUsedAt {
                    pendingUsageDates.removeValue(forKey: id)
                }
                errorMessage = errorMessageProvider(error)
                onChange?()
            }
            // Only one optional metadata write is ever submitted at a time. Yielding here
            // lets a foreground save or delete enter the serial worker before the next use.
            await Task.yield()
        }
    }

    var usageUpdateTaskCountForTesting: Int { usageUpdateTask == nil ? 0 : 1 }
    var pendingUsageUpdateCountForTesting: Int { pendingUsageDates.count }

    func matchingItems(query: String) -> [ClipboardSavedItem] {
        ClipboardSavedLibrarySearch.result(
            items: items,
            query: query,
            limit: max(items.count, 1)
        ).items
    }

    func draft(for id: UUID) async -> ClipboardSnippetDraft? {
        guard let item = items.first(where: { $0.id == id }), item.isSnippet,
              let content = await templateText(id: id) else { return nil }
        return ClipboardSnippetDraft(
            id: item.id,
            title: item.title,
            content: content,
            tags: item.tags,
            keyword: item.keyword
        )
    }

    func metadataDraft(for id: UUID) -> ClipboardSavedMetadataDraft? {
        guard let item = items.first(where: { $0.id == id }), !item.isSnippet else { return nil }
        return ClipboardSavedMetadataDraft(id: item.id, title: item.title, tags: item.tags)
    }

    func previewPayload(id: UUID) async -> ClipboardHistoryPayload? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        defer { item.discardCachedPayloadIfReloadable() }
        return await loadPayload(for: item)
    }

    func resolvedPlainText(id: UUID, expandsSnippet: Bool = true) async -> String? {
        guard let item = items.first(where: { $0.id == id }),
              let payload = await loadPayload(for: item),
              !Task.isCancelled else { return nil }
        defer { item.discardCachedPayloadIfReloadable() }
        if item.isSnippet, let template = payload.plainText {
            guard expandsSnippet else { return template }
            do {
                return try await ClipboardSnippetTemplateEngine.expandAsync(
                    template, context: try await expansionContext(for: template)
                ).text
            } catch is CancellationError {
                return nil
            } catch {
                errorMessage = errorMessageProvider(error)
                onChange?()
                return nil
            }
        }
        return ClipboardPlainTextConversion.text(for: item.historyPresentationItem())
    }

    func clearItemLoadError(id: UUID) {
        guard itemLoadErrorMessages.removeValue(forKey: id) != nil else { return }
        onChange?()
    }

    private func persistNewOrUpdated(
        _ proposedItem: ClipboardSavedItem,
        payloadChanged: Bool,
        generation: UInt64
    ) async -> Bool {
        guard isCurrentMutation(generation) else { return false }
        var item = proposedItem
        let currentUsageDate = items.first(where: { $0.id == item.id })?.lastUsedAt
        let newestUsageDate = [currentUsageDate, pendingUsageDates[item.id]]
            .compactMap { $0 }
            .max()
        if let newestUsageDate,
           item.lastUsedAt.map({ $0 >= newestUsageDate }) != true {
            // Usage metadata is intentionally persisted off the foreground path. Merge the
            // newest live or in-flight value into a concurrent full save so it cannot be lost.
            item.lastUsedAt = newestUsageDate
        }
        do {
            persistenceSaveCheckpointForTesting?()
            try await worker.save(item, payloadChanged: payloadChanged, generation: generation)
            guard isCurrentMutation(generation) else { return false }
            let reloadableItem = item.reloadingPayload(using: persistence)
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index] = reloadableItem
            } else {
                items.append(reloadableItem)
            }
            items = ClipboardSavedLibrarySearch.sorted(items)
            errorMessage = nil
            onChange?()
            return true
        } catch {
            guard isCurrentMutation(generation) else { return false }
            errorMessage = errorMessageProvider(error)
            onChange?()
            return false
        }
    }

    private func withLibraryMutation<Result>(
        cancelledResult: Result,
        operation: @MainActor (UInt64) async -> Result
    ) async -> Result {
        let generation = lifecycleGeneration
        guard isCurrentMutation(generation) else { return cancelledResult }
        await mutationGate.acquire()
        guard isCurrentMutation(generation) else {
            await mutationGate.release()
            return cancelledResult
        }
        let result = await operation(generation)
        await mutationGate.release()
        return isCurrentMutation(generation) ? result : cancelledResult
    }

    private func isCurrentMutation(_ generation: UInt64) -> Bool {
        isActive && lifecycleGeneration == generation && !Task.isCancelled
    }

    private func reloadKeywordTemplateCache() {
        keywordCacheRevision &+= 1
        let revision = keywordCacheRevision
        keywordTemplateLoadTask?.cancel()
        let keywordItems = items.filter { $0.isSnippet && $0.keyword != nil }
        keywordTemplateLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var templates: [UUID: String] = [:]
            var totalByteCount = 0
            for item in keywordItems {
                guard !Task.isCancelled else { return }
                let payload = await self.loadPayload(for: item)
                item.discardCachedPayloadIfReloadable()
                guard !Task.isCancelled else { return }
                guard let template = payload?.plainText else { continue }
                let byteCount = template.lengthOfBytes(using: .utf8)
                guard byteCount <= ClipboardSavedItem.maximumSnippetUTF8ByteCount,
                      totalByteCount + byteCount
                        <= ClipboardSavedItem.maximumKeywordExpansionCacheByteCount else {
                    continue
                }
                templates[item.id] = template
                totalByteCount += byteCount
            }
            guard !Task.isCancelled, self.keywordCacheRevision == revision else { return }
            keywordTemplatesByID = templates
            keywordTemplateLoadTask = nil
            onChange?()
        }
    }

    private static func keywordIdentity(_ keyword: String) -> String {
        keyword.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private func loadPayload(for item: ClipboardSavedItem) async -> ClipboardHistoryPayload? {
        let generation = lifecycleGeneration
        guard isCurrentMutation(generation) else { return nil }
        do {
            let payload = try await item.loadPayloadAsync()
            guard isCurrentMutation(generation) else { return nil }
            if itemLoadErrorMessages.removeValue(forKey: item.id) != nil {
                onChange?()
            }
            return payload
        } catch is CancellationError {
            return nil
        } catch {
            guard isCurrentMutation(generation) else { return nil }
            itemLoadErrorMessages[item.id] = errorMessageProvider(error)
            onChange?()
            return nil
        }
    }

}
