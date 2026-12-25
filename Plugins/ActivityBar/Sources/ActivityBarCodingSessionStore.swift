import Foundation
import MacToolsPluginKit

@MainActor
final class ActivityBarCodingSessionStore: ObservableObject {
    private enum StorageKey {
        static let days = "activity-bar.coding.days.v1"
    }

    /// A flush has no matching hook event proving that the tool is still busy.
    /// Keep a short trailing window for in-progress UI updates without turning a
    /// lost Stop/SessionEnd event into hours or days of phantom activity.
    private static let unconfirmedActivityLimit: TimeInterval = 30 * 60

    /// A later event normally confirms the interval since the preceding event.
    /// Very large gaps indicate a suspended machine or an abandoned session and
    /// must not be charged as continuous coding time.
    private static let maximumEventGap: TimeInterval = 6 * 60 * 60

    fileprivate struct ActiveSession {
        var project: String
        var tool: String
        var status: ActivityBarHookStatus
        var lastEventAt: Date
        var accountedThrough: Date
    }

    fileprivate struct ActiveSessionTable {
        fileprivate struct Entry {
            let sessionID: String
            var session: ActiveSession
        }

        private var heap: [Entry] = []
        private var indexBySessionID: [String: Int] = [:]

        var count: Int { heap.count }
        var isEmpty: Bool { heap.isEmpty }
        var indices: Range<Int> { heap.indices }

        func session(for sessionID: String) -> ActiveSession? {
            guard let index = indexBySessionID[sessionID] else {
                return nil
            }
            return heap[index].session
        }

        func session(at index: Int) -> ActiveSession {
            heap[index].session
        }

        mutating func setAccountedThrough(_ date: Date, at index: Int) {
            heap[index].session.accountedThrough = date
        }

        mutating func upsert(_ session: ActiveSession, for sessionID: String) {
            if let existingIndex = indexBySessionID[sessionID] {
                let previousLastEventAt = heap[existingIndex].session.lastEventAt
                heap[existingIndex].session = session
                if session.lastEventAt < previousLastEventAt {
                    siftUp(from: existingIndex)
                } else if session.lastEventAt > previousLastEventAt {
                    siftDown(from: existingIndex)
                }
            } else {
                let newIndex = heap.count
                heap.append(Entry(sessionID: sessionID, session: session))
                indexBySessionID[sessionID] = newIndex
                siftUp(from: newIndex)
            }
        }

        @discardableResult
        mutating func remove(sessionID: String) -> ActiveSession? {
            guard let index = indexBySessionID.removeValue(forKey: sessionID) else {
                return nil
            }
            let removed = heap[index].session
            let lastIndex = heap.count - 1
            if index == lastIndex {
                heap.removeLast()
            } else {
                let moved = heap.removeLast()
                heap[index] = moved
                indexBySessionID[moved.sessionID] = index
                if moved.session.lastEventAt < removed.lastEventAt {
                    siftUp(from: index)
                } else if moved.session.lastEventAt > removed.lastEventAt {
                    siftDown(from: index)
                }
            }
            return removed
        }

        mutating func popStale(now: Date, maximumEventGap: TimeInterval) -> ActiveSession? {
            guard let earliest = heap.first,
                  now.timeIntervalSince(earliest.session.lastEventAt) > maximumEventGap else {
                return nil
            }
            return remove(sessionID: earliest.sessionID)
        }

        private mutating func siftUp(from startIndex: Int) {
            var child = startIndex
            let entry = heap[child]
            while child > 0 {
                let parent = (child - 1) / 2
                if heap[parent].session.lastEventAt <= entry.session.lastEventAt {
                    break
                }
                heap[child] = heap[parent]
                indexBySessionID[heap[child].sessionID] = child
                child = parent
            }
            if child != startIndex {
                heap[child] = entry
                indexBySessionID[entry.sessionID] = child
            }
        }

        private mutating func siftDown(from startIndex: Int) {
            var parent = startIndex
            let count = heap.count
            let entry = heap[parent]
            while true {
                let left = parent * 2 + 1
                guard left < count else {
                    break
                }
                let right = left + 1
                let smallest = (right < count && heap[right].session.lastEventAt < heap[left].session.lastEventAt)
                    ? right
                    : left
                if entry.session.lastEventAt <= heap[smallest].session.lastEventAt {
                    break
                }
                heap[parent] = heap[smallest]
                indexBySessionID[heap[parent].sessionID] = parent
                parent = smallest
            }
            if parent != startIndex {
                heap[parent] = entry
                indexBySessionID[entry.sessionID] = parent
            }
        }
    }

    fileprivate struct IntervalCoverage {
        private struct Interval {
            var start: Date
            var end: Date
        }

        private var intervals: [Interval] = []

        mutating func insert(from start: Date, to end: Date) -> TimeInterval {
            guard end > start else {
                return 0
            }

            if let last = intervals.last {
                if start > last.end {
                    intervals.append(Interval(start: start, end: end))
                    return end.timeIntervalSince(start)
                }
                if start >= last.start {
                    if end <= last.end {
                        return 0
                    }
                    let delta = end.timeIntervalSince(last.end)
                    intervals[intervals.count - 1].end = end
                    return delta
                }
            } else {
                intervals.append(Interval(start: start, end: end))
                return end.timeIntervalSince(start)
            }

            let firstOverlap = firstIntervalEnding(atOrAfter: start)
            if intervals[firstOverlap].start > end {
                intervals.insert(Interval(start: start, end: end), at: firstOverlap)
                return end.timeIntervalSince(start)
            }

            var lastOverlap = firstOverlap
            var existingCovered = intervals[firstOverlap].end.timeIntervalSince(intervals[firstOverlap].start)
            while lastOverlap + 1 < intervals.count && intervals[lastOverlap + 1].start <= end {
                lastOverlap += 1
                existingCovered += intervals[lastOverlap].end.timeIntervalSince(intervals[lastOverlap].start)
            }

            let mergedStart = min(start, intervals[firstOverlap].start)
            let mergedEnd = max(end, intervals[lastOverlap].end)
            if firstOverlap == lastOverlap,
               mergedStart == intervals[firstOverlap].start,
               mergedEnd == intervals[firstOverlap].end {
                return 0
            }

            let mergedDuration = mergedEnd.timeIntervalSince(mergedStart)
            intervals[firstOverlap] = Interval(start: mergedStart, end: mergedEnd)
            if lastOverlap > firstOverlap {
                intervals.removeSubrange((firstOverlap + 1)...lastOverlap)
            }

            return max(mergedDuration - existingCovered, 0)
        }

        private func firstIntervalEnding(atOrAfter target: Date) -> Int {
            var low = 0
            var high = intervals.count
            while low < high {
                let mid = low + (high - low) / 2
                if intervals[mid].end < target {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }
    }

    fileprivate struct CoverageState {
        var daily: [String: IntervalCoverage] = [:]
        var project: [String: [String: IntervalCoverage]] = [:]
        var tool: [String: [String: IntervalCoverage]] = [:]

        mutating func insert(
            key: String,
            project projectName: String,
            tool toolName: String,
            from start: Date,
            to end: Date
        ) -> (daily: TimeInterval, project: TimeInterval, tool: TimeInterval) {
            let dailyDelta = daily[key, default: IntervalCoverage()].insert(from: start, to: end)
            let projectDelta = project[key, default: [:]][projectName, default: IntervalCoverage()]
                .insert(from: start, to: end)
            let toolDelta = tool[key, default: [:]][toolName, default: IntervalCoverage()]
                .insert(from: start, to: end)
            return (dailyDelta, projectDelta, toolDelta)
        }

        mutating func removeAll(forKey key: String) {
            daily.removeValue(forKey: key)
            project.removeValue(forKey: key)
            tool.removeValue(forKey: key)
        }
    }

    private struct DayBucket {
        let start: Date
        let nextDay: Date
        let key: String
        let durationLimit: TimeInterval
    }

    private struct DayBucketCache {
        let calendar: Calendar
        let canCache: Bool
        private var cached: DayBucket?

        init(calendar: Calendar) {
            self.calendar = calendar
            self.canCache = calendar != .autoupdatingCurrent
        }

        mutating func bucket(for date: Date) -> DayBucket? {
            if canCache, let cached, date >= cached.start && date < cached.nextDay {
                return cached
            }

            guard let interval = calendar.dateInterval(of: .day, for: date), interval.duration > 0 else {
                return nil
            }

            let bucket = DayBucket(
                start: interval.start,
                nextDay: interval.end,
                key: computeDateKey(for: date),
                durationLimit: interval.duration
            )
            if canCache {
                cached = bucket
            }
            return bucket
        }

        mutating func dateKey(for date: Date) -> String {
            bucket(for: date)?.key ?? computeDateKey(for: date)
        }

        func dateKeyWithoutClobberingCache(for date: Date) -> String {
            if canCache, let cached, date >= cached.start && date < cached.nextDay {
                return cached.key
            }
            return computeDateKey(for: date)
        }

        func computeDateKey(for date: Date) -> String {
            let components = calendar.dateComponents([.year, .month, .day], from: date)
            return Self.formatDateKey(
                year: components.year ?? 0,
                month: components.month ?? 0,
                day: components.day ?? 0
            )
        }

        private static func formatDateKey(year: Int, month: Int, day: Int) -> String {
            guard (0...9999).contains(year), (0...99).contains(month), (0...99).contains(day) else {
                return String(format: "%04d-%02d-%02d", year, month, day)
            }
            return String(unsafeUninitializedCapacity: 10) { buffer in
                let zero = UInt8(ascii: "0")
                let dash = UInt8(ascii: "-")
                buffer[0] = zero &+ UInt8(year / 1000)
                buffer[1] = zero &+ UInt8((year / 100) % 10)
                buffer[2] = zero &+ UInt8((year / 10) % 10)
                buffer[3] = zero &+ UInt8(year % 10)
                buffer[4] = dash
                buffer[5] = zero &+ UInt8(month / 10)
                buffer[6] = zero &+ UInt8(month % 10)
                buffer[7] = dash
                buffer[8] = zero &+ UInt8(day / 10)
                buffer[9] = zero &+ UInt8(day % 10)
                return 10
            }
        }
    }

    @Published private(set) var days: [String: ActivityBarCodingDailyStats]
    @Published private(set) var activeSessionCount = 0
    private(set) var loadError: String?

    private var activeSessions = ActiveSessionTable()
    private let storage: PluginStorage
    private let dateProvider: () -> Date
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var coverage = CoverageState()
    private var dayBucketCache: DayBucketCache
    private var cachedSortedDateKeys: [String]?
    private var encodedDayEntries: [String: Data] = [:]
    private var dirtyEncodedKeys: Set<String> = []
    private var cachedEncodedPayloadBytes = 0
    private var hasEncodedAllDays = false

    init(
        storage: PluginStorage,
        calendar: Calendar = .current,
        dateProvider: @escaping () -> Date = Date.init
    ) {
        self.storage = storage
        self.dayBucketCache = DayBucketCache(calendar: calendar)
        self.dateProvider = dateProvider
        let loaded = Self.loadDays(storage: storage, decoder: decoder)
        self.days = loaded.days
        self.loadError = loaded.error
        if loaded.error == nil {
            sanitizeStoredDurations()
        }
    }

    var today: ActivityBarCodingDailyStats {
        let key = dayBucketCache.dateKey(for: dateProvider())
        return days[key] ?? ActivityBarCodingDailyStats(date: key)
    }

    var sortedDateKeys: [String] {
        if let cachedSortedDateKeys {
            return cachedSortedDateKeys
        }
        let sorted = days.keys.sorted()
        cachedSortedDateKeys = sorted
        return sorted
    }

    func stats(for date: String) -> ActivityBarCodingDailyStats {
        days[date] ?? ActivityBarCodingDailyStats(date: date)
    }

    func recentDays(count: Int, endingAt endDate: Date? = nil) -> [ActivityBarCodingDailyStats] {
        let end = endDate ?? dateProvider()
        let boundedCount = max(count, 1)
        var result: [ActivityBarCodingDailyStats] = []
        result.reserveCapacity(boundedCount)

        for offset in stride(from: boundedCount - 1, through: 0, by: -1) {
            let date = dayBucketCache.calendar.date(byAdding: .day, value: -offset, to: end) ?? end
            let key = dayBucketCache.dateKeyWithoutClobberingCache(for: date)
            result.append(stats(for: key))
        }
        return result
    }

    func handleEvent(_ event: ActivityBarHookEvent) {
        guard loadError == nil else { return }
        let now = dateProvider()
        let project = projectName(from: event.cwd)
        let sessionID = event.sessionID.isEmpty ? "unknown" : event.sessionID
        let tool = ActivityBarCodingTool.displayName(forSessionID: sessionID)
        var didMutateDays = false

        if let existing = activeSessions.session(for: sessionID) {
            let outcome = closeElapsedTime(for: existing, now: now, isConfirmed: true)
            if outcome.didMutateDays {
                didMutateDays = true
            }
        }

        if event.event == .userPromptSubmit, let prompt = event.userPrompt {
            let words = countWords(prompt)
            if words > 0 {
                addWords(words, project: project, tool: tool, at: now)
                didMutateDays = true
            }
        }

        if event.event == .preToolUse {
            addToolCall(project: project, tool: tool, at: now)
            didMutateDays = true
        }

        switch event.event {
        case .sessionEnd:
            activeSessions.remove(sessionID: sessionID)
        default:
            activeSessions.upsert(
                ActiveSession(
                    project: project,
                    tool: tool,
                    status: event.status,
                    lastEventAt: now,
                    accountedThrough: now
                ),
                for: sessionID
            )
        }

        if closeAndRemoveStaleSessions(now: now) {
            didMutateDays = true
        }
        syncActiveSessionCount()
        if didMutateDays {
            persist()
        }
    }

    func flushActiveDurations() {
        guard loadError == nil else { return }
        guard !activeSessions.isEmpty else { return }
        let now = dateProvider()
        var didMutateDays = false

        for index in activeSessions.indices {
            let session = activeSessions.session(at: index)
            let outcome = closeElapsedTime(for: session, now: now, isConfirmed: false)
            activeSessions.setAccountedThrough(outcome.accountedThrough, at: index)
            if outcome.didMutateDays {
                didMutateDays = true
            }
        }

        removeStaleSessions(now: now)
        syncActiveSessionCount()
        if didMutateDays {
            persist()
        }
    }

    struct PreparedTodayReset {
        fileprivate let previousDays: [String: ActivityBarCodingDailyStats]
        fileprivate let previousRawValue: Any?
        fileprivate let previousActiveSessions: ActiveSessionTable
        fileprivate let previousCoverage: CoverageState
        fileprivate let candidateDays: [String: ActivityBarCodingDailyStats]
        fileprivate let candidateActiveSessions: ActiveSessionTable
        fileprivate let candidateCoverage: CoverageState
        fileprivate let candidateData: Data
    }

    func prepareTodayReset() -> PreparedTodayReset? {
        guard loadError == nil else { return nil }
        let previousDays = days
        let previousActiveSessions = activeSessions
        let previousCoverage = coverage

        var candidateDays = previousDays
        var candidateActiveSessions = previousActiveSessions
        var candidateCoverage = previousCoverage

        applyTodayReset(
            at: dateProvider(),
            days: &candidateDays,
            activeSessions: &candidateActiveSessions,
            coverage: &candidateCoverage
        )

        guard let candidateData = try? encoder.encode(candidateDays) else { return nil }
        return PreparedTodayReset(
            previousDays: previousDays,
            previousRawValue: storage.object(forKey: StorageKey.days),
            previousActiveSessions: previousActiveSessions,
            previousCoverage: previousCoverage,
            candidateDays: candidateDays,
            candidateActiveSessions: candidateActiveSessions,
            candidateCoverage: candidateCoverage,
            candidateData: candidateData
        )
    }

    @discardableResult
    func commitTodayReset(_ prepared: PreparedTodayReset) -> ActivityBarPersistenceMutationResult {
        storage.set(prepared.candidateData, forKey: StorageKey.days)
        guard activityBarStorageValuesMatch(storage.object(forKey: StorageKey.days), prepared.candidateData) else {
            let rollbackSucceeded = restoreActivityBarStorageValue(
                prepared.previousRawValue,
                forKey: StorageKey.days,
                storage: storage
            )
            if !rollbackSucceeded {
                reloadFromStorage()
            }
            return .rejected(rollbackSucceeded: rollbackSucceeded)
        }

        days = prepared.candidateDays
        activeSessions = prepared.candidateActiveSessions
        coverage = prepared.candidateCoverage
        syncActiveSessionCount()
        cachedSortedDateKeys = nil
        invalidateEncodedDaysCache()
        loadError = nil
        return .committed
    }

    @discardableResult
    func rollbackTodayReset(_ prepared: PreparedTodayReset) -> Bool {
        let succeeded = restoreActivityBarStorageValue(
            prepared.previousRawValue,
            forKey: StorageKey.days,
            storage: storage
        )
        guard succeeded else {
            reloadFromStorage()
            return false
        }
        days = prepared.previousDays
        activeSessions = prepared.previousActiveSessions
        coverage = prepared.previousCoverage
        syncActiveSessionCount()
        cachedSortedDateKeys = nil
        invalidateEncodedDaysCache()
        loadError = nil
        return true
    }

    @discardableResult
    func resetToday() -> ActivityBarPersistenceMutationResult {
        guard let prepared = prepareTodayReset() else { return .recoveryRequired }
        return commitTodayReset(prepared)
    }

    private func applyTodayReset(
        at now: Date,
        days targetDays: inout [String: ActivityBarCodingDailyStats],
        activeSessions targetActiveSessions: inout ActiveSessionTable,
        coverage targetCoverage: inout CoverageState
    ) {
        let key = dayBucketCache.dateKey(for: now)

        // Preserve any portion belonging to an earlier calendar day, then cut
        // every active interval at the reset boundary. A later Stop event must
        // only restore activity that happened after the user cleared today.
        for index in targetActiveSessions.indices {
            let session = targetActiveSessions.session(at: index)
            _ = Self.closeElapsedTime(
                for: session,
                now: now,
                isConfirmed: false,
                dayBucketCache: &dayBucketCache,
                coverage: &targetCoverage
            ) { segmentKey, project, tool, deltas, durationLimit in
                Self.applyDurationDelta(
                    to: &targetDays[segmentKey, default: ActivityBarCodingDailyStats(date: segmentKey)],
                    project: project,
                    tool: tool,
                    dailyDelta: deltas.daily,
                    projectDelta: deltas.project,
                    toolDelta: deltas.tool,
                    durationLimit: durationLimit
                )
            }
            targetActiveSessions.setAccountedThrough(max(session.accountedThrough, now), at: index)
        }

        targetDays[key] = ActivityBarCodingDailyStats(date: key)
        targetCoverage.removeAll(forKey: key)
    }

    private func closeElapsedTime(
        for session: ActiveSession,
        now: Date,
        isConfirmed: Bool
    ) -> (accountedThrough: Date, didMutateDays: Bool) {
        Self.closeElapsedTime(
            for: session,
            now: now,
            isConfirmed: isConfirmed,
            dayBucketCache: &dayBucketCache,
            coverage: &coverage
        ) { segmentKey, project, tool, deltas, durationLimit in
            let previousCount = days.count
            Self.applyDurationDelta(
                to: &days[segmentKey, default: ActivityBarCodingDailyStats(date: segmentKey)],
                project: project,
                tool: tool,
                dailyDelta: deltas.daily,
                projectDelta: deltas.project,
                toolDelta: deltas.tool,
                durationLimit: durationLimit
            )
            if days.count != previousCount {
                cachedSortedDateKeys = nil
            }
            markDayDirtyForEncoding(segmentKey)
        }
    }

    private static func closeElapsedTime(
        for session: ActiveSession,
        now: Date,
        isConfirmed: Bool,
        dayBucketCache: inout DayBucketCache,
        coverage: inout CoverageState,
        applyDelta: (
            _ key: String,
            _ project: String,
            _ tool: String,
            _ deltas: (daily: TimeInterval, project: TimeInterval, tool: TimeInterval),
            _ durationLimit: TimeInterval
        ) -> Void
    ) -> (accountedThrough: Date, didMutateDays: Bool) {
        let limit = isConfirmed ? maximumEventGap : unconfirmedActivityLimit
        let boundedEnd = min(now, session.lastEventAt.addingTimeInterval(limit))
        var didMutateDays = false
        if boundedEnd.timeIntervalSince(session.accountedThrough) > 0.5,
           session.status != .waitingForInput,
           session.status != .ended {
            didMutateDays = recordActiveInterval(
                from: session.accountedThrough,
                to: boundedEnd,
                project: session.project,
                tool: session.tool,
                dayBucketCache: &dayBucketCache,
                coverage: &coverage,
                applyDelta: applyDelta
            )
        }

        return (max(session.accountedThrough, boundedEnd), didMutateDays)
    }

    private func closeAndRemoveStaleSessions(now: Date) -> Bool {
        var didMutateDays = false
        while let stale = activeSessions.popStale(now: now, maximumEventGap: Self.maximumEventGap) {
            let outcome = closeElapsedTime(for: stale, now: now, isConfirmed: false)
            if outcome.didMutateDays {
                didMutateDays = true
            }
        }
        return didMutateDays
    }

    private func removeStaleSessions(now: Date) {
        while activeSessions.popStale(now: now, maximumEventGap: Self.maximumEventGap) != nil {}
    }

    private func syncActiveSessionCount() {
        let currentCount = activeSessions.count
        if activeSessionCount != currentCount {
            activeSessionCount = currentCount
        }
    }

    private func addWords(_ count: Int, project rawProject: String, tool rawTool: String, at now: Date) {
        let project = Self.normalizedProject(rawProject)
        let tool = Self.normalizedTool(rawTool)
        mutateDay(at: now) { day in
            day.wordCount += count
            day.perProject[project, default: ActivityBarProjectStats()].wordCount += count
            day.perTool[tool, default: ActivityBarProjectStats()].wordCount += count
        }
    }

    private func addToolCall(project rawProject: String, tool rawTool: String, at now: Date) {
        let project = Self.normalizedProject(rawProject)
        let tool = Self.normalizedTool(rawTool)
        mutateDay(at: now) { day in
            day.toolCallCount += 1
            day.perProject[project, default: ActivityBarProjectStats()].toolCallCount += 1
            day.perTool[tool, default: ActivityBarProjectStats()].toolCallCount += 1
        }
    }

    private static func recordActiveInterval(
        from start: Date,
        to end: Date,
        project rawProject: String,
        tool rawTool: String,
        dayBucketCache: inout DayBucketCache,
        coverage: inout CoverageState,
        applyDelta: (
            _ key: String,
            _ project: String,
            _ tool: String,
            _ deltas: (daily: TimeInterval, project: TimeInterval, tool: TimeInterval),
            _ durationLimit: TimeInterval
        ) -> Void
    ) -> Bool {
        guard end > start else {
            return false
        }

        let project = normalizedProject(rawProject)
        let tool = normalizedTool(rawTool)
        var segmentStart = start
        var didMutate = false

        while segmentStart < end {
            guard let bucket = dayBucketCache.bucket(for: segmentStart), bucket.nextDay > segmentStart else {
                return didMutate
            }

            let segmentEnd = min(end, bucket.nextDay)
            let deltas = coverage.insert(
                key: bucket.key,
                project: project,
                tool: tool,
                from: segmentStart,
                to: segmentEnd
            )

            if deltas.daily > 0 || deltas.project > 0 || deltas.tool > 0 {
                applyDelta(bucket.key, project, tool, deltas, bucket.durationLimit)
                didMutate = true
            }

            segmentStart = segmentEnd
        }

        return didMutate
    }

    private static func applyDurationDelta(
        to day: inout ActivityBarCodingDailyStats,
        project: String,
        tool: String,
        dailyDelta: TimeInterval,
        projectDelta: TimeInterval,
        toolDelta: TimeInterval,
        durationLimit: TimeInterval
    ) {
        day.durationSeconds = clampedDuration(day.durationSeconds + dailyDelta, limit: durationLimit)
        clampAndAddDuration(
            &day.perProject[project, default: ActivityBarProjectStats()],
            delta: projectDelta,
            limit: durationLimit
        )
        clampAndAddDuration(
            &day.perTool[tool, default: ActivityBarProjectStats()],
            delta: toolDelta,
            limit: durationLimit
        )
    }

    private static func clampAndAddDuration(
        _ stats: inout ActivityBarProjectStats,
        delta: TimeInterval,
        limit: TimeInterval
    ) {
        stats.durationSeconds = clampedDuration(stats.durationSeconds + delta, limit: limit)
    }

    private func mutateDay(
        at date: Date,
        update: (inout ActivityBarCodingDailyStats) -> Void
    ) {
        let key = dayBucketCache.dateKey(for: date)
        let previousCount = days.count

        update(&days[key, default: ActivityBarCodingDailyStats(date: key)])

        if days.count != previousCount {
            cachedSortedDateKeys = nil
        }
        markDayDirtyForEncoding(key)
    }

    private static func normalizedProject(_ project: String) -> String {
        project.isEmpty ? "Unknown" : project
    }

    private static func normalizedTool(_ tool: String) -> String {
        tool.isEmpty ? ActivityBarCodingTool.claudeCode.rawValue : tool
    }

    private func countWords(_ prompt: String) -> Int {
        var count = 0
        var inWord = false
        for character in prompt {
            if character.isWhitespace || character.isNewline {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    private func projectName(from cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else {
            return "Unknown"
        }

        let slash = UInt8(ascii: "/")
        let utf8 = cwd.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] == slash {
                end = prev
            } else {
                break
            }
        }

        guard end > utf8.startIndex else {
            return "/"
        }

        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == slash {
                break
            }
            start = prev
        }

        let component = cwd[start..<end]
        if component == "." || component == ".." {
            return URL(fileURLWithPath: cwd).lastPathComponent
        }
        return String(component)
    }

    private func sanitizeStoredDurations() {
        var changedKeys: [(key: String, limit: TimeInterval)] = []

        for (key, day) in days {
            let durationLimit = maximumDuration(forDateKey: key)
            var dayChanged = Self.clampedDuration(day.durationSeconds, limit: durationLimit) != day.durationSeconds
            if !dayChanged {
                for stats in day.perProject.values {
                    if Self.clampedDuration(stats.durationSeconds, limit: durationLimit) != stats.durationSeconds {
                        dayChanged = true
                        break
                    }
                }
            }
            if !dayChanged {
                for stats in day.perTool.values {
                    if Self.clampedDuration(stats.durationSeconds, limit: durationLimit) != stats.durationSeconds {
                        dayChanged = true
                        break
                    }
                }
            }

            if dayChanged {
                changedKeys.append((key, durationLimit))
            }
        }

        guard !changedKeys.isEmpty else {
            return
        }

        for (key, durationLimit) in changedKeys {
            guard var day = days[key] else {
                continue
            }
            day.durationSeconds = Self.clampedDuration(day.durationSeconds, limit: durationLimit)
            for index in day.perProject.indices {
                day.perProject.values[index].durationSeconds = Self.clampedDuration(
                    day.perProject.values[index].durationSeconds,
                    limit: durationLimit
                )
            }
            for index in day.perTool.indices {
                day.perTool.values[index].durationSeconds = Self.clampedDuration(
                    day.perTool.values[index].durationSeconds,
                    limit: durationLimit
                )
            }
            days[key] = day
        }

        persist()
    }

    private func maximumDuration(forDateKey key: String) -> TimeInterval {
        let values = key.split(separator: "-").compactMap { Int($0) }
        guard values.count == 3 else {
            return 24 * 60 * 60
        }

        let calendar = dayBucketCache.calendar
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: values[0],
            month: values[1],
            day: values[2]
        )
        guard let date = calendar.date(from: components),
              let interval = calendar.dateInterval(of: .day, for: date),
              interval.duration > 0 else {
            return 24 * 60 * 60
        }
        return interval.duration
    }

    private static func clampedDuration(_ duration: TimeInterval, limit: TimeInterval) -> TimeInterval {
        guard duration.isFinite else {
            return 0
        }
        return min(max(duration, 0), limit)
    }

    private func markDayDirtyForEncoding(_ key: String) {
        if hasEncodedAllDays {
            dirtyEncodedKeys.insert(key)
        }
    }

    private func invalidateEncodedDaysCache() {
        encodedDayEntries.removeAll(keepingCapacity: true)
        dirtyEncodedKeys.removeAll(keepingCapacity: true)
        cachedEncodedPayloadBytes = 0
        hasEncodedAllDays = false
    }

    private static func encodeDayEntry(
        key: String,
        value: ActivityBarCodingDailyStats,
        encoder: JSONEncoder
    ) throws -> Data {
        let encodedKey = try encodeJSONKey(key, encoder: encoder)
        let encodedValue = try encoder.encode(value)
        var entry = Data()
        entry.reserveCapacity(encodedKey.count + 1 + encodedValue.count)
        entry.append(encodedKey)
        entry.append(UInt8(ascii: ":"))
        entry.append(encodedValue)
        return entry
    }

    private static func encodeJSONKey(_ key: String, encoder: JSONEncoder) throws -> Data {
        let utf8 = key.utf8
        let space = UInt8(ascii: " ")
        let quote = UInt8(ascii: "\"")
        let slash = UInt8(ascii: "/")
        let backslash = UInt8(ascii: "\\")
        var isSafeASCII = true
        for byte in utf8 {
            if byte < space || byte == quote || byte == slash || byte == backslash || byte >= 0x7F {
                isSafeASCII = false
                break
            }
        }
        if isSafeASCII {
            var data = Data()
            data.reserveCapacity(utf8.count + 2)
            data.append(quote)
            data.append(contentsOf: utf8)
            data.append(quote)
            return data
        }
        return try encoder.encode(key)
    }

    private func encodeDays() throws -> Data {
        if !hasEncodedAllDays {
            var entries: [String: Data] = Dictionary(minimumCapacity: days.count)
            var payloadBytes = 0
            for (key, value) in days {
                let entryData = try Self.encodeDayEntry(key: key, value: value, encoder: encoder)
                entries[key] = entryData
                payloadBytes += entryData.count
            }
            encodedDayEntries = entries
            cachedEncodedPayloadBytes = payloadBytes
            dirtyEncodedKeys.removeAll(keepingCapacity: true)
            hasEncodedAllDays = true
        } else {
            while let key = dirtyEncodedKeys.first {
                if let value = days[key] {
                    let entryData = try Self.encodeDayEntry(key: key, value: value, encoder: encoder)
                    if let previous = encodedDayEntries.updateValue(entryData, forKey: key) {
                        cachedEncodedPayloadBytes -= previous.count
                    }
                    cachedEncodedPayloadBytes += entryData.count
                }
                dirtyEncodedKeys.remove(key)
            }
        }

        var result = Data()
        let entryCount = encodedDayEntries.count
        result.reserveCapacity(cachedEncodedPayloadBytes + max(entryCount - 1, 0) + 2)
        result.append(UInt8(ascii: "{"))
        var isFirst = true
        let comma = UInt8(ascii: ",")
        for entryData in encodedDayEntries.values {
            if !isFirst {
                result.append(comma)
            }
            isFirst = false
            result.append(entryData)
        }
        result.append(UInt8(ascii: "}"))
        return result
    }

    private func persist() {
        guard loadError == nil else { return }
        do {
            let data = try encodeDays()
            storage.set(data, forKey: StorageKey.days)
        } catch {
            ActivityBarLog.hooks.error("Failed to persist coding stats: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func reloadFromStorage() {
        let loaded = Self.loadDays(storage: storage, decoder: decoder)
        days = loaded.days
        loadError = loaded.error
        cachedSortedDateKeys = nil
        invalidateEncodedDaysCache()
    }

    private static func loadDays(
        storage: PluginStorage,
        decoder: JSONDecoder
    ) -> (days: [String: ActivityBarCodingDailyStats], error: String?) {
        guard let rawValue = storage.object(forKey: StorageKey.days) else {
            return ([:], nil)
        }
        guard let data = rawValue as? Data else {
            let message = "Stored coding statistics have an invalid format."
            ActivityBarLog.hooks.error("\(message, privacy: .public)")
            return ([:], message)
        }

        do {
            return (try decoder.decode([String: ActivityBarCodingDailyStats].self, from: data), nil)
        } catch {
            ActivityBarLog.hooks.error("Failed to load coding stats: \(error.localizedDescription, privacy: .public)")
            return ([:], error.localizedDescription)
        }
    }
}
