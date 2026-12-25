import Combine
import Foundation
import OSLog
import MacToolsPluginKit

/// Owns the persisted custom layout and republishes it so the (otherwise non-reactive)
/// overlay grid re-renders on change.
///
/// `ObservableObject` is load-bearing: the overlay grid's only other reactive source is the
/// catalog, and it does NOT observe `onStateChange`, so the grid must inject this store as
/// `@ObservedObject` to ever see a reorder (design §5.5 / risk R1). Persistence mirrors
/// `AppHotkeyStore`'s `JSONEncoder` + `data(forKey:)` write-through; decode failures fall
/// back to alphabetical (`nil`) and never crash.
@MainActor
final class LaunchpadLayoutStore: ObservableObject {
    enum Keys {
        static let customLayout = "customLayout"
    }

    private static let maximumPersistedBytes = 1_024 * 1_024
    private static var cachedBaseFields: [String: PortablePreferenceField]?

    private struct LayoutIndex {
        var rootIndexByID: [String: Int]
        var appIDs: Set<String>
    }

    private enum DetachOutcome {
        case retainedFolder
        case dissolvedToSurvivor(LaunchpadAppRef)
        case removedEmptyFolder
    }

    private struct DetachedChild {
        let app: LaunchpadAppRef
        let folderIndex: Int
        let outcome: DetachOutcome
    }

    @MainActor
    private final class ValidatedPayloadBox {
        var data: Data?
    }

    /// `nil` == no custom layout == alphabetical order. Non-nil == custom-sort mode.
    @Published private(set) var layout: LaunchpadLayout?

    private let storage: PluginStorage
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let pendingPayload = ValidatedPayloadBox()
    private let portableStore: PortablePreferencesStore
    private var rootIndexByID: [String: Int] = [:]
    private var appIDs: Set<String> = []
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "LaunchpadLayoutStore"
    )

    init(storage: PluginStorage) {
        self.storage = storage
        let payloadBox = self.pendingPayload

        var fields: [String: PortablePreferenceField]
        if let cached = Self.cachedBaseFields {
            fields = cached
        } else {
            let base = LaunchpadPortablePreferences.store(storage: storage).fields
            Self.cachedBaseFields = base
            fields = base
        }

        fields[Keys.customLayout] = .data(Data(), maximumBytes: Self.maximumPersistedBytes) { data in
            payloadBox.data == data
        }

        let store = PortablePreferencesStore(storage: storage, fields: fields)
        self.portableStore = store
        _ = store.recover()

        let loaded = Self.loadLayout(from: storage, decoder: decoder, logger: logger)
        self.layout = loaded?.layout
        self.rootIndexByID = loaded?.index.rootIndexByID ?? [:]
        self.appIDs = loaded?.index.appIDs ?? []
    }

    /// On the first user reorder, freeze the current alphabetical sequence into an all-`.app`
    /// layout so subsequent moves are relative to a stable snapshot. No-op once a layout
    /// exists (design §5.3). The caller must pass the frozen drag-session snapshot, NOT a live
    /// `filtered` read, to avoid racing an async catalog reload.
    func materializeIfNeeded(from apps: [LaunchpadAppItem]) {
        guard layout == nil else { return }
        var nodes: [LaunchpadLayoutNode] = []
        nodes.reserveCapacity(apps.count)
        var nextRootIndex = Dictionary<String, Int>(minimumCapacity: apps.count)
        var nextAppIDs = Set<String>(minimumCapacity: apps.count)
        for (index, app) in apps.enumerated() {
            guard !app.id.isEmpty, nextAppIDs.insert(app.id).inserted else { return }
            nextRootIndex[app.id] = index
            nodes.append(Self.node(for: app))
        }
        commitMutation(LaunchpadLayout(nodes: nodes)) {
            self.rootIndexByID = nextRootIndex
            self.appIDs = nextAppIDs
        }
    }

    /// Ensure the layout exists and references every currently-visible app, so a following
    /// `move` can target any of them — including reconcile-appended new installs that aren't
    /// yet in the layout (Codex P2). Materializes the full snapshot when none exists;
    /// otherwise appends the missing visible apps at the tail, preserving existing order and
    /// any offscreen/orphan entries (the tolerance window).
    func captureVisibleOrder(_ apps: [LaunchpadAppItem]) {
        guard let current = layout else {
            materializeIfNeeded(from: apps)
            return
        }
        var missingNodes: [LaunchpadLayoutNode] = []
        var seenMissing = Set<String>()
        for app in apps where !appIDs.contains(app.id) {
            guard !app.id.isEmpty,
                  rootIndexByID[app.id] == nil,
                  seenMissing.insert(app.id).inserted
            else { return }
            missingNodes.append(Self.node(for: app))
        }
        guard !missingNodes.isEmpty else { return }
        let baseIndex = current.nodes.count
        var nodes = current.nodes
        nodes.reserveCapacity(baseIndex + missingNodes.count)
        nodes.append(contentsOf: missingNodes)
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            for offset in 0..<missingNodes.count {
                let id = missingNodes[offset].rootID
                self.rootIndexByID[id] = baseIndex + offset
                self.appIDs.insert(id)
            }
        }
    }

    private static func node(for app: LaunchpadAppItem) -> LaunchpadLayoutNode {
        .app(LaunchpadAppRef(id: app.id, name: app.name))
    }

    /// Move `id` to immediately before `targetID` in the root node order.
    func move(id: String, before targetID: String) {
        reorder(id: id, relativeTo: targetID, placeAfter: false)
    }

    /// Move `id` to immediately after `targetID` in the root node order.
    func move(id: String, after targetID: String) {
        reorder(id: id, relativeTo: targetID, placeAfter: true)
    }

    /// Drop the custom layout entirely → back to alphabetical (design §5.4). No-op (and no
    /// write) when already alphabetical.
    func resetToAlphabetical() {
        guard layout != nil else { return }
        guard portableStore.commit([:], removing: [Keys.customLayout]) else { return }
        layout = nil
        rootIndexByID.removeAll(keepingCapacity: false)
        appIDs.removeAll(keepingCapacity: false)
        onPersistentPreferencesChange?()
    }

    // MARK: - Folders (19b)

    /// Stack two root apps into a new folder occupying `targetID`'s slot, carrying both apps;
    /// the dragged app is removed from the root. The apps must already be root nodes (the
    /// caller captures the visible order first, exactly as for a reorder). `id` is injectable
    /// for deterministic tests; production passes a fresh UUID.
    func makeFolder(target targetID: String, dragged draggedID: String,
                    name: String, id: String = UUID().uuidString) {
        guard let current = layout,
              targetID != draggedID,
              !id.isEmpty,
              rootIndexByID[id] == nil,
              !appIDs.contains(id),
              let targetIndex = rootIndexByID[targetID],
              case .app(let targetRef) = current.nodes[targetIndex],
              let draggedIndex = rootIndexByID[draggedID],
              case .app(let draggedRef) = current.nodes[draggedIndex]
        else { return }

        var nodes = current.nodes
        nodes[targetIndex] = .folder(id: id, name: name, children: [targetRef, draggedRef])
        nodes.remove(at: draggedIndex)
        let finalTargetIndex = draggedIndex < targetIndex ? targetIndex - 1 : targetIndex
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            self.rootIndexByID.removeValue(forKey: targetID)
            self.rootIndexByID.removeValue(forKey: draggedID)
            self.rootIndexByID[id] = finalTargetIndex
            if draggedIndex < nodes.count {
                self.reindexRootIDs(in: nodes, range: draggedIndex...(nodes.count - 1))
            }
        }
    }

    /// Move a root app into an existing folder (appended to its children, removed from root).
    func addToFolder(_ folderID: String, app appID: String) {
        guard let current = layout,
              let folderIndex = rootIndexByID[folderID],
              case .folder(let fid, let fname, var children) = current.nodes[folderIndex],
              let appIndex = rootIndexByID[appID],
              case .app(let appRef) = current.nodes[appIndex]
        else { return }

        children.append(appRef)
        var nodes = current.nodes
        nodes[folderIndex] = .folder(id: fid, name: fname, children: children)
        nodes.remove(at: appIndex)
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            self.rootIndexByID.removeValue(forKey: appID)
            if appIndex < nodes.count {
                self.reindexRootIDs(in: nodes, range: appIndex...(nodes.count - 1))
            }
        }
    }

    /// Remove an app from a folder back to the root tail. Dropping to a single remaining child
    /// auto-dissolves the folder, lifting the survivor back into the folder's slot (design §7).
    func removeFromFolder(_ folderID: String, app appID: String) {
        guard let current = layout else { return }
        var nodes = current.nodes
        guard let detached = detachChild(appID, fromFolder: folderID, in: &nodes) else { return }
        commitTailAppend(detached, fromFolder: folderID, version: current.version, nodes: &nodes)
    }

    /// Move an app OUT of a folder and drop it at a chosen ROOT position (iOS finger-bound exit) —
    /// not the tail. Auto-dissolve still applies (a single remaining child lifts the survivor into
    /// the folder's slot); a target that referenced the dissolving folder's own tile follows the
    /// survivor that takes its slot. `target == nil`, or a target whose id no longer resolves,
    /// falls back to the tail (the app is never lost).
    func moveOutOfFolder(_ folderID: String, app appID: String, to target: LaunchpadDropTarget?) {
        guard let current = layout else { return }
        var nodes = current.nodes
        guard let detached = detachChild(appID, fromFolder: folderID, in: &nodes) else { return }

        var resolvedTarget = target
        if case .dissolvedToSurvivor(let survivor) = detached.outcome {
            // Dropping "beside the folder" from a 2-app folder: the folder id vanishes with the
            // dissolve, so redirect the target to the survivor occupying its slot — otherwise the
            // stale id would send the app to the tail instead of where the user dropped it.
            switch target {
            case .before(let id) where id == folderID: resolvedTarget = .before(survivor.id)
            case .after(let id) where id == folderID: resolvedTarget = .after(survivor.id)
            default: break
            }
        }

        let insertionIndex: Int
        switch resolvedTarget {
        case .none:
            insertionIndex = nodes.count
        case .before(let id):
            insertionIndex = resolvedRootIndex(for: id, afterDetach: detached, fromFolder: folderID) ?? nodes.count
        case .after(let id):
            if let index = resolvedRootIndex(for: id, afterDetach: detached, fromFolder: folderID) {
                insertionIndex = index + 1
            } else {
                insertionIndex = nodes.count
            }
        }
        nodes.insert(.app(detached.app), at: insertionIndex)

        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            let reindexStart: Int
            switch detached.outcome {
            case .retainedFolder:
                reindexStart = insertionIndex
            case .dissolvedToSurvivor(let survivor):
                self.rootIndexByID.removeValue(forKey: folderID)
                self.rootIndexByID[survivor.id] = detached.folderIndex
                reindexStart = insertionIndex
            case .removedEmptyFolder:
                self.rootIndexByID.removeValue(forKey: folderID)
                reindexStart = min(detached.folderIndex, insertionIndex)
            }
            self.reindexRootIDs(in: nodes, range: reindexStart...(nodes.count - 1))
        }
    }

    /// Eject `app` from its `source` folder AND fold it into a NEW folder occupying `target`'s root
    /// slot — in ONE mutation (no intermediate tail hop / double render). Auto-dissolve of the now
    /// smaller source still applies. Falls back to a tail insert (app never lost) if the target no
    /// longer resolves to a root app after the source dissolves.
    func ejectIntoNewFolder(source: String, app appID: String, target targetID: String, name: String, id: String) {
        guard let current = layout, targetID != source, appID != targetID else { return }
        var nodes = current.nodes
        guard let detached = detachChild(appID, fromFolder: source, in: &nodes) else { return }

        if let targetIndex = resolvedRootIndex(for: targetID, afterDetach: detached, fromFolder: source),
           case .app(let targetRef) = nodes[targetIndex] {
            let sourceWasRemoved: Bool
            switch detached.outcome {
            case .retainedFolder: sourceWasRemoved = false
            case .dissolvedToSurvivor, .removedEmptyFolder: sourceWasRemoved = true
            }
            guard !id.isEmpty,
                  !appIDs.contains(id),
                  rootIndexByID[id] == nil || (sourceWasRemoved && id == source)
            else { return }

            let replacement = LaunchpadLayoutNode.folder(id: id, name: name, children: [targetRef, detached.app])
            if case .dissolvedToSurvivor(let survivor) = detached.outcome,
               survivor.id == targetID,
               id == source,
               replacement == current.nodes[targetIndex] {
                return
            }

            nodes[targetIndex] = replacement
            commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
                switch detached.outcome {
                case .retainedFolder:
                    break
                case .dissolvedToSurvivor(let survivor):
                    self.rootIndexByID.removeValue(forKey: source)
                    self.rootIndexByID[survivor.id] = detached.folderIndex
                case .removedEmptyFolder:
                    self.rootIndexByID.removeValue(forKey: source)
                    if detached.folderIndex < nodes.count {
                        self.reindexRootIDs(in: nodes, range: detached.folderIndex...(nodes.count - 1))
                    }
                }
                self.rootIndexByID.removeValue(forKey: targetID)
                self.rootIndexByID[id] = targetIndex
            }
        } else {
            commitTailAppend(detached, fromFolder: source, version: current.version, nodes: &nodes)
        }
    }

    /// Eject `app` from its `source` folder AND append it to existing `destination` folder — one
    /// mutation. Falls back to a tail insert if the destination no longer resolves to a folder.
    func ejectIntoFolder(source: String, app appID: String, destination destID: String) {
        guard let current = layout, destID != source else { return }
        var nodes = current.nodes
        guard let detached = detachChild(appID, fromFolder: source, in: &nodes) else { return }

        if let destIndex = resolvedRootIndex(for: destID, afterDetach: detached, fromFolder: source),
           case .folder(let dfid, let dfname, var dchildren) = nodes[destIndex] {
            dchildren.append(detached.app)
            nodes[destIndex] = .folder(id: dfid, name: dfname, children: dchildren)
            commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
                switch detached.outcome {
                case .retainedFolder:
                    break
                case .dissolvedToSurvivor(let survivor):
                    self.rootIndexByID.removeValue(forKey: source)
                    self.rootIndexByID[survivor.id] = detached.folderIndex
                case .removedEmptyFolder:
                    self.rootIndexByID.removeValue(forKey: source)
                    if detached.folderIndex < nodes.count {
                        self.reindexRootIDs(in: nodes, range: detached.folderIndex...(nodes.count - 1))
                    }
                }
            }
        } else {
            commitTailAppend(detached, fromFolder: source, version: current.version, nodes: &nodes)
        }
    }

    private func commitTailAppend(
        _ detached: DetachedChild,
        fromFolder folderID: String,
        version: Int,
        nodes: inout [LaunchpadLayoutNode]
    ) {
        let tailIndex = nodes.count
        nodes.append(.app(detached.app))
        let updatedNodes = nodes
        commitMutation(LaunchpadLayout(version: version, nodes: updatedNodes)) {
            switch detached.outcome {
            case .retainedFolder:
                self.rootIndexByID[detached.app.id] = tailIndex
            case .dissolvedToSurvivor(let survivor):
                self.rootIndexByID.removeValue(forKey: folderID)
                self.rootIndexByID[survivor.id] = detached.folderIndex
                self.rootIndexByID[detached.app.id] = tailIndex
            case .removedEmptyFolder:
                self.rootIndexByID.removeValue(forKey: folderID)
                self.reindexRootIDs(in: updatedNodes, range: detached.folderIndex...(updatedNodes.count - 1))
            }
        }
    }

    private func detachChild(
        _ appID: String,
        fromFolder folderID: String,
        in nodes: inout [LaunchpadLayoutNode]
    ) -> DetachedChild? {
        guard let folderIndex = rootIndexByID[folderID],
              case .folder(let fid, let fname, var children) = nodes[folderIndex],
              let childIndex = children.firstIndex(where: { $0.id == appID })
        else { return nil }

        let removed = children.remove(at: childIndex)
        let outcome: DetachOutcome
        if children.isEmpty {
            nodes.remove(at: folderIndex)
            outcome = .removedEmptyFolder
        } else if children.count == 1 {
            let survivor = children[0]
            nodes[folderIndex] = .app(survivor)
            outcome = .dissolvedToSurvivor(survivor)
        } else {
            nodes[folderIndex] = .folder(id: fid, name: fname, children: children)
            outcome = .retainedFolder
        }
        return DetachedChild(app: removed, folderIndex: folderIndex, outcome: outcome)
    }

    private func resolvedRootIndex(
        for id: String,
        afterDetach detached: DetachedChild,
        fromFolder folderID: String
    ) -> Int? {
        switch detached.outcome {
        case .retainedFolder:
            return rootIndexByID[id]
        case .dissolvedToSurvivor(let survivor):
            if id == survivor.id { return detached.folderIndex }
            return rootIndexByID[id]
        case .removedEmptyFolder:
            if id == folderID { return nil }
            guard let raw = rootIndexByID[id] else { return nil }
            return raw > detached.folderIndex ? raw - 1 : raw
        }
    }

    /// Rename a folder. An empty (or whitespace-only) name falls back to `fallback` so a folder
    /// is never nameless; callers pass the localized default. Renaming to the current name —
    /// including the trim-equivalent of it — is a no-op and writes nothing (the blur-commits
    /// rename UI hits this on every "click in, click away" pass; same discipline as
    /// `reorderChild`). The folder id never changes.
    func renameFolder(_ folderID: String, name: String, fallback: String = "Untitled") {
        guard let current = layout,
              let folderIndex = rootIndexByID[folderID],
              case .folder(let fid, let currentName, let children) = current.nodes[folderIndex]
        else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Trim the fallback too: a whitespace-only fallback (e.g. a bad localization
        // payload) would otherwise persist a visually blank folder name. Fall back once
        // more to a hard default so a folder is never left nameless.
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? (trimmedFallback.isEmpty ? "Untitled" : trimmedFallback) : trimmed
        guard resolved != currentName else { return }   // no visible change → no write
        var nodes = current.nodes
        nodes[folderIndex] = .folder(id: fid, name: resolved, children: children)
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {}
    }

    /// Reorder a child WITHIN a folder: move `appID` to immediately before `siblingID` in that
    /// folder's children. No-op (no write) when the folder/child/sibling can't be resolved, when
    /// they're the same, or when nothing changes — and, unlike the root reorder, a missing sibling
    /// is a no-op rather than an append (the child stays put; design: in-folder order is explicit).
    func moveChildWithinFolder(_ folderID: String, child appID: String, before siblingID: String) {
        reorderChild(in: folderID, child: appID, relativeTo: siblingID, placeAfter: false)
    }

    /// Reorder a child WITHIN a folder: move `appID` to immediately after `siblingID`.
    func moveChildWithinFolder(_ folderID: String, child appID: String, after siblingID: String) {
        reorderChild(in: folderID, child: appID, relativeTo: siblingID, placeAfter: true)
    }

    private func reorderChild(in folderID: String, child appID: String, relativeTo siblingID: String, placeAfter: Bool) {
        guard let current = layout,
              appID != siblingID,
              let folderIndex = rootIndexByID[folderID],
              case .folder(let fid, let fname, var children) = current.nodes[folderIndex]
        else { return }

        var sourceIndex: Int?
        var rawTargetIndex: Int?
        for (index, child) in children.enumerated() {
            if child.id == appID {
                sourceIndex = index
                if rawTargetIndex != nil { break }
            } else if child.id == siblingID {
                rawTargetIndex = index
                if sourceIndex != nil { break }
            }
        }
        guard let sourceIndex, let rawTargetIndex else { return }
        let adjustedTarget = rawTargetIndex > sourceIndex ? rawTargetIndex - 1 : rawTargetIndex
        let destinationIndex = placeAfter ? adjustedTarget + 1 : adjustedTarget
        guard destinationIndex != sourceIndex else { return }

        let moved = children.remove(at: sourceIndex)
        children.insert(moved, at: destinationIndex)
        var nodes = current.nodes
        nodes[folderIndex] = .folder(id: fid, name: fname, children: children)
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {}
    }

    /// Explicitly dissolve a folder: release all its children back to the root, in place.
    func dissolveFolder(_ folderID: String) {
        guard let current = layout,
              let folderIndex = rootIndexByID[folderID],
              case .folder(_, _, let children) = current.nodes[folderIndex]
        else { return }
        var nodes = current.nodes
        if children.isEmpty {
            nodes.remove(at: folderIndex)
        } else if children.count == 1 {
            nodes[folderIndex] = .app(children[0])
        } else {
            nodes.replaceSubrange(folderIndex...folderIndex, with: children.map(LaunchpadLayoutNode.app))
        }
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            self.rootIndexByID.removeValue(forKey: folderID)
            if children.count == 1 {
                self.rootIndexByID[children[0].id] = folderIndex
            } else if folderIndex < nodes.count {
                self.reindexRootIDs(in: nodes, range: folderIndex...(nodes.count - 1))
            }
        }
    }

    // MARK: - Loading

    private static func loadLayout(
        from storage: PluginStorage,
        decoder: JSONDecoder,
        logger: Logger
    ) -> (layout: LaunchpadLayout, index: LayoutIndex)? {
        guard let raw = storage.object(forKey: Keys.customLayout) else { return nil }
        guard let data = raw as? Data else {
            logger.warning("Custom layout storage entry has unexpected type; falling back to alphabetical order.")
            return nil
        }
        guard data.count <= maximumPersistedBytes else {
            logger.warning("Custom layout payload exceeds maximum size; falling back to alphabetical order.")
            return nil
        }
        guard let decoded = try? decoder.decode(LaunchpadLayout.self, from: data) else {
            logger.warning("Failed to decode custom layout; falling back to alphabetical order.")
            return nil
        }
        // Exact-version match only. Older formats never shipped; a NEWER version (downgraded app)
        // may carry fields this build's Codable silently drops — loading it and re-stamping the
        // future version onto v2-shaped data on the next save would corrupt it for the newer build.
        guard decoded.version == LaunchpadLayout.currentVersion else {
            logger.warning(
                "Custom layout version \(decoded.version, privacy: .public) != supported \(LaunchpadLayout.currentVersion, privacy: .public); falling back to alphabetical order."
            )
            return nil
        }
        guard let index = buildValidatedIndex(for: decoded) else {
            logger.warning("Custom layout failed semantic validation; falling back to alphabetical order.")
            return nil
        }
        return (decoded, index)
    }

    /// Empty folders stay valid because the reconcile tolerance window keeps them around deliberately.
    static func isSemanticallyValid(_ layout: LaunchpadLayout) -> Bool {
        var seenIDs = Set<String>(minimumCapacity: layout.nodes.count)
        for node in layout.nodes {
            switch node {
            case .app(let ref):
                guard !ref.id.isEmpty, seenIDs.insert(ref.id).inserted else { return false }
            case .folder(let id, _, let children):
                guard !id.isEmpty, seenIDs.insert(id).inserted else { return false }
                for child in children {
                    guard !child.id.isEmpty, seenIDs.insert(child.id).inserted else { return false }
                }
            }
        }
        return true
    }

    private static func buildValidatedIndex(for layout: LaunchpadLayout) -> LayoutIndex? {
        var rootIndexByID = Dictionary<String, Int>(minimumCapacity: layout.nodes.count)
        var appIDs = Set<String>(minimumCapacity: layout.nodes.count)
        for (index, node) in layout.nodes.enumerated() {
            switch node {
            case .app(let ref):
                guard !ref.id.isEmpty,
                      rootIndexByID.updateValue(index, forKey: ref.id) == nil,
                      appIDs.insert(ref.id).inserted
                else { return nil }
            case .folder(let id, _, let children):
                guard !id.isEmpty,
                      !appIDs.contains(id),
                      rootIndexByID.updateValue(index, forKey: id) == nil
                else { return nil }
                for child in children {
                    guard !child.id.isEmpty,
                          rootIndexByID[child.id] == nil,
                          appIDs.insert(child.id).inserted
                    else { return nil }
                }
            }
        }
        return LayoutIndex(rootIndexByID: rootIndexByID, appIDs: appIDs)
    }

    // MARK: - Mutation

    private func reorder(id: String, relativeTo targetID: String, placeAfter: Bool) {
        guard let current = layout,
              id != targetID,
              let sourceIndex = rootIndexByID[id]
        else { return }

        let destinationIndex: Int
        if let rawTargetIndex = rootIndexByID[targetID] {
            let adjustedTarget = rawTargetIndex > sourceIndex ? rawTargetIndex - 1 : rawTargetIndex
            destinationIndex = placeAfter ? adjustedTarget + 1 : adjustedTarget
        } else {
            // Target not in the layout yet (e.g. a freshly-installed app rendered at the tail
            // but not yet persisted) → fall back to appending at the end.
            destinationIndex = current.nodes.count - 1
        }

        guard destinationIndex != sourceIndex else { return }

        var nodes = current.nodes
        let moved = nodes.remove(at: sourceIndex)
        nodes.insert(moved, at: destinationIndex)
        let lo = min(sourceIndex, destinationIndex)
        let hi = max(sourceIndex, destinationIndex)
        commitMutation(LaunchpadLayout(version: current.version, nodes: nodes)) {
            self.reindexRootIDs(in: nodes, range: lo...hi)
        }
    }

    private func reindexRootIDs(in nodes: [LaunchpadLayoutNode], range: ClosedRange<Int>) {
        for index in range {
            rootIndexByID[nodes[index].rootID] = index
        }
    }

    var onPersistentPreferencesChange: (() -> Void)?

    func reloadCommittedSnapshot() {
        _ = portableStore.recover()
        let loaded = Self.loadLayout(from: storage, decoder: decoder, logger: logger)
        layout = loaded?.layout
        rootIndexByID = loaded?.index.rootIndexByID ?? [:]
        appIDs = loaded?.index.appIDs ?? []
    }

    private func commitMutation(_ newLayout: LaunchpadLayout, updateIndex: () -> Void) {
        guard let data = try? encoder.encode(newLayout) else { return }
        pendingPayload.data = data
        let committed = portableStore.commit([Keys.customLayout: .data(data)])
        pendingPayload.data = nil
        guard committed else { return }
        layout = newLayout
        updateIndex()
        onPersistentPreferencesChange?()
    }
}
