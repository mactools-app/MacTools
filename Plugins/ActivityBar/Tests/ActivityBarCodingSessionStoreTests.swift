import XCTest
@testable import ActivityBarPlugin

@MainActor
final class ActivityBarCodingSessionStoreTests: XCTestCase {
    func testCodingEventsTrackWordsToolsAndActiveDuration() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(hour: 10)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "make the plugin work",
                tool: nil,
                interactive: true
            )
        )

        now = now.addingTimeInterval(10)
        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .preToolUse,
                status: .runningTool,
                userPrompt: nil,
                tool: "Read",
                interactive: true
            )
        )

        now = now.addingTimeInterval(5)
        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .stop,
                status: .waitingForInput,
                userPrompt: nil,
                tool: nil,
                interactive: true
            )
        )

        XCTAssertEqual(store.today.wordCount, 4)
        XCTAssertEqual(store.today.toolCallCount, 1)
        XCTAssertEqual(store.today.durationSeconds, 15, accuracy: 0.1)
        XCTAssertEqual(store.today.topProjects.first?.name, "MacTools")
        XCTAssertEqual(store.activeSessionCount, 1)
    }

    func testSessionEndRemovesActiveSession() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .sessionStart,
                status: .waitingForInput,
                userPrompt: nil,
                tool: nil,
                interactive: true
            )
        )
        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .sessionEnd,
                status: .ended,
                userPrompt: nil,
                tool: nil,
                interactive: true
            )
        )

        XCTAssertEqual(store.activeSessionCount, 0)
    }

    func testCodingEventsAggregateByTool() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(hour: 10)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "cursor-session-1",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "update the ui",
                tool: nil,
                interactive: true
            )
        )

        now = now.addingTimeInterval(8)
        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "cursor-session-1",
                cwd: "/tmp/MacTools",
                event: .preToolUse,
                status: .runningTool,
                userPrompt: nil,
                tool: "Read",
                interactive: true
            )
        )

        guard let cursorStats = store.today.perTool["Cursor"] else {
            XCTFail("Expected Cursor stats to be recorded")
            return
        }
        XCTAssertEqual(cursorStats.wordCount, 3)
        XCTAssertEqual(cursorStats.toolCallCount, 1)
        XCTAssertEqual(cursorStats.durationSeconds, 8, accuracy: 0.1)
        XCTAssertEqual(store.today.topTools.first?.name, "Cursor")
    }

    func testUnreadableCodingStatsRejectEventsAndDurationFlushWithoutReplacingRawValue() {
        let storageKey = "activity-bar.coding.days.v1"
        let unreadableValues: [Any] = [
            "wrong-type",
            Data("malformed".utf8),
        ]

        for unreadableValue in unreadableValues {
            let storage = ActivityBarMemoryStorage()
            storage.set(unreadableValue, forKey: storageKey)
            let originalRawValue = storage.object(forKey: storageKey)
            let originalWriteCount = storage.setCallCount(forKey: storageKey)
            let store = ActivityBarCodingSessionStore(
                storage: storage,
                calendar: activityBarTestCalendar(),
                dateProvider: { activityBarTestDate() }
            )

            store.handleEvent(ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "must not overwrite",
                tool: nil,
                interactive: true
            ))
            store.flushActiveDurations()

            XCTAssertNotNil(store.loadError)
            XCTAssertEqual(store.today.wordCount, 0)
            XCTAssertEqual(store.activeSessionCount, 0)
            XCTAssertEqual(storage.setCallCount(forKey: storageKey), originalWriteCount)
            XCTAssertTrue(activityBarStorageValuesMatch(
                storage.object(forKey: storageKey),
                originalRawValue
            ))
        }
    }

    func testParallelSessionsForSameToolCountOverlappingTimeOnce() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(hour: 10)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(makeEvent(sessionID: "codex-session-1", status: .processing))
        now = now.addingTimeInterval(5 * 60)
        store.handleEvent(makeEvent(sessionID: "codex-session-2", status: .processing))
        now = now.addingTimeInterval(5 * 60)
        store.handleEvent(makeEvent(sessionID: "codex-session-1", event: .stop, status: .waitingForInput))
        now = now.addingTimeInterval(5 * 60)
        store.handleEvent(makeEvent(sessionID: "codex-session-2", event: .stop, status: .waitingForInput))

        XCTAssertEqual(store.today.durationSeconds, 15 * 60, accuracy: 0.1)
        XCTAssertEqual(store.today.perTool["Codex"]?.durationSeconds ?? 0, 15 * 60, accuracy: 0.1)
    }

    func testActiveIntervalIsSplitAcrossCalendarDays() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(day: 18, hour: 23, minute: 55)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(makeEvent(sessionID: "codex-session-1", status: .processing))
        now = activityBarTestDate(day: 19, hour: 0, minute: 5)
        store.handleEvent(makeEvent(sessionID: "codex-session-1", event: .stop, status: .waitingForInput))

        XCTAssertEqual(store.stats(for: "2026-05-18").durationSeconds, 5 * 60, accuracy: 0.1)
        XCTAssertEqual(store.stats(for: "2026-05-19").durationSeconds, 5 * 60, accuracy: 0.1)
    }

    func testFlushDoesNotTurnAbandonedSessionIntoMultiDayActivity() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(day: 18, hour: 10)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(makeEvent(sessionID: "codex-session-1", status: .processing))
        now = activityBarTestDate(day: 23, hour: 10)
        store.flushActiveDurations()
        let recordedDuration = store.stats(for: "2026-05-18").durationSeconds

        now = now.addingTimeInterval(60 * 60)
        store.flushActiveDurations()

        XCTAssertEqual(recordedDuration, 30 * 60, accuracy: 0.1)
        XCTAssertEqual(store.stats(for: "2026-05-18").durationSeconds, recordedDuration, accuracy: 0.1)
        XCTAssertEqual(store.stats(for: "2026-05-23").durationSeconds, 0, accuracy: 0.1)
        XCTAssertEqual(store.activeSessionCount, 0)
    }

    func testResetTodayCutsActiveSessionAtResetBoundary() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(hour: 10)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(makeEvent(sessionID: "codex-session-1", status: .processing))
        now = now.addingTimeInterval(10 * 60)
        store.flushActiveDurations()
        XCTAssertEqual(store.today.durationSeconds, 10 * 60, accuracy: 0.1)

        store.resetToday()
        XCTAssertEqual(store.today.durationSeconds, 0, accuracy: 0.1)

        now = now.addingTimeInterval(5 * 60)
        store.handleEvent(
            makeEvent(
                sessionID: "codex-session-1",
                event: .stop,
                status: .waitingForInput
            )
        )

        XCTAssertEqual(store.today.durationSeconds, 5 * 60, accuracy: 0.1)
        XCTAssertEqual(store.today.perProject["MacTools"]?.durationSeconds ?? 0, 5 * 60, accuracy: 0.1)
        XCTAssertEqual(store.today.perTool["Codex"]?.durationSeconds ?? 0, 5 * 60, accuracy: 0.1)
    }

    func testLoadingClampsImpossibleStoredDailyDuration() throws {
        let storage = ActivityBarMemoryStorage()
        let corruptDuration = TimeInterval(112 * 60 * 60 + 42 * 60)
        let corruptDay = ActivityBarCodingDailyStats(
            date: "2026-05-18",
            durationSeconds: corruptDuration,
            perProject: ["MacTools": ActivityBarProjectStats(durationSeconds: corruptDuration)],
            perTool: ["Codex": ActivityBarProjectStats(durationSeconds: corruptDuration)]
        )
        storage.set(
            try JSONEncoder().encode([corruptDay.date: corruptDay]),
            forKey: "activity-bar.coding.days.v1"
        )

        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        let sanitized = store.stats(for: corruptDay.date)
        XCTAssertEqual(sanitized.durationSeconds, 24 * 60 * 60, accuracy: 0.1)
        XCTAssertEqual(sanitized.perProject["MacTools"]?.durationSeconds ?? 0, 24 * 60 * 60, accuracy: 0.1)
        XCTAssertEqual(sanitized.perTool["Codex"]?.durationSeconds ?? 0, 24 * 60 * 60, accuracy: 0.1)
    }

    func testBridgingParallelSessionMergesMultipleDisjointIntervalsWithoutDoubleCounting() {
        let storage = ActivityBarMemoryStorage()
        let storageKey = "activity-bar.coding.days.v1"
        var now = activityBarTestDate(hour: 10, minute: 0)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(makeEvent(sessionID: "codex-short", event: .sessionStart, status: .processing))
        now = activityBarTestDate(hour: 10, minute: 2)
        store.handleEvent(makeEvent(sessionID: "codex-long", event: .sessionStart, status: .processing))
        now = activityBarTestDate(hour: 10, minute: 5)
        store.handleEvent(makeEvent(sessionID: "codex-short", event: .stop, status: .waitingForInput))

        now = activityBarTestDate(hour: 10, minute: 10)
        store.handleEvent(makeEvent(sessionID: "codex-short", event: .userPromptSubmit, status: .processing))
        now = activityBarTestDate(hour: 10, minute: 15)
        store.handleEvent(makeEvent(sessionID: "codex-short", event: .stop, status: .waitingForInput))

        now = activityBarTestDate(hour: 10, minute: 20)
        store.handleEvent(makeEvent(sessionID: "codex-short", event: .userPromptSubmit, status: .processing))
        now = activityBarTestDate(hour: 10, minute: 25)
        store.handleEvent(makeEvent(sessionID: "codex-short", event: .stop, status: .waitingForInput))

        XCTAssertEqual(store.today.durationSeconds, 15 * 60, accuracy: 0.1)

        now = activityBarTestDate(hour: 10, minute: 26)
        store.handleEvent(makeEvent(sessionID: "codex-long", event: .stop, status: .waitingForInput))

        XCTAssertEqual(store.today.durationSeconds, 26 * 60, accuracy: 0.1)
        XCTAssertEqual(store.today.perTool["Codex"]?.durationSeconds ?? 0, 26 * 60, accuracy: 0.1)

        let writeCountBeforeZeroDelta = storage.setCallCount(forKey: storageKey)
        now = activityBarTestDate(hour: 10, minute: 11)
        store.handleEvent(makeEvent(sessionID: "codex-contained", event: .sessionStart, status: .processing))
        now = activityBarTestDate(hour: 10, minute: 14)
        store.handleEvent(makeEvent(sessionID: "codex-contained", event: .stop, status: .waitingForInput))

        XCTAssertEqual(store.today.durationSeconds, 26 * 60, accuracy: 0.1)
        XCTAssertEqual(storage.setCallCount(forKey: storageKey), writeCountBeforeZeroDelta)
    }

    func testStaleSessionPruningPreservesActiveSessionsAndSkipsNoOpFlushWrites() {
        let storage = ActivityBarMemoryStorage()
        let storageKey = "activity-bar.coding.days.v1"
        var now = activityBarTestDate(hour: 0, minute: 0)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        for index in 0..<10 {
            now = activityBarTestDate(hour: 0, minute: index * 5)
            store.handleEvent(makeEvent(sessionID: "codex-\(index)", event: .sessionStart, status: .processing))
        }
        store.handleEvent(makeEvent(sessionID: "codex-0", event: .sessionEnd, status: .ended))
        store.handleEvent(makeEvent(sessionID: "codex-5", event: .sessionEnd, status: .ended))

        now = activityBarTestDate(hour: 3, minute: 0)
        store.handleEvent(makeEvent(sessionID: "codex-1", event: .preToolUse, status: .runningTool))

        now = activityBarTestDate(hour: 6, minute: 21)
        store.handleEvent(makeEvent(sessionID: "codex-fresh", event: .sessionStart, status: .processing))
        XCTAssertEqual(store.activeSessionCount, 6)

        now = activityBarTestDate(hour: 10, minute: 0)
        store.flushActiveDurations()
        XCTAssertEqual(store.activeSessionCount, 1)

        let writeCountBeforeIdleFlush = storage.setCallCount(forKey: storageKey)
        store.flushActiveDurations()
        XCTAssertEqual(storage.setCallCount(forKey: storageKey), writeCountBeforeIdleFlush)
    }

    func testMultiDayPersistenceSurvivesResetRollbackAndSubsequentMutations() throws {
        let storage = ActivityBarMemoryStorage()
        let storageKey = "activity-bar.coding.days.v1"
        let historicalDay = ActivityBarCodingDailyStats(
            date: "2026-05-10",
            durationSeconds: 1800,
            wordCount: 120,
            toolCallCount: 14,
            perProject: ["MacTools": ActivityBarProjectStats(durationSeconds: 1800, wordCount: 120, toolCallCount: 14)],
            perTool: ["Codex": ActivityBarProjectStats(durationSeconds: 1800, wordCount: 120, toolCallCount: 14)]
        )
        storage.set(try JSONEncoder().encode([historicalDay.date: historicalDay]), forKey: storageKey)

        var now = activityBarTestDate(day: 18, hour: 10, minute: 0)
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "codex-1",
                cwd: "/tmp/MacTools///",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "update session store",
                tool: nil,
                interactive: true
            )
        )
        now = activityBarTestDate(day: 18, hour: 10, minute: 5)
        store.handleEvent(makeEvent(sessionID: "codex-1", event: .preToolUse, status: .runningTool))

        XCTAssertEqual(store.sortedDateKeys, ["2026-05-10", "2026-05-18"])

        let prepared = try XCTUnwrap(store.prepareTodayReset())
        XCTAssertEqual(store.commitTodayReset(prepared), .committed)
        XCTAssertEqual(store.today.wordCount, 0)
        XCTAssertEqual(store.stats(for: "2026-05-10"), historicalDay)

        XCTAssertTrue(store.rollbackTodayReset(prepared))
        XCTAssertEqual(store.today.wordCount, 3)

        now = activityBarTestDate(day: 18, hour: 10, minute: 10)
        store.handleEvent(makeEvent(sessionID: "codex-1", event: .stop, status: .waitingForInput))

        let reloaded = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )
        XCTAssertEqual(reloaded.days, store.days)
        XCTAssertEqual(reloaded.stats(for: "2026-05-10"), historicalDay)
        XCTAssertEqual(reloaded.stats(for: "2026-05-18").durationSeconds, 10 * 60, accuracy: 0.1)
        XCTAssertEqual(reloaded.stats(for: "2026-05-18").perProject["MacTools"]?.wordCount, 3)
    }

    func testMidnightDSTSpringForwardDoesNotBleedIntoNextDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Havana"))
        let storage = ActivityBarMemoryStorage()
        var now = try XCTUnwrap(
            calendar.date(
                from: DateComponents(
                    timeZone: calendar.timeZone,
                    year: 2026,
                    month: 3,
                    day: 8,
                    hour: 23,
                    minute: 30
                )
            )
        )
        let store = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "codex-dst",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "one two three four five",
                tool: nil,
                interactive: true
            )
        )

        now = try XCTUnwrap(
            calendar.date(
                from: DateComponents(
                    timeZone: calendar.timeZone,
                    year: 2026,
                    month: 3,
                    day: 9,
                    hour: 0,
                    minute: 30
                )
            )
        )

        XCTAssertEqual(store.today.date, "2026-03-09")
        XCTAssertEqual(store.recentDays(count: 2, endingAt: now).map(\.date), ["2026-03-08", "2026-03-09"])

        store.handleEvent(
            ActivityBarHookEvent(
                sessionID: "codex-dst",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "next day prompt",
                tool: nil,
                interactive: true
            )
        )

        XCTAssertEqual(store.stats(for: "2026-03-08").wordCount, 5)
        XCTAssertEqual(store.stats(for: "2026-03-09").wordCount, 3)
        XCTAssertEqual(store.stats(for: "2026-03-08").durationSeconds, 30 * 60, accuracy: 0.1)
        XCTAssertEqual(store.stats(for: "2026-03-09").durationSeconds, 30 * 60, accuracy: 0.1)

        XCTAssertEqual(store.resetToday(), .committed)
        XCTAssertEqual(store.stats(for: "2026-03-08").wordCount, 5)
        XCTAssertEqual(store.stats(for: "2026-03-08").durationSeconds, 30 * 60, accuracy: 0.1)
        XCTAssertEqual(store.stats(for: "2026-03-09").wordCount, 0)
        XCTAssertEqual(store.stats(for: "2026-03-09").durationSeconds, 0, accuracy: 0.1)
    }

    private func makeEvent(
        sessionID: String,
        event: ActivityBarHookEventType = .userPromptSubmit,
        status: ActivityBarHookStatus
    ) -> ActivityBarHookEvent {
        ActivityBarHookEvent(
            sessionID: sessionID,
            cwd: "/tmp/MacTools",
            event: event,
            status: status,
            userPrompt: nil,
            tool: nil,
            interactive: true
        )
    }
}
