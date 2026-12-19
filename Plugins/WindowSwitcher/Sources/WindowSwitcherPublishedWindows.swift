import AppKit
import ApplicationServices

/// One publication transaction owns row identities. Readers never modify this
/// state, and selection, actions, and recency all consume the same published IDs.
@MainActor
struct WindowSwitcherPublishedWindows {
    struct CompleteWindowList {
        let startedAt: ContinuousClock.Instant
        var windowNumbers: Set<CGWindowID>
        var windowServerNumbersAtEmptyRead: Set<CGWindowID>?
        var firstOmissions: [CGWindowID: ContinuousClock.Instant] = [:]

        var excludedWindowNumbers: Set<CGWindowID> {
            windowServerNumbersAtEmptyRead?.subtracting(windowNumbers) ?? []
        }

        init(startedAt: ContinuousClock.Instant, windowNumbers: Set<CGWindowID>,
             windowServerNumbersAtEmptyRead: Set<CGWindowID>? = nil, previous: Self? = nil) {
            self.startedAt = startedAt
            self.windowNumbers = windowNumbers
            self.windowServerNumbersAtEmptyRead = windowServerNumbersAtEmptyRead
            // While AX still lists siblings, a capture between coalesced reads
            // can confirm an omitted window. An empty list is fresh evidence
            // that the last window closed and needs its own confirmation.
            guard windowServerNumbersAtEmptyRead == nil, let previous else { return }
            firstOmissions = previous.firstOmissions.filter { !windowNumbers.contains($0.key) }
            for number in previous.windowNumbers where !windowNumbers.contains(number) {
                firstOmissions[number] = startedAt
            }
        }
    }

    private struct RetainedWindow {
        var awaitingConfirmationSince: ContinuousClock.Instant?
        let previousAX: AXUIElement?
    }

    private(set) var entries: [WindowSwitcherAppEntry] = []
    private(set) var knownWindowIDs: [pid_t: [CGWindowID: String]] = [:]
    var recency = WindowSwitcherRecency()
    private var confirmedAXWindowNumbers: [pid_t: Set<CGWindowID>] = [:]
    private var axAliases: [pid_t: [String: String]] = [:]
    private var retainedWindows: [pid_t: [CGWindowID: RetainedWindow]] = [:]

    func retainedAXElement(for entry: WindowSwitcherAppEntry) -> AXUIElement? {
        guard let number = entry.windowNumber else { return nil }
        return retainedWindows[entry.processIdentifier]?[number]?.previousAX
    }

    func needsSpaceConfirmation(in recordsByHost: [pid_t: [WindowSwitcherWindowRecord]],
                                capturedAt: ContinuousClock.Instant) -> Bool {
        // A window can move directly to another Space. Only recheck a pending
        // window if this capture started too early to confirm its new placement.
        retainedWindows.contains { pid, windows in
            recordsByHost[pid, default: []].contains { record in
                guard record.isOnActiveSpace == false,
                      let omittedAt = windows[record.windowNumber]?.awaitingConfirmationSince else { return false }
                return capturedAt < omittedAt
            }
        }
    }

    func hasNewPendingWindowEvidence(from previousCapture: ContinuousClock.Instant?, to capture: ContinuousClock.Instant) -> Bool {
        retainedWindows.values.contains { windows in
            windows.values.contains { window in
                guard let omittedAt = window.awaitingConfirmationSince else { return false }
                return capture >= omittedAt && previousCapture.map { $0 < omittedAt } != false
            }
        }
    }

    mutating func removeProcess(_ pid: pid_t) {
        knownWindowIDs.removeValue(forKey: pid)
        axAliases.removeValue(forKey: pid)
        confirmedAXWindowNumbers.removeValue(forKey: pid)
        retainedWindows.removeValue(forKey: pid)
        entries.removeAll { $0.processIdentifier == pid }
    }

    mutating func update(snapshots: [pid_t: [WindowSwitcherAppEntry]], records: [WindowSwitcherWindowRecord],
                         recordsAreFresh: Bool, localEntries: [WindowSwitcherAppEntry] = [],
                         helperProcessIdentifiers: [pid_t: Set<pid_t>] = [:],
                         excludedFallbackNumbers: [pid_t: Set<CGWindowID>] = [:],
                         completeWindowLists: [pid_t: CompleteWindowList] = [:],
                         recordsStartedAt: ContinuousClock.Instant? = nil,
                         displayContext: (CGRect) -> (id: UInt32, name: String)? = { _ in nil }) {
        for pid in Set(knownWindowIDs.keys).union(axAliases.keys) where snapshots[pid] == nil {
            removeProcess(pid)
        }
        var published: [WindowSwitcherAppEntry] = []
        var claimedWindowNumbers = Set<CGWindowID>()
        for pid in snapshots.keys.sorted() {
            let raw = snapshots[pid] ?? []
            let helpers = helperProcessIdentifiers[pid] ?? []
            let processRecords = records.filter { $0.processIdentifier == pid || helpers.contains($0.processIdentifier) }
            var priorRetained = retainedWindows[pid] ?? [:]
            let completeList = completeWindowLists[pid]
            // A continuously observed AX replacement is a new lifetime even if
            // WindowServer immediately reuses its number. Fallback-to-AX discovery
            // retains its public ID across legitimate Space transitions. A retained
            // row keeps its last AX handle even after its new Space is confirmed.
            var previousAX = Dictionary(entries.filter { $0.processIdentifier == pid && $0.windowElement != nil && $0.windowNumber != nil }
                .map { ($0.windowNumber!, $0) }, uniquingKeysWith: { first, _ in first })
            // An AX handle establishes presence even when its metadata is
            // incomplete. Only a successful read can confirm a future fallback.
            var presentAXNumbers = Set<CGWindowID>()
            var verifiedAXNumbers = Set<CGWindowID>()
            for entry in raw {
                guard let number = entry.windowNumber, let element = entry.windowElement else { continue }
                presentAXNumbers.insert(number)
                if !entry.metadataUnavailable { verifiedAXNumbers.insert(number) }
                guard let oldElement = priorRetained[number]?.previousAX ?? previousAX[number]?.windowElement,
                      !CFEqual(oldElement, element) else { continue }
                knownWindowIDs[pid]?.removeValue(forKey: number)
                confirmedAXWindowNumbers[pid]?.remove(number)
                priorRetained.removeValue(forKey: number)
                previousAX.removeValue(forKey: number)
            }
            let previousAliases = axAliases[pid] ?? [:]
            let normalized = raw.map { entry in
                var entry = entry
                if entry.windowElement != nil {
                    let workerID = entry.workerWindowID ?? entry.id
                    entry.workerWindowID = workerID
                    entry.id = previousAliases[workerID] ?? entry.id
                }
                return entry
            }
            confirmedAXWindowNumbers[pid, default: []].formUnion(verifiedAXNumbers)
            var retained: [CGWindowID: RetainedWindow] = [:]
            var unconfirmed = Set<CGWindowID>()
            for record in processRecords {
                let number = record.windowNumber
                guard !presentAXNumbers.contains(number) else { continue }
                let priorAX = previousAX[number]?.windowElement
                var window = priorRetained[number] ?? priorAX.map { RetainedWindow(awaitingConfirmationSince: nil, previousAX: $0) }
                if completeList?.windowNumbers.contains(number) == true {
                    window?.awaitingConfirmationSince = nil
                } else if let completeList, window?.previousAX != nil, record.hasSpace == false,
                          record.isOnScreen == nil, record.isOnActiveSpace == nil {
                    // While the window is between Spaces, repeated AX omissions must
                    // not invalidate a capture in flight. An empty list can mean closure.
                    if window?.awaitingConfirmationSince == nil || completeList.windowServerNumbersAtEmptyRead != nil {
                        window?.awaitingConfirmationSince = completeList.firstOmissions[number] ?? completeList.startedAt
                    }
                } else if let omittedAt = window?.awaitingConfirmationSince {
                    let placementIsKnown = record.isOnScreen == true || record.hasSpace != nil || record.isOnActiveSpace != nil
                    if recordsAreFresh, recordsStartedAt.map({ $0 >= omittedAt }) == true, placementIsKnown {
                        window?.awaitingConfirmationSince = nil
                    }
                } else if priorAX != nil, let completeList, let recordsStartedAt,
                          confirmedAXWindowNumbers[pid]?.contains(number) == true,
                          record.isOnActiveSpace != false, record.isOnScreen ?? (record.isOnActiveSpace == true) {
                    // Only losing a live AX row starts a wait. Repeated omissions
                    // must leave a WindowServer-confirmed fallback available.
                    let omittedAt = completeList.firstOmissions[number] ?? completeList.startedAt
                    if omittedAt > recordsStartedAt { window?.awaitingConfirmationSince = omittedAt }
                }
                retained[number] = window
                if window?.awaitingConfirmationSince != nil { unconfirmed.insert(number) }
            }
            // Carry complete evidence across incomplete reads and let later
            // WindowServer candidates pass the usual checks.
            let excludedWindowNumbers = recordsAreFresh ? completeList?.excludedWindowNumbers ?? [] : []
            let merged = WindowSwitcherAppCatalog.mergeAllSpacesEntries(normalized, records: processRecords,
                knownWindowIDs: knownWindowIDs[pid] ?? [:],
                confirmedAXWindowNumbers: confirmedAXWindowNumbers[pid] ?? [],
                windowNumbersExcludedByEmptyAXList: excludedWindowNumbers,
                helperProcessIdentifiers: helpers, unconfirmedWindowNumbers: unconfirmed,
                excludedFallbackNumbers: excludedFallbackNumbers[pid] ?? [])
            var nextAliases: [String: String] = [:]
            var publishedRetained: [CGWindowID: RetainedWindow] = [:]
            var seenIDs = Set<String>()
            for var entry in merged {
                guard entry.isWindowEntry, seenIDs.insert(entry.id).inserted else { continue }
                entry.previewProcessIdentifiers = helpers
                    .union([entry.processIdentifier, entry.owningProcessIdentifier])
                if let number = entry.windowNumber, !claimedWindowNumbers.insert(number).inserted { continue }
                // Register CG-only rows too, before later AX discovery can give
                // the same window a different public identity.
                if let number = entry.windowNumber {
                    knownWindowIDs[pid, default: [:]][number] = entry.id
                    if entry.windowElement == nil {
                        entry.isAwaitingWindowConfirmation = unconfirmed.contains(number)
                        publishedRetained[number] = retained[number]
                    }
                }
                if let workerID = entry.workerWindowID { nextAliases[workerID] = entry.id }
                if entry.windowElement == nil && entry.isWindowEntry && !recordsAreFresh {
                    entry.metadataUnavailable = true
                }
                if entry.displayID == nil, let display = displayContext(entry.bounds) {
                    entry.displayID = display.id
                    entry.displayNameContext = display.name
                }
                published.append(entry)
            }
            axAliases[pid] = nextAliases
            retainedWindows[pid] = publishedRetained.isEmpty ? nil : publishedRetained
            // A failed CG read cannot establish closure. Even a successful read
            // must not discard an ID independently confirmed by live AX data.
            if recordsAreFresh {
                let liveNumbers = Set(processRecords.map(\.windowNumber)).union(raw.compactMap(\.windowNumber))
                knownWindowIDs[pid] = knownWindowIDs[pid]?.filter { liveNumbers.contains($0.key) }
                confirmedAXWindowNumbers[pid]?.formIntersection(liveNumbers)
            }
        }
        entries = published + localEntries
        recency.retain(Set(entries.map(\.id)))
    }
}
