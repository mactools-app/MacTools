import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Darwin

struct WindowSwitcherWindowRecord: Equatable, Sendable {
    static let minimumWindowSize = CGSize(width: 80, height: 60)

    private static let windowNumberKey = kCGWindowNumber as String
    private static let ownerPIDKey = kCGWindowOwnerPID as String
    private static let layerKey = kCGWindowLayer as String
    private static let alphaKey = kCGWindowAlpha as String
    private static let boundsKey = kCGWindowBounds as String
    private static let nameKey = kCGWindowName as String
    private static let isOnscreenKey = kCGWindowIsOnscreen as String

    private static let cfBooleanTypeID = CFBooleanGetTypeID()
    private static let cfDictionaryTypeID = CFDictionaryGetTypeID()
    private static let cfNumberTypeID = CFNumberGetTypeID()
    private static let cfStringTypeID = CFStringGetTypeID()

    let windowNumber: CGWindowID
    let processIdentifier: pid_t
    let title: String
    let isOnScreen: Bool?
    let bounds: CGRect
    var hasSpace: Bool? = nil
    // Core Graphics can omit names without Screen Recording permission.
    // Absence is not evidence of an empty title.
    var titleIsAvailable = true
    var isOnActiveSpace: Bool? = nil
    var isOnFullscreenSpace: Bool? = nil

    static func parse(_ windowInfo: [[String: Any]]) -> [Self] {
        guard !windowInfo.isEmpty else { return [] }
        let initialCapacity = min(windowInfo.count, 64)
        var seenWindowNumbers = Set<CGWindowID>(minimumCapacity: initialCapacity)
        var records: [WindowSwitcherWindowRecord] = []
        records.reserveCapacity(initialCapacity)

        for item in windowInfo {
            guard number(in: item, forKey: Self.layerKey) == 0,
                  let alpha = numericValue(in: item, forKey: Self.alphaKey),
                  alpha > 0,
                  alpha <= 1,
                  let windowNumber = number(in: item, forKey: Self.windowNumberKey),
                  windowNumber > 0,
                  let processIdentifier = processIdentifier(in: item),
                  let bounds = rect(in: item[Self.boundsKey]),
                  bounds.width >= minimumWindowSize.width,
                  bounds.height >= minimumWindowSize.height
            else {
                continue
            }

            guard seenWindowNumbers.insert(windowNumber).inserted else {
                continue
            }

            let rawTitle = item[Self.nameKey]
            records.append(
                WindowSwitcherWindowRecord(
                    windowNumber: windowNumber,
                    processIdentifier: processIdentifier,
                    title: rawTitle as? String ?? "",
                    isOnScreen: boolean(in: item, forKey: Self.isOnscreenKey),
                    bounds: bounds,
                    titleIsAvailable: rawTitle != nil
                )
            )
        }

        return records
    }

    static func parse(_ windowInfo: CFArray) -> [Self] {
        let count = CFArrayGetCount(windowInfo)
        guard count > 0 else { return [] }

        let initialCapacity = min(count, 64)
        var seenWindowNumbers = Set<CGWindowID>(minimumCapacity: initialCapacity)
        var records: [WindowSwitcherWindowRecord] = []
        records.reserveCapacity(initialCapacity)

        let layerKeyPtr = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
        let alphaKeyPtr = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
        let numberKeyPtr = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
        let ownerPIDKeyPtr = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let boundsKeyPtr = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let nameKeyPtr = Unmanaged.passUnretained(kCGWindowName).toOpaque()
        let isOnscreenKeyPtr = Unmanaged.passUnretained(kCGWindowIsOnscreen).toOpaque()

        for index in 0..<count {
            guard let rawItem = CFArrayGetValueAtIndex(windowInfo, index) else { continue }
            let itemRef = Unmanaged<CFTypeRef>.fromOpaque(rawItem).takeUnretainedValue()
            guard CFGetTypeID(itemRef) == Self.cfDictionaryTypeID else { continue }
            let dictionary = Unmanaged<CFDictionary>.fromOpaque(rawItem).takeUnretainedValue()

            guard cfIntegerValue(in: dictionary, key: layerKeyPtr, min: 0, max: 0) != nil,
                  let alpha = cfNumericValue(in: dictionary, key: alphaKeyPtr),
                  alpha > 0,
                  alpha <= 1,
                  let rawWindowNumber = cfIntegerValue(in: dictionary, key: numberKeyPtr, min: 1, max: Int64(UInt32.max)),
                  let rawProcessIdentifier = cfIntegerValue(in: dictionary, key: ownerPIDKeyPtr, min: 1, max: Int64(pid_t.max)),
                  let bounds = cfRect(in: dictionary, key: boundsKeyPtr),
                  bounds.width >= minimumWindowSize.width,
                  bounds.height >= minimumWindowSize.height
            else {
                continue
            }

            let windowNumber = CGWindowID(rawWindowNumber)
            guard seenWindowNumbers.insert(windowNumber).inserted else {
                continue
            }

            let rawTitle = CFDictionaryGetValue(dictionary, nameKeyPtr)
            let title: String
            if let rawTitle {
                let titleRef = Unmanaged<CFTypeRef>.fromOpaque(rawTitle).takeUnretainedValue()
                if CFGetTypeID(titleRef) == Self.cfStringTypeID {
                    title = Unmanaged<CFString>.fromOpaque(rawTitle).takeUnretainedValue() as String
                } else {
                    title = ""
                }
            } else {
                title = ""
            }

            records.append(
                WindowSwitcherWindowRecord(
                    windowNumber: windowNumber,
                    processIdentifier: pid_t(rawProcessIdentifier),
                    title: title,
                    isOnScreen: cfBooleanValue(in: dictionary, key: isOnscreenKeyPtr),
                    bounds: bounds,
                    titleIsAvailable: rawTitle != nil
                )
            )
        }

        return records
    }

    private static func number(in item: [String: Any], forKey key: String) -> UInt32? {
        guard let rawValue = numericValue(in: item, forKey: key),
              rawValue.rounded() == rawValue,
              rawValue >= 0,
              rawValue <= Double(UInt32.max)
        else {
            return nil
        }

        return UInt32(rawValue)
    }

    private static func boolean(in item: [String: Any], forKey key: String) -> Bool? {
        guard let value = item[key] as? NSNumber else {
            return nil
        }

        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == Self.cfBooleanTypeID else {
            return nil
        }

        return value.boolValue
    }

    private static func numericValue(in item: [String: Any], forKey key: String) -> Double? {
        guard let value = item[key] as? NSNumber else {
            return nil
        }

        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) != Self.cfBooleanTypeID else {
            return nil
        }

        let rawValue = value.doubleValue
        guard rawValue.isFinite else {
            return nil
        }

        return rawValue
    }

    private static func processIdentifier(in item: [String: Any]) -> pid_t? {
        guard let rawValue = numericValue(in: item, forKey: Self.ownerPIDKey),
              rawValue.rounded() == rawValue,
              rawValue > 0,
              rawValue <= Double(pid_t.max)
        else {
            return nil
        }

        return pid_t(rawValue)
    }

    private static func rect(in value: Any?) -> CGRect? {
        guard let dictionary = value as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary),
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.width.isFinite,
              rect.height.isFinite
        else {
            return nil
        }

        return rect
    }

    private static func cfIntegerValue(
        in dictionary: CFDictionary,
        key: UnsafeRawPointer,
        min minimum: Int64,
        max maximum: Int64
    ) -> Int64? {
        guard let rawValue = CFDictionaryGetValue(dictionary, key) else { return nil }
        let ref = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeUnretainedValue()
        guard CFGetTypeID(ref) == Self.cfNumberTypeID else { return nil }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(rawValue).takeUnretainedValue()
        if !CFNumberIsFloatType(cfNum) {
            var intValue: Int64 = 0
            if CFNumberGetValue(cfNum, .sInt64Type, &intValue) {
                return (intValue >= minimum && intValue <= maximum) ? intValue : nil
            }
        }
        var doubleValue: Double = 0
        _ = CFNumberGetValue(cfNum, .float64Type, &doubleValue)
        guard doubleValue.isFinite, doubleValue.rounded() == doubleValue,
              doubleValue >= Double(minimum), doubleValue <= Double(maximum) else { return nil }
        return Int64(doubleValue)
    }

    private static func cfNumericValue(in dictionary: CFDictionary, key: UnsafeRawPointer) -> Double? {
        guard let rawValue = CFDictionaryGetValue(dictionary, key) else { return nil }
        let ref = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeUnretainedValue()
        guard CFGetTypeID(ref) == Self.cfNumberTypeID else { return nil }
        var doubleValue: Double = 0
        let cfNum = Unmanaged<CFNumber>.fromOpaque(rawValue).takeUnretainedValue()
        _ = CFNumberGetValue(cfNum, .float64Type, &doubleValue)
        return doubleValue.isFinite ? doubleValue : nil
    }

    private static func cfBooleanValue(in dictionary: CFDictionary, key: UnsafeRawPointer) -> Bool? {
        guard let rawValue = CFDictionaryGetValue(dictionary, key) else { return nil }
        let ref = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeUnretainedValue()
        guard CFGetTypeID(ref) == Self.cfBooleanTypeID else { return nil }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(rawValue).takeUnretainedValue())
    }

    private static func cfRect(in dictionary: CFDictionary, key: UnsafeRawPointer) -> CGRect? {
        guard let rawValue = CFDictionaryGetValue(dictionary, key) else { return nil }
        let ref = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeUnretainedValue()
        guard CFGetTypeID(ref) == Self.cfDictionaryTypeID,
              let rect = CGRect(dictionaryRepresentation: Unmanaged<CFDictionary>.fromOpaque(rawValue).takeUnretainedValue()),
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.width.isFinite,
              rect.height.isFinite
        else {
            return nil
        }
        return rect
    }
}

struct WindowSwitcherWindowRecordSnapshot: Sendable {
    let records: [WindowSwitcherWindowRecord]
    let isFresh: Bool
    var startedAt: ContinuousClock.Instant? = nil
}

/// The all-Spaces CG reader is kept separate from AX discovery and actions.
/// Slow system reads are bounded and stale data can never authorize an action.
@MainActor
final class WindowSwitcherWindowRecords {
    private static let maxWindowRecordRefreshesInFlight = 2
    private let windowRecordProvider: @Sendable () -> [WindowSwitcherWindowRecord]?
    private let windowRecordRefreshTimeout: TimeInterval
    private var windowRecords: [WindowSwitcherWindowRecord] = []
    private var windowRecordRefreshTask: Task<(records: [WindowSwitcherWindowRecord]?, startedAt: ContinuousClock.Instant), Never>?
    private var windowRecordRefreshGeneration: UInt64 = 0
    private var windowRecordRefreshInFlightCount = 0
    private var timeoutTask: Task<Void, Never>?
    private var waiters: [UInt64: CheckedContinuation<WindowSwitcherWindowRecordSnapshot, Never>] = [:]
    private var nextWaiterID: UInt64 = 0

    init(windowRecordRefreshTimeout: TimeInterval = 0.75,
         windowRecordProvider: @escaping @Sendable () -> [WindowSwitcherWindowRecord]? = {
             guard let info = CGWindowListCopyWindowInfo(
                 [.optionAll, .excludeDesktopElements], kCGNullWindowID) else { return nil }
             return WindowSwitcherSpaceMembership.classify(records: WindowSwitcherWindowRecord.parse(info))
         }) {
        self.windowRecordRefreshTimeout = windowRecordRefreshTimeout.isFinite ? max(0, windowRecordRefreshTimeout) : 0.75
        self.windowRecordProvider = windowRecordProvider
    }

    func stop() {
        windowRecordRefreshGeneration &+= 1
        windowRecordRefreshTask?.cancel()
        windowRecordRefreshTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        windowRecords.removeAll()
        finishWaiters(isFresh: false)
    }

    func windowRecordsSnapshot() async -> [WindowSwitcherWindowRecord] {
        await freshWindowRecords()
    }

    func freshRecordsForActivation() async -> [WindowSwitcherWindowRecord] {
        let snapshot = await freshWindowRecordSnapshot()
        return snapshot.isFresh && !Task.isCancelled ? snapshot.records : []
    }

    func isCurrentFallback(_ entry: WindowSwitcherAppEntry, requireSameOwner: Bool = false) async -> Bool {
        guard let windowNumber = entry.windowNumber, entry.bounds.width > 0, entry.bounds.height > 0 else {
            return false
        }
        let snapshot = await freshWindowRecordSnapshot()
        guard !Task.isCancelled, snapshot.isFresh,
              let record = currentWindowRecord(for: entry, windowNumber: windowNumber, in: snapshot.records)
        else { return false }
        return !requireSameOwner || record.processIdentifier == entry.owningProcessIdentifier
    }

    private func currentWindowRecord(
        for entry: WindowSwitcherAppEntry,
        windowNumber: CGWindowID,
        in records: [WindowSwitcherWindowRecord]
    ) -> WindowSwitcherWindowRecord? {
        guard let record = records.first(where: {
                  $0.windowNumber == windowNumber
                      && ($0.processIdentifier == entry.processIdentifier
                          || $0.processIdentifier == entry.owningProcessIdentifier)
              }),
              WindowSwitcherAppCatalog.sameBounds(record.bounds, entry.bounds)
        else {
            return nil
        }

        // A retained AX entry may refer to a just-closed surface. Only positive
        // visibility or Space evidence permits revealing it after AX omitted it.
        guard entry.windowElement == nil || record.isOnScreen == true || record.hasSpace == true else { return nil }
        // AX and WindowServer can use different titles (notably Chrome). The
        // retained AX window already supplied the exact ID; fallback-only rows
        // still require their original WindowServer title to match.
        if entry.windowElement == nil, !record.title.isEmpty,
           let expectedTitle = entry.windowTitle,
           !expectedTitle.isEmpty,
           record.title != expectedTitle {
            return nil
        }

        return record
    }

    private func refreshWindowRecords() {
        guard windowRecordRefreshTask == nil,
              windowRecordRefreshInFlightCount < Self.maxWindowRecordRefreshesInFlight
        else {
            return
        }

        windowRecordRefreshGeneration &+= 1
        let generation = windowRecordRefreshGeneration
        let provider = windowRecordProvider
        windowRecordRefreshInFlightCount += 1
        let task = Task.detached(priority: .userInitiated) {
            let startedAt = ContinuousClock.now
            return (records: provider(), startedAt: startedAt)
        }
        windowRecordRefreshTask = task
        let timeout = windowRecordRefreshTimeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            self?.abandonWindowRecordRefresh(generation: generation)
        }

        Task { @MainActor [weak self] in
            let (records, startedAt) = await task.value
            guard let self,
                  self.windowRecordRefreshInFlightCount > 0
            else {
                return
            }
            self.windowRecordRefreshInFlightCount -= 1

            guard self.windowRecordRefreshGeneration == generation else {
                return
            }

            guard self.windowRecordRefreshTask != nil else {
                return
            }

            self.windowRecordRefreshTask = nil
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            // Failure is not a successful empty scan. Retain the last snapshot
            // for presentation, but never mark it fresh enough for an action.
            if let records {
                self.windowRecords = records
            }
            self.finishWaiters(isFresh: records != nil, startedAt: records == nil ? nil : startedAt)
        }
    }

    private func freshWindowRecords() async -> [WindowSwitcherWindowRecord] {
        await freshWindowRecordSnapshot().records
    }

    func freshWindowRecordSnapshot() async -> WindowSwitcherWindowRecordSnapshot {
        guard !Task.isCancelled else { return .init(records: windowRecords, isFresh: false) }
        refreshWindowRecords()
        guard windowRecordRefreshTask != nil else {
            return WindowSwitcherWindowRecordSnapshot(records: windowRecords, isFresh: false)
        }
        nextWaiterID &+= 1
        let id = nextWaiterID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .init(records: windowRecords, isFresh: false))
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                waiters.removeValue(forKey: id)?.resume(returning: .init(records: windowRecords, isFresh: false))
            }
        }
    }

    private func abandonWindowRecordRefresh(generation: UInt64) {
        guard windowRecordRefreshGeneration == generation else {
            return
        }

        windowRecordRefreshTask?.cancel()
        windowRecordRefreshTask = nil
        windowRecordRefreshGeneration &+= 1
        timeoutTask?.cancel()
        timeoutTask = nil
        finishWaiters(isFresh: false)
    }

    private func finishWaiters(isFresh: Bool, startedAt: ContinuousClock.Instant? = nil) {
        guard !waiters.isEmpty else { return }
        let pending = waiters
        waiters.removeAll(keepingCapacity: true)
        let snapshot = WindowSwitcherWindowRecordSnapshot(records: windowRecords, isFresh: isFresh, startedAt: startedAt)
        for continuation in pending.values { continuation.resume(returning: snapshot) }
    }
}

/// Optional read-only WindowServer metadata distinguishes ordered-out utility
/// surfaces from real windows on another Space. Missing APIs/data stay unknown.
enum WindowSwitcherSpaceMembership {
    private typealias Connection = @convention(c) () -> UInt32
    private typealias CopySpaces = @convention(c) (UInt32, UInt32, CFArray) -> Unmanaged<CFArray>?
    private static let functions: (Connection, CopySpaces)? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let connection = dlsym(handle, "CGSMainConnectionID"),
              let spaces = dlsym(handle, "CGSCopySpacesForWindows") else { return nil }
        return (unsafeBitCast(connection, to: Connection.self), unsafeBitCast(spaces, to: CopySpaces.self))
    }()

    private typealias CopyDisplays = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private static let copyDisplays: CopyDisplays? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let pointer = dlsym(handle, "CGSCopyManagedDisplaySpaces") else { return nil }
        return unsafeBitCast(pointer, to: CopyDisplays.self)
    }()

    /// Query every display: the globally active Space is insufficient when
    /// displays have separate Spaces. Unknown topology preserves the fallback.
    static func isOnActiveSpace(_ window: CGWindowID) -> Bool? {
        guard let (connection, copySpaces) = functions, let copyDisplays else { return nil }
        let client = connection()
        let windowList = NSArray(object: NSNumber(value: window)) as CFArray
        guard let spacesArray = copySpaces(client, 7, windowList)?.takeRetainedValue(),
              let memberships = extractSpaceIDs(from: spacesArray),
              !memberships.isEmpty,
              let displays = copyDisplays(client)?.takeRetainedValue() as? [[String: Any]] else { return nil }
        return intersectsActiveSpaces(memberships, displays: displays)
    }

    static func intersectsActiveSpaces(_ memberships: [UInt64], displays: [[String: Any]]) -> Bool? {
        guard !memberships.isEmpty, !displays.isEmpty else { return nil }
        var unknown = false
        for display in displays {
            guard let current = display["Current Space"] as? [String: Any],
                  let id = positiveSpaceID(from: current["ManagedSpaceID"] ?? current["id64"])
            else { unknown = true; continue }
            if memberships.contains(id) { return true }
        }
        return unknown ? nil : false
    }

    struct Classification: Equatable, Sendable {
        var hasSpace: Bool? = nil
        var isOnActiveSpace: Bool? = nil
        var isOnFullscreenSpace: Bool? = nil
    }

    private enum SpaceIDSet {
        case empty
        case single(UInt64)
        case pair(UInt64, UInt64)
        case many(Set<UInt64>)

        var isEmpty: Bool {
            if case .empty = self { return true }
            return false
        }

        mutating func insert(_ id: UInt64) {
            switch self {
            case .empty:
                self = .single(id)
            case .single(let first):
                if first != id {
                    self = .pair(first, id)
                }
            case .pair(let first, let second):
                if first != id, second != id {
                    var set = Set<UInt64>(minimumCapacity: 4)
                    set.insert(first)
                    set.insert(second)
                    set.insert(id)
                    self = .many(set)
                }
            case .many(var set):
                self = .empty
                set.insert(id)
                self = .many(set)
            }
        }

        func intersects(_ memberships: [UInt64]) -> Bool {
            switch self {
            case .empty:
                return false
            case .single(let target):
                for id in memberships where id == target { return true }
                return false
            case .pair(let first, let second):
                for id in memberships where id == first || id == second { return true }
                return false
            case .many(let set):
                for id in memberships where set.contains(id) { return true }
                return false
            }
        }
    }

    private struct Topology {
        var activeIDs: SpaceIDSet = .empty
        var fullscreenIDs: SpaceIDSet = .empty
        var hasUnknownActiveSpace = false

        init(displays: [[String: Any]]?) {
            guard let displays, !displays.isEmpty else {
                hasUnknownActiveSpace = true
                return
            }
            for display in displays {
                WindowSwitcherSpaceMembership.forEachFullscreenSpaceID(in: display) {
                    fullscreenIDs.insert($0)
                }
                if let current = display["Current Space"] as? [String: Any],
                   let id = WindowSwitcherSpaceMembership.positiveSpaceID(from: current["ManagedSpaceID"] ?? current["id64"]) {
                    activeIDs.insert(id)
                } else {
                    hasUnknownActiveSpace = true
                }
            }
        }

        func classify(_ memberships: [UInt64]?) -> Classification {
            guard let memberships else { return Classification() }
            if memberships.isEmpty {
                return Classification(
                    hasSpace: false,
                    isOnActiveSpace: nil,
                    isOnFullscreenSpace: fullscreenIDs.isEmpty ? nil : false
                )
            }
            let isOnActiveSpace: Bool? = activeIDs.intersects(memberships)
                ? true : (hasUnknownActiveSpace ? nil : false)
            let isOnFullscreenSpace: Bool? = fullscreenIDs.isEmpty
                ? nil : fullscreenIDs.intersects(memberships)
            return Classification(
                hasSpace: true,
                isOnActiveSpace: isOnActiveSpace,
                isOnFullscreenSpace: isOnFullscreenSpace
            )
        }
    }

    static func managedDisplays() -> [[String: Any]]? {
        guard let (connection, _) = functions, let copyDisplays else { return nil }
        return copyDisplays(connection())?.takeRetainedValue() as? [[String: Any]]
    }

    static func memberships(_ window: CGWindowID) -> [UInt64]? {
        guard let (connection, copySpaces) = functions else { return nil }
        let windowList = NSArray(object: NSNumber(value: window)) as CFArray
        guard let spacesArray = copySpaces(connection(), 7, windowList)?.takeRetainedValue() else { return nil }
        return extractSpaceIDs(from: spacesArray)
    }

    static func classify(_ window: CGWindowID) -> Classification {
        Topology(displays: managedDisplays()).classify(memberships(window))
    }

    /// Share one topology snapshot across the inventory, including failed reads.
    /// The next inventory reads it again so Space changes are never cached across scans.
    static func classify(records: [WindowSwitcherWindowRecord],
                         loadDisplays: () -> [[String: Any]]? = { managedDisplays() },
                         loadMemberships: (CGWindowID) -> [UInt64]? = { memberships($0) }) -> [WindowSwitcherWindowRecord] {
        guard !records.isEmpty else { return [] }
        let topology = Topology(displays: loadDisplays())
        var classified = records
        for index in classified.indices {
            let classification = topology.classify(loadMemberships(classified[index].windowNumber))
            if let hasSpace = classification.hasSpace {
                classified[index].hasSpace = hasSpace
            }
            classified[index].isOnActiveSpace = classification.isOnActiveSpace
            classified[index].isOnFullscreenSpace = classification.isOnFullscreenSpace
        }
        return classified
    }

    static func fullscreenSpaceIDs(in displays: [[String: Any]]) -> Set<UInt64> {
        var ids = Set<UInt64>()
        for display in displays {
            forEachFullscreenSpaceID(in: display) { ids.insert($0) }
        }
        return ids
    }

    static func hasSpace(_ window: CGWindowID) -> Bool? {
        memberships(window).map { !$0.isEmpty }
    }

    private static func forEachFullscreenSpaceID(in display: [String: Any], _ body: (UInt64) -> Void) {
        guard let spaces = display["Spaces"] as? [[String: Any]] else { return }
        for space in spaces {
            guard (space["type"] as? NSNumber)?.intValue == 4,
                  let id = positiveSpaceID(from: space["id64"]) else { continue }
            body(id)
        }
    }

    private static func positiveSpaceID(from value: Any?) -> UInt64? {
        guard let id = (value as? NSNumber)?.uint64Value, id > 0 else { return nil }
        return id
    }

    private static func extractSpaceIDs(from array: CFArray) -> [UInt64]? {
        let count = CFArrayGetCount(array)
        guard count > 0 else { return [] }
        var result: [UInt64] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(array, index) else { return nil }
            let ref = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
            guard let number = ref as? NSNumber else { return nil }
            result.append(number.uint64Value)
        }
        return result
    }
}
