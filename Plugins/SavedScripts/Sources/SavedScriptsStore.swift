import Combine
import Foundation
import MacToolsPluginKit

@MainActor
final class SavedScriptsStore: ObservableObject {
    private struct Envelope: Codable {
        let formatVersion: Int
        let scripts: [SavedScript]
    }

    static let currentFormatVersion = 1
    static let maximumScriptCount = 32
    static let maximumPayloadByteCount = 1 * 1_024 * 1_024
    private static let storageKey = "library.v1"

    @Published private(set) var scripts: [SavedScript] = []
    private(set) var scriptsByID: [UUID: SavedScript] = [:]
    @Published private(set) var loadError: String?
    private(set) var revision: UInt64 = 0

    var onMutation: (() -> Void)?

    private var indicesByID: [UUID: Int] = [:]
    private let storage: any PluginStorage
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(storage: any PluginStorage) {
        self.storage = storage
        reload()
    }

    func script(id: UUID) -> SavedScript? {
        scriptsByID[id]
    }

    func filteredScripts(
        query: String,
        kind: SavedScriptKind? = nil,
        kindTitle: (SavedScriptKind) -> String
    ) -> [SavedScript] {
        let candidates = kind.map { targetKind in
            scripts.filter { $0.kind == targetKind }
        } ?? scripts

        let tokens = query
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return candidates }

        var metadataMatches: [SavedScript] = []
        var sourceMatches: [SavedScript] = []
        metadataMatches.reserveCapacity(candidates.count)

        for script in candidates {
            let localizedKind = kindTitle(script.kind)
            let abbreviatedDirectory = script.workingDirectory.isEmpty
                ? ""
                : (script.workingDirectory as NSString).abbreviatingWithTildeInPath

            var matchedAll = true
            var usedSourceFallback = false

            for token in tokens {
                let matchesMetadata =
                    script.name.localizedStandardContains(token)
                    || localizedKind.localizedStandardContains(token)
                    || script.kind.rawValue.localizedStandardContains(token)
                    || (!script.workingDirectory.isEmpty && (
                        script.workingDirectory.localizedStandardContains(token)
                        || abbreviatedDirectory.localizedStandardContains(token)
                    ))
                if matchesMetadata {
                    continue
                }
                if script.source.localizedStandardContains(token) {
                    usedSourceFallback = true
                    continue
                }
                matchedAll = false
                break
            }

            guard matchedAll else { continue }
            if usedSourceFallback {
                sourceMatches.append(script)
            } else {
                metadataMatches.append(script)
            }
        }

        return metadataMatches + sourceMatches
    }

    @discardableResult
    func save(_ candidate: SavedScript) -> Result<SavedScript, Error> {
        let previousScripts = scripts
        let previousLoadError = loadError
        do {
            guard loadError == nil else {
                throw SavedScriptValidationError.recoveryRequired
            }
            let normalized = try candidate.normalized()
            var updated = scripts
            if let index = indicesByID[normalized.id] {
                let existing = updated[index]
                var candidateAtStoredRevision = normalized
                candidateAtStoredRevision.updatedAt = existing.updatedAt
                if candidateAtStoredRevision == existing {
                    return .success(existing)
                }
                if existing.name == normalized.name {
                    updated[index] = normalized
                } else {
                    updated.remove(at: index)
                    let targetIndex = Self.insertionIndex(for: normalized, in: updated)
                    updated.insert(normalized, at: targetIndex)
                }
            } else {
                guard updated.count < Self.maximumScriptCount else {
                    throw SavedScriptValidationError.tooManyScripts
                }
                let targetIndex = Self.insertionIndex(for: normalized, in: updated)
                updated.insert(normalized, at: targetIndex)
            }
            try persist(updated)
            apply(scripts: updated, loadError: nil)
            recordMutation()
            return .success(normalized)
        } catch {
            recordMutationIfStateChanged(
                previousScripts: previousScripts,
                previousLoadError: previousLoadError
            )
            return .failure(error)
        }
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        guard loadError == nil, let index = indicesByID[id] else { return false }
        let previousScripts = scripts
        let previousLoadError = loadError
        var updated = scripts
        updated.remove(at: index)
        do {
            try persist(updated)
            apply(scripts: updated, loadError: nil)
            recordMutation()
            return true
        } catch {
            recordMutationIfStateChanged(
                previousScripts: previousScripts,
                previousLoadError: previousLoadError
            )
            return false
        }
    }

    func duplicate(id: UUID, copySuffix: String) -> Result<SavedScript, Error> {
        guard loadError == nil else {
            return .failure(SavedScriptValidationError.recoveryRequired)
        }
        guard var copy = script(id: id) else {
            return .failure(SavedScriptValidationError.emptySource)
        }
        copy = SavedScript(
            name: "\(copy.name) \(copySuffix)",
            kind: copy.kind,
            source: copy.source,
            workingDirectory: copy.workingDirectory,
            timeoutSeconds: copy.timeoutSeconds,
            confirmOutsideManager: copy.confirmOutsideManager,
            allowExternalInvocation: copy.allowExternalInvocation,
            includeSourceInBackup: copy.includeSourceInBackup
        )
        return save(copy)
    }

    func portableBackup() -> Data? {
        guard loadError == nil else { return nil }
        let portableScripts = scripts
            .filter(\.includeSourceInBackup)
            .map { $0.portableCopy() }
        return try? encode(portableScripts)
    }

    func actionIDs(inPortableBackup data: Data) -> [String]? {
        guard data.count <= Self.maximumPayloadByteCount,
              let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.formatVersion == Self.currentFormatVersion,
              let decoded = try? validated(envelope.scripts) else {
            return nil
        }
        return decoded.map(\.actionID)
    }

    @discardableResult
    func restorePortableBackup(_ data: Data) -> Bool {
        guard data.count <= Self.maximumPayloadByteCount,
              let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.formatVersion == Self.currentFormatVersion,
              let restored = try? validated(
                  envelope.scripts.map { $0.hardenedAfterPortableRestore() }
              ) else {
            return false
        }

        let updated = restored.sorted(by: Self.scriptOrder)
        guard updated.count <= Self.maximumScriptCount else { return false }
        guard updated != scripts || loadError != nil else { return true }
        let previousScripts = scripts
        let previousLoadError = loadError
        do {
            try persist(updated)
            apply(scripts: updated, loadError: nil)
            recordMutation()
            return true
        } catch {
            recordMutationIfStateChanged(
                previousScripts: previousScripts,
                previousLoadError: previousLoadError
            )
            return false
        }
    }

    private func apply(scripts updatedScripts: [SavedScript], loadError updatedLoadError: String?) {
        scripts = updatedScripts
        var byID: [UUID: SavedScript] = [:]
        var indexMap: [UUID: Int] = [:]
        byID.reserveCapacity(updatedScripts.count)
        indexMap.reserveCapacity(updatedScripts.count)
        for (index, script) in updatedScripts.enumerated() {
            byID[script.id] = script
            indexMap[script.id] = index
        }
        scriptsByID = byID
        indicesByID = indexMap
        loadError = updatedLoadError
    }

    private func recordMutation() {
        revision &+= 1
        onMutation?()
    }

    private func recordMutationIfStateChanged(
        previousScripts: [SavedScript],
        previousLoadError: String?
    ) {
        guard scripts != previousScripts || loadError != previousLoadError else { return }
        recordMutation()
    }

    private func reload() {
        guard let rawValue = storage.object(forKey: Self.storageKey) else {
            apply(scripts: [], loadError: nil)
            return
        }
        guard let data = rawValue as? Data else {
            apply(scripts: [], loadError: "invalid-saved-scripts-library")
            return
        }
        guard data.count <= Self.maximumPayloadByteCount,
              let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.formatVersion == Self.currentFormatVersion,
              let loaded = try? validated(envelope.scripts) else {
            apply(scripts: [], loadError: "invalid-saved-scripts-library")
            return
        }
        apply(scripts: loaded.sorted(by: Self.scriptOrder), loadError: nil)
    }

    private func persist(_ scripts: [SavedScript]) throws {
        let data = try encode(try validated(scripts))
        let previousRawValue = storage.object(forKey: Self.storageKey)
        storage.set(data, forKey: Self.storageKey)
        guard storage.data(forKey: Self.storageKey) == data else {
            if !restore(previousRawValue) {
                reload()
            }
            throw SavedScriptValidationError.persistenceFailed
        }
    }

    private func restore(_ value: Any?) -> Bool {
        if let value {
            storage.set(value, forKey: Self.storageKey)
        } else {
            storage.removeObject(forKey: Self.storageKey)
        }
        return valuesMatch(storage.object(forKey: Self.storageKey), value)
    }

    private func valuesMatch(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs as NSObject, rhs as NSObject):
            return lhs.isEqual(rhs)
        default:
            return false
        }
    }

    private func encode(_ scripts: [SavedScript]) throws -> Data {
        let data = try encoder.encode(
            Envelope(formatVersion: Self.currentFormatVersion, scripts: scripts)
        )
        guard data.count <= Self.maximumPayloadByteCount else {
            throw SavedScriptValidationError.payloadTooLarge
        }
        return data
    }

    private func validated(_ scripts: [SavedScript]) throws -> [SavedScript] {
        guard scripts.count <= Self.maximumScriptCount else {
            throw SavedScriptValidationError.tooManyScripts
        }
        var ids = Set<UUID>()
        return try scripts.map { script in
            guard ids.insert(script.id).inserted else {
                throw SavedScriptValidationError.duplicateID
            }
            return try script.normalized(now: script.updatedAt)
        }
    }

    private static func insertionIndex(
        for candidate: SavedScript,
        in sortedScripts: [SavedScript]
    ) -> Int {
        var low = 0
        var high = sortedScripts.count
        while low < high {
            let mid = low + (high - low) / 2
            if scriptOrder(sortedScripts[mid], candidate) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func scriptOrder(_ lhs: SavedScript, _ rhs: SavedScript) -> Bool {
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        return comparison == .orderedSame
            ? lhs.id.uuidString < rhs.id.uuidString
            : comparison == .orderedAscending
    }
}
