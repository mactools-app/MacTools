import Combine
import Foundation

@MainActor
final class SavedScriptsExecutionStore: ObservableObject {
    static let maximumRetainedCompletedRecords = 16

    @Published private(set) var recordsByScriptID: [UUID: SavedScriptRunRecord] = [:]
    @Published var selectedScriptID: UUID?

    private let maximumRetainedCompletedRecords: Int

    init(maximumRetainedCompletedRecords: Int = SavedScriptsExecutionStore.maximumRetainedCompletedRecords) {
        self.maximumRetainedCompletedRecords = max(1, maximumRetainedCompletedRecords)
    }

    func record(for scriptID: UUID) -> SavedScriptRunRecord? {
        recordsByScriptID[scriptID]
    }

    func isRunning(_ scriptID: UUID) -> Bool {
        recordsByScriptID[scriptID]?.status == .running
    }

    var isRunningAnyScript: Bool {
        recordsByScriptID.values.contains { $0.status == .running }
    }

    var mostRecentRecord: SavedScriptRunRecord? {
        guard let selectedScriptID else { return nil }
        return recordsByScriptID[selectedScriptID]
    }

    @discardableResult
    func begin(_ script: SavedScript, now: Date = .now) -> UUID {
        let runID = UUID()
        recordsByScriptID[script.id] = SavedScriptRunRecord(
            id: runID,
            scriptID: script.id,
            scriptName: script.name,
            startedAt: now,
            finishedAt: nil,
            status: .running,
            exitCode: nil,
            standardOutput: "",
            standardError: "",
            message: nil,
            outputWasTruncated: false
        )
        selectedScriptID = script.id
        return runID
    }

    func finish(
        scriptID: UUID,
        runID: UUID,
        status: SavedScriptRunStatus,
        result: SavedScriptProcessResult? = nil,
        message: String? = nil,
        now: Date = .now
    ) {
        guard var record = recordsByScriptID[scriptID], record.id == runID else { return }
        record.finishedAt = now
        record.status = status
        record.exitCode = result?.exitCode
        record.standardOutput = result?.standardOutput ?? ""
        record.standardError = result?.standardError ?? ""
        record.message = message
        record.outputWasTruncated = result?.outputWasTruncated ?? false
        recordsByScriptID[scriptID] = record
        selectedScriptID = scriptID
        pruneCompletedRecordsIfNeeded()
    }

    @discardableResult
    func updateScriptName(_ name: String, for scriptID: UUID) -> Bool {
        guard var record = recordsByScriptID[scriptID], record.scriptName != name else {
            return false
        }
        record.scriptName = name
        recordsByScriptID[scriptID] = record
        return true
    }

    @discardableResult
    func removeRecord(for scriptID: UUID) -> Bool {
        let removed = recordsByScriptID.removeValue(forKey: scriptID) != nil
        let clearedSelection = selectedScriptID == scriptID
        if clearedSelection { selectedScriptID = nil }
        return removed || clearedSelection
    }

    @discardableResult
    func pruneRecords(keeping validScriptIDs: Set<UUID>) -> Bool {
        var didChange = false
        let staleIDs = recordsByScriptID.keys.filter { !validScriptIDs.contains($0) }
        for scriptID in staleIDs {
            recordsByScriptID.removeValue(forKey: scriptID)
            didChange = true
        }
        if let selectedScriptID, !validScriptIDs.contains(selectedScriptID) {
            self.selectedScriptID = nil
            didChange = true
        }
        return didChange
    }

    private func pruneCompletedRecordsIfNeeded() {
        var completedCount = 0
        var evictable: [SavedScriptRunRecord] = []

        for record in recordsByScriptID.values where record.status != .running {
            completedCount += 1
            if record.scriptID != selectedScriptID {
                evictable.append(record)
            }
        }

        let excess = completedCount - maximumRetainedCompletedRecords
        guard excess > 0 else { return }

        let toRemove = evictable
            .sorted { lhs, rhs in
                let lhsDate = lhs.finishedAt ?? lhs.startedAt
                let rhsDate = rhs.finishedAt ?? rhs.startedAt
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .prefix(excess)

        for record in toRemove {
            recordsByScriptID.removeValue(forKey: record.scriptID)
        }
    }
}
