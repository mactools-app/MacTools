import Foundation
import XCTest
@testable import KeyStatsPlugin

@MainActor
final class KeyStatsStoreTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testRecordsKeysAndTrackpadSessionsForToday() {
        let storage = KeyStatsMemoryStorage()
        let now = date(2026, 10, 19)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        store.recordKeyPress(keyCode: 0, name: "A")
        store.recordKeyPress(keyCode: 49, name: "Space")
        store.recordTrackpadUse()

        XCTAssertEqual(store.today.date, "2026-10-19")
        XCTAssertEqual(store.today.totalKeyPresses, 3)
        XCTAssertEqual(store.today.count(forKeyCode: 0), 2)
        XCTAssertEqual(store.today.trackpadUses, 1)
        XCTAssertEqual(store.today.sortedPresses.map(\.name), ["A", "Space"])
    }

    func testKeyPressesAreCountedByPhysicalKeyCodeAcrossLayouts() {
        let storage = KeyStatsMemoryStorage()
        let now = date(2026, 10, 19)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        store.recordKeyPress(keyCode: 0, name: "Ф")

        XCTAssertEqual(store.today.count(forKeyCode: 0), 2)
        XCTAssertEqual(store.today.usedKeyCount, 1)
        XCTAssertEqual(store.today.keyPresses.first?.name, "Ф")
    }

    func testPersistenceKeepsOnlySevenMostRecentDays() {
        let storage = KeyStatsMemoryStorage()
        var now = date(2026, 10, 12)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        for offset in 0..<9 {
            now = calendar.date(byAdding: .day, value: offset, to: date(2026, 10, 12))!
            store.recordKeyPress(keyCode: 0, name: "A")
            store.recordTrackpadUse()
        }

        store.flushPendingChanges()
        XCTAssertEqual(store.days.count, 7)
        XCTAssertNil(store.days["2026-10-12"])
        XCTAssertNotNil(store.days["2026-10-20"])

        let reloaded = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )
        XCTAssertEqual(reloaded.days.count, 7)
        XCTAssertEqual(reloaded.today.totalKeyPresses, 1)
        XCTAssertEqual(reloaded.today.trackpadUses, 1)
    }

    func testDayChangeStartsANewZeroedTodayAndKeepsHistory() {
        let storage = KeyStatsMemoryStorage()
        var now = date(2026, 10, 19)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        store.recordTrackpadUse()
        store.flushPendingChanges()

        now = date(2026, 10, 20)
        XCTAssertEqual(store.today.date, "2026-10-20")
        XCTAssertEqual(store.today.totalKeyPresses, 0)
        XCTAssertEqual(store.today.trackpadUses, 0)
        XCTAssertEqual(store.stats(for: "2026-10-19").totalKeyPresses, 1)
    }

    func testResetTodayKeepsPreviousDays() {
        let storage = KeyStatsMemoryStorage()
        var now = date(2026, 10, 18)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        now = date(2026, 10, 19)
        store.recordKeyPress(keyCode: 11, name: "B")
        store.recordTrackpadUse()

        XCTAssertEqual(store.resetToday(), .committed)
        XCTAssertEqual(store.today.totalKeyPresses, 0)
        XCTAssertEqual(store.today.trackpadUses, 0)
        XCTAssertEqual(store.stats(for: "2026-10-18").count(forKeyCode: 0), 1)
    }

    func testRecentDaysIncludesTodayAndFillsMissingDays() {
        let storage = KeyStatsMemoryStorage()
        let now = date(2026, 10, 19)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        let recent = store.recentDays(count: 7)

        XCTAssertEqual(recent.count, 7)
        XCTAssertEqual(recent.last?.date, "2026-10-19")
        XCTAssertEqual(recent.first?.date, "2026-10-13")
        XCTAssertEqual(recent.first?.totalKeyPresses, 0)
    }

    func testLegacyNamedCountsMigrateToPhysicalKeyCodes() throws {
        struct LegacyDay: Encodable {
            let date: String
            let keyPressCounts: [String: Int]
            let trackpadUses: Int
        }

        let storage = KeyStatsMemoryStorage()
        let now = date(2026, 10, 19)
        let legacy = [
            "2026-10-19": LegacyDay(
                date: "2026-10-19",
                keyPressCounts: ["A": 3, "Space": 1, "Ф": 2],
                trackpadUses: 1
            )
        ]
        storage.set(
            try JSONEncoder().encode(legacy),
            forKey: "key-stats.days.v1"
        )

        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        XCTAssertEqual(store.today.count(forKeyCode: 0), 3)
        XCTAssertEqual(store.today.count(forKeyCode: 49), 1)
        XCTAssertNil(store.today.sortedPresses.first { $0.name == "Ф" }?.keyCode)
    }

    func testLoadingPrunesDaysOutsideCalendarWindowAndPersistsCleanup() throws {
        let storage = KeyStatsMemoryStorage()
        var now = date(2026, 10, 1)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        store.flushPendingChanges()

        now = date(2026, 10, 20)
        let reloaded = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        XCTAssertTrue(reloaded.days.isEmpty)
        let data = try XCTUnwrap(storage.object(forKey: "key-stats.days.v1") as? Data)
        let persisted = try JSONDecoder().decode(
            [String: KeyStatsDailyStats].self,
            from: data
        )
        XCTAssertTrue(persisted.isEmpty)
    }

    func testDayChangePrunesExpiredDaysWithoutNewInput() {
        let storage = KeyStatsMemoryStorage()
        var now = date(2026, 10, 1)
        let store = KeyStatsStore(
            storage: storage,
            calendar: calendar,
            dateProvider: { now }
        )

        store.recordKeyPress(keyCode: 0, name: "A")
        store.flushPendingChanges()

        now = date(2026, 10, 20)
        store.flushPendingChanges()

        XCTAssertTrue(store.days.isEmpty)
    }

    func testDayKeyCacheHandlesRollbackAndLegacyUpgradeKeepsIndexConsistent() throws {
        struct LegacyDay: Encodable {
            let date: String
            let keyPressCounts: [String: Int]
            let trackpadUses: Int
        }
        let storage = KeyStatsMemoryStorage()
        let legacy = [
            "2026-10-19": LegacyDay(date: "2026-10-19", keyPressCounts: ["Ф": 2], trackpadUses: 0)
        ]
        storage.set(try JSONEncoder().encode(legacy), forKey: "key-stats.days.v1")

        var now = date(2026, 10, 19, hour: 12)
        let store = KeyStatsStore(storage: storage, calendar: calendar, dateProvider: { now })
        store.recordKeyPress(keyCode: 0, name: "Ф")
        store.recordKeyPress(keyCode: 0, name: "A")
        XCTAssertEqual(store.today.count(forKeyCode: 0), 4)
        XCTAssertEqual(store.today.usedKeyCount, 1)

        now = date(2026, 10, 18, hour: 23)
        store.recordKeyPress(keyCode: 1, name: "S")
        XCTAssertEqual(store.today.date, "2026-10-18")
        XCTAssertEqual(store.stats(for: "2026-10-18").count(forKeyCode: 1), 1)
        XCTAssertEqual(store.stats(for: "2026-10-19").count(forKeyCode: 0), 4)

        XCTAssertEqual(store.resetToday(), .committed)
        store.recordKeyPress(keyCode: 1, name: "S")
        XCTAssertEqual(store.today.count(forKeyCode: 1), 1)
    }

    func testFormattingCachesByLocale() {
        let sample = date(2026, 10, 19)
        let en = KeyStatsFormatting.monthDay(sample, locale: Locale(identifier: "en_US"))
        let zh = KeyStatsFormatting.monthDay(sample, locale: Locale(identifier: "zh_Hans"))
        XCTAssertNotEqual(en, zh)
        XCTAssertEqual(KeyStatsFormatting.monthDay(sample, locale: Locale(identifier: "en_US")), en)
        XCTAssertEqual(KeyStatsFormatting.compactMonthDay(sample, locale: Locale(identifier: "en_US")),
                       KeyStatsFormatting.compactMonthDay(sample, locale: Locale(identifier: "en_US")))
    }

    func testMidnightSpringForwardDSTUsesNextCalendarMidnight() throws {
        var havana = Calendar(identifier: .gregorian)
        havana.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Havana"))
        let springDay = try XCTUnwrap(havana.date(from: DateComponents(year: 2024, month: 3, day: 10, hour: 12)))
        let nextMidnightPlusMin = try XCTUnwrap(havana.date(from: DateComponents(year: 2024, month: 3, day: 11, hour: 0, minute: 30)))

        var now = springDay
        let store = KeyStatsStore(storage: KeyStatsMemoryStorage(), calendar: havana, dateProvider: { now })
        store.recordKeyPress(keyCode: 0, name: "A")
        XCTAssertEqual(store.today.date, "2024-03-10")

        now = nextMidnightPlusMin
        XCTAssertEqual(store.today.date, "2024-03-11")
    }

    func testDuplicateKeyCodeUpdatesFirstEntry() throws {
        let storage = KeyStatsMemoryStorage()
        let initial = [
            "2026-10-19": KeyStatsDailyStats(
                date: "2026-10-19",
                keyPresses: [
                    KeyStatsKeyPress(keyCode: 0, name: "a", count: 5),
                    KeyStatsKeyPress(keyCode: 0, name: "b", count: 3),
                ]
            )
        ]
        storage.set(try JSONEncoder().encode(initial), forKey: "key-stats.days.v1")
        let store = KeyStatsStore(storage: storage, calendar: calendar, dateProvider: { self.date(2026, 10, 19) })
        store.recordKeyPress(keyCode: 0, name: "A")
        XCTAssertEqual(store.today.count(forKeyCode: 0), 6)
        XCTAssertEqual(store.today.keyPresses[1].count, 3)
    }

    func testIslamicCalendarAndCrossDayFallBackDSTMatchCalendarComponents() throws {
        var islamic = Calendar(identifier: .islamic)
        islamic.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let iso = ISO8601DateFormatter()
        var now = try XCTUnwrap(iso.date(from: "2026-01-18T15:00:00Z"))
        let islamicStore = KeyStatsStore(storage: KeyStatsMemoryStorage(), calendar: islamic, dateProvider: { now })
        let expectedBefore = islamic.dateComponents([.year, .month, .day], from: now)
        XCTAssertEqual(
            islamicStore.today.date,
            String(format: "%04d-%02d-%02d", expectedBefore.year!, expectedBefore.month!, expectedBefore.day!)
        )
        now = try XCTUnwrap(iso.date(from: "2026-01-18T21:00:00Z"))
        let expectedAfter = islamic.dateComponents([.year, .month, .day], from: now)
        XCTAssertEqual(
            islamicStore.today.date,
            String(format: "%04d-%02d-%02d", expectedAfter.year!, expectedAfter.month!, expectedAfter.day!)
        )

        var gooseBay = Calendar(identifier: .gregorian)
        gooseBay.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Goose_Bay"))
        var dstNow = try XCTUnwrap(iso.date(from: "1988-10-30T02:00:00Z"))
        let dstStore = KeyStatsStore(storage: KeyStatsMemoryStorage(), calendar: gooseBay, dateProvider: { dstNow })
        XCTAssertEqual(dstStore.today.date, "1988-10-30")
        dstNow = try XCTUnwrap(iso.date(from: "1988-10-30T02:01:00Z"))
        XCTAssertEqual(dstStore.today.date, "1988-10-29")
    }
}
