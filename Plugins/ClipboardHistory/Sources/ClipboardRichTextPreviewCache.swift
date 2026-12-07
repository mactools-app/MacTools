import Foundation

struct ClipboardRichTextPreviewKey: Hashable {
    let item: ClipboardEmbeddedPreviewKey
    let fallbackText: String
    let allowsFormattedImport: Bool

    init(_ item: ClipboardHistoryItem) {
        self.item = ClipboardEmbeddedPreviewKey(item)
        fallbackText = item.previewFallbackText
        allowsFormattedImport = item.mayHaveImportableRichText
    }

    func canReuse(_ preview: ClipboardRichTextPreviewResult, from previous: Self) -> Bool {
        guard item == previous.item else { return false }
        if case .formatted = preview { return true }
        return self == previous
    }
}

/// Reuses a few bounded previews, including their prepared light and dark colors.
/// Never retains source payloads or failed reads, so Retry always attempts a fresh import.
@MainActor
final class ClipboardRichTextPreviewCache {
    private struct Entry {
        let key: ClipboardRichTextPreviewKey
        let result: ClipboardRichTextPreviewResult
        var access: UInt64
    }

    private let maximumCount: Int
    private let loader: (ClipboardHistoryItem) async -> ClipboardRichTextPreviewLoader.LoadResult
    private let publishColorMetadata: ((ClipboardHistoryItem) -> Void)?
    private var entries: [ClipboardEmbeddedPreviewKey: Entry] = [:]
    private var access: UInt64 = 0
    private var pendingKey: ClipboardRichTextPreviewKey?
    private var generation: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        maximumCount: Int = 4,
        htmlReader: ClipboardPasteboardReaderProcess? = nil,
        publishColorMetadata: ((ClipboardHistoryItem) -> Void)? = nil,
        loader: ((ClipboardHistoryItem) async -> ClipboardRichTextPreviewResult)? = nil
    ) {
        self.maximumCount = max(0, maximumCount)
        self.publishColorMetadata = publishColorMetadata
        self.loader = { item in
            if let loader { return .init(preview: await loader(item)) }
            return await ClipboardRichTextPreviewLoader.loadWithMetadata(
                for: item, fallbackText: item.previewFallbackText, htmlReader: htmlReader
            )
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in self?.removeAll() }
        }
        source.resume()
        memoryPressureSource = source
    }

    deinit { memoryPressureSource?.cancel() }

    func cachedPreview(for item: ClipboardHistoryItem) -> ClipboardRichTextPreviewResult? {
        let key = ClipboardRichTextPreviewKey(item)
        guard var entry = entries[key.item], key.canReuse(entry.result, from: entry.key) else { return nil }
        access &+= 1
        entry.access = access
        entries[key.item] = entry
        return entry.result
    }

    func preview(for item: ClipboardHistoryItem) async -> ClipboardRichTextPreviewResult {
        guard !Task.isCancelled else { return .unavailable }
        invalidatePendingLoad()
        if let cached = cachedPreview(for: item) { return cached }
        let key = ClipboardRichTextPreviewKey(item)
        let request = generation
        pendingKey = key
        let loaded = await loader(item)
        guard !Task.isCancelled, generation == request else { return .unavailable }
        pendingKey = nil
        switch loaded.preview {
        case .formatted, .plainText: insert(loaded.preview, for: key)
        case .fallback, .unavailable: break
        }
        // A visible preview can complete verification even if the background helper timed out.
        if let metadata = loaded.colorMetadata { publishColorMetadata?(metadata) }
        return loaded.preview
    }

    func retain(where isValid: (ClipboardEmbeddedPreviewKey) -> Bool) {
        entries = entries.filter { isValid($0.key) }
        if let pendingKey, !isValid(pendingKey.item) { invalidatePendingLoad() }
    }

    func invalidatePendingLoad() {
        generation &+= 1
        pendingKey = nil
    }

    func removeAll() {
        invalidatePendingLoad()
        entries.removeAll()
    }

    private func insert(_ result: ClipboardRichTextPreviewResult, for key: ClipboardRichTextPreviewKey) {
        guard maximumCount > 0 else { return }
        // Each imported document is already bounded by the rich-text preview policy.
        entries = entries.filter { $0.key.itemID != key.item.itemID }
        if entries.count >= maximumCount,
           let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key {
            entries.removeValue(forKey: oldest)
        }
        access &+= 1
        entries[key.item] = Entry(key: key, result: result, access: access)
    }
}
