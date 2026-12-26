import XCTest
@testable import ActivityBarPlugin

@MainActor
final class ActivityBarStatsStoreTests: XCTestCase {
    private let inputDaysStorageKey = "activity-bar.input.days.v1"

    func testInputStatsAggregateByDayAndApp() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        store.incrementKeystroke(app: "Terminal")
        store.incrementPointerClick(app: "Terminal")
        store.incrementScroll(app: "Safari")
        store.addScreenTime(65, app: "Terminal")

        XCTAssertEqual(store.today.date, "2026-05-18")
        XCTAssertEqual(store.today.keystrokes, 1)
        XCTAssertEqual(store.today.pointerClicks, 1)
        XCTAssertEqual(store.today.scrollEvents, 1)
        XCTAssertEqual(store.today.totalInputs, 3)
        XCTAssertEqual(store.today.perApp["Terminal"]?.screenTimeSeconds, 65)
        XCTAssertEqual(store.today.topApps.first?.name, "Terminal")
    }

    func testInputStatsPersistThroughStorage() {
        let storage = ActivityBarMemoryStorage()

        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )
        store.incrementKeystroke(app: "Xcode")
        store.flushPendingChanges()

        let reloaded = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        XCTAssertEqual(reloaded.today.keystrokes, 1)
        XCTAssertEqual(reloaded.today.perApp["Xcode"]?.keystrokes, 1)
    }

    func testInputStatsBatchPersistenceUntilFlush() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() },
            persistenceDelay: .seconds(60)
        )

        store.incrementKeystroke(app: "Terminal")
        store.incrementPointerClick(app: "Terminal")
        store.incrementScroll(app: "Safari")

        XCTAssertEqual(store.today.totalInputs, 3)
        XCTAssertEqual(storage.setCallCount(forKey: "activity-bar.input.days.v1"), 0)

        store.flushPendingChanges()

        XCTAssertEqual(storage.setCallCount(forKey: "activity-bar.input.days.v1"), 1)

        let reloaded = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        XCTAssertEqual(reloaded.today.totalInputs, 3)
    }

    func testResetTodayKeepsCurrentDateButClearsCounters() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        store.incrementKeystroke(app: "Terminal")
        store.resetToday()

        XCTAssertEqual(store.today.date, "2026-05-18")
        XCTAssertEqual(store.today.totalInputs, 0)
        XCTAssertTrue(store.today.perApp.isEmpty)
    }

    func testResetTodayPersistsClearedCountersAfterPreviousFlush() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() },
            persistenceDelay: .seconds(60)
        )

        store.incrementKeystroke(app: "Terminal")
        store.flushPendingChanges()
        store.resetToday()

        let reloaded = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        XCTAssertEqual(reloaded.today.date, "2026-05-18")
        XCTAssertEqual(reloaded.today.totalInputs, 0)
        XCTAssertTrue(reloaded.today.perApp.isEmpty)
    }

    func testFlushPendingChangesOnlyWritesWhenStatsAreDirty() {
        let storage = ActivityBarMemoryStorage()
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { activityBarTestDate() }
        )

        store.flushPendingChanges()

        XCTAssertEqual(storage.setCallCount(forKey: inputDaysStorageKey), 0)

        store.incrementKeystroke(app: "Terminal")
        store.flushPendingChanges()

        XCTAssertEqual(storage.setCallCount(forKey: inputDaysStorageKey), 1)

        store.flushPendingChanges()

        XCTAssertEqual(storage.setCallCount(forKey: inputDaysStorageKey), 1)
    }

    func testUnreadableInputStatsRejectEventsAndFlushWithoutReplacingRawValue() {
        let unreadableValues: [Any] = [
            "wrong-type",
            Data("malformed".utf8),
        ]

        for unreadableValue in unreadableValues {
            let storage = ActivityBarMemoryStorage()
            storage.set(unreadableValue, forKey: inputDaysStorageKey)
            let originalRawValue = storage.object(forKey: inputDaysStorageKey)
            let originalWriteCount = storage.setCallCount(forKey: inputDaysStorageKey)
            let store = ActivityBarStatsStore(
                storage: storage,
                calendar: activityBarTestCalendar(),
                dateProvider: { activityBarTestDate() }
            )

            store.incrementKeystroke(app: "Terminal")
            store.flushPendingChanges()

            XCTAssertNotNil(store.loadError)
            XCTAssertEqual(store.today.totalInputs, 0)
            XCTAssertEqual(storage.setCallCount(forKey: inputDaysStorageKey), originalWriteCount)
            XCTAssertTrue(activityBarStorageValuesMatch(
                storage.object(forKey: inputDaysStorageKey),
                originalRawValue
            ))
        }
    }

    func testDateKeyRollsOverAtExactMidnightBoundary() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 0, minute: 0, second: 0)
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        store.incrementKeystroke(app: "Terminal")
        now = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 23, minute: 59, second: 59)
        store.incrementKeystroke(app: "Terminal")
        XCTAssertEqual(store.today.date, "2026-05-18")
        XCTAssertEqual(store.today.keystrokes, 2)

        now = activityBarTestDate(year: 2026, month: 5, day: 19, hour: 0, minute: 0, second: 0)
        store.incrementKeystroke(app: "Terminal")
        XCTAssertEqual(store.today.date, "2026-05-19")
        XCTAssertEqual(store.today.keystrokes, 1)
        XCTAssertEqual(store.stats(for: "2026-05-18").keystrokes, 2)
    }

    func testDateKeyHandlesDSTTransitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        calendar.timeZone = newYork

        let storage = ActivityBarMemoryStorage()
        var now = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: newYork, year: 2026, month: 3, day: 8, hour: 1, minute: 30
        )))
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.incrementKeystroke(app: "Terminal")
        now = now.addingTimeInterval(2 * 3_600)
        store.incrementKeystroke(app: "Terminal")
        XCTAssertEqual(store.today.date, "2026-03-08")
        XCTAssertEqual(store.today.keystrokes, 2)

        now = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: newYork, year: 2026, month: 3, day: 9, hour: 0, minute: 0
        )))
        store.incrementKeystroke(app: "Terminal")
        XCTAssertEqual(store.today.date, "2026-03-09")
        XCTAssertEqual(store.today.keystrokes, 1)

        now = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: newYork, year: 2026, month: 11, day: 1, hour: 0, minute: 30
        )))
        store.incrementKeystroke(app: "Terminal")
        now = now.addingTimeInterval(4 * 3_600)
        store.incrementKeystroke(app: "Terminal")
        XCTAssertEqual(store.today.date, "2026-11-01")
        XCTAssertEqual(store.today.keystrokes, 2)

        now = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: newYork, year: 2026, month: 11, day: 2, hour: 0, minute: 0
        )))
        XCTAssertEqual(store.today.date, "2026-11-02")
    }

    func testDateKeyBypassesDayIntervalCacheForIslamicCalendar() throws {
        let storage = ActivityBarMemoryStorage()
        var islamicCalendar = Calendar(identifier: .islamic)
        islamicCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Apia"))

        let base = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 0)
        var now = base
        let store = ActivityBarStatsStore(
            storage: storage,
            calendar: islamicCalendar,
            dateProvider: { now }
        )

        for hour in stride(from: 0, to: 1_000, by: 7) {
            now = base.addingTimeInterval(TimeInterval(hour) * 3_600)
            let comps = islamicCalendar.dateComponents([.year, .month, .day], from: now)
            let expected = String(
                format: "%04d-%02d-%02d",
                comps.year ?? 0,
                comps.month ?? 0,
                comps.day ?? 0
            )
            XCTAssertEqual(store.today.date, expected)
        }
    }
}
