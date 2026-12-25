import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import CalendarPlugin

final class CalendarHolidayProviderTests: XCTestCase {
    func testDecodesSupportedHolidayKindsAndIgnoresUnknownDates() throws {
        let calendar = Self.makeCalendar()
        let provider = try CalendarHolidayProvider(
            data: #"{"2026":{"0101":2,"0104":1,"0201":9}}"#.data(using: .utf8)!
        )

        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 1, calendar: calendar), calendar: calendar),
            .holiday
        )
        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 4, calendar: calendar), calendar: calendar),
            .workday
        )
        XCTAssertNil(provider.kind(for: try Self.date(year: 2026, month: 2, day: 1, calendar: calendar), calendar: calendar))
        XCTAssertNil(provider.kind(for: try Self.date(year: 2027, month: 1, day: 1, calendar: calendar), calendar: calendar))
    }

    @MainActor
    func testBundledProviderReadsFromPluginResourceContext() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let resourcesDirectory = directory.appendingPathComponent("CalendarPluginResources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDirectory, withIntermediateDirectories: true)
        try #"{"2026":{"0501":2}}"#.write(
            to: resourcesDirectory.appendingPathComponent("ChinaHolidayOverrides.json"),
            atomically: true,
            encoding: .utf8
        )
        let bundle = try XCTUnwrap(Bundle(url: directory))
        let provider = CalendarHolidayProvider.bundled(
            context: PluginRuntimeContext(
                pluginID: "calendar",
                resourceBundle: bundle,
                resourceSubdirectory: "CalendarPluginResources"
            )
        )
        let calendar = Self.makeCalendar()

        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 2026, month: 5, day: 1, calendar: calendar), calendar: calendar),
            .holiday
        )
    }

    func testHandlesLeapDayAndIgnoresInvalidCalendarDates() throws {
        let calendar = Self.makeCalendar()
        let denseProvider = try CalendarHolidayProvider(
            data: #"""
            {
              "2024": {"0229": 2, "0431": 1},
              "2025": {"0229": 2, "1231": 1},
              "2026": {"0101": 2}
            }
            """#.data(using: .utf8)!
        )

        XCTAssertNil(
            denseProvider.kind(for: try Self.date(year: 2024, month: 2, day: 28, calendar: calendar), calendar: calendar)
        )
        XCTAssertEqual(
            denseProvider.kind(for: try Self.date(year: 2024, month: 2, day: 29, calendar: calendar), calendar: calendar),
            .holiday
        )
        XCTAssertNil(
            denseProvider.kind(for: try Self.date(year: 2024, month: 3, day: 1, calendar: calendar), calendar: calendar)
        )
        XCTAssertNil(
            denseProvider.kind(for: try Self.date(year: 2024, month: 5, day: 1, calendar: calendar), calendar: calendar)
        )
        XCTAssertNil(
            denseProvider.kind(for: try Self.date(year: 2025, month: 3, day: 1, calendar: calendar), calendar: calendar)
        )

        let sparseProvider = try CalendarHolidayProvider(
            data: #"""
            {
              "1900": {"0229": 2, "0301": 1},
              "2000": {"0229": 2},
              "2100": {"0229": 2, "0301": 1}
            }
            """#.data(using: .utf8)!
        )

        XCTAssertEqual(
            sparseProvider.kind(for: try Self.date(year: 1900, month: 3, day: 1, calendar: calendar), calendar: calendar),
            .workday
        )
        XCTAssertEqual(
            sparseProvider.kind(for: try Self.date(year: 2000, month: 2, day: 29, calendar: calendar), calendar: calendar),
            .holiday
        )
        XCTAssertEqual(
            sparseProvider.kind(for: try Self.date(year: 2100, month: 3, day: 1, calendar: calendar), calendar: calendar),
            .workday
        )
    }

    func testResolvesCrossYearLeapDayAndDSTBoundariesAcrossTimeZones() throws {
        let utcCalendar = Self.makeCalendar(timeZone: TimeZone(secondsFromGMT: 0)!)
        let shanghaiCalendar = Self.makeCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let losAngelesCalendar = Self.makeCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles")))
        let newYorkCalendar = Self.makeCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "America/New_York")))

        let provider = try CalendarHolidayProvider(
            data: #"""
            {
              "1969": {"1231": 2},
              "1970": {"0101": 1},
              "2000": {"1231": 1},
              "2001": {"0101": 2},
              "2024": {"0229": 2},
              "2025": {"1231": 1},
              "2026": {"0101": 2, "0308": 1}
            }
            """#.data(using: .utf8)!
        )

        let dec31LateUTC = try XCTUnwrap(
            utcCalendar.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 18))
        )
        XCTAssertEqual(provider.kind(for: dec31LateUTC, calendar: utcCalendar), .workday)
        XCTAssertEqual(provider.kind(for: dec31LateUTC, calendar: losAngelesCalendar), .workday)
        XCTAssertEqual(provider.kind(for: dec31LateUTC, calendar: shanghaiCalendar), .holiday)

        let shanghai2026Midnight = try Self.date(year: 2026, month: 1, day: 1, calendar: shanghaiCalendar)
        let shanghaiSubMicroBeforeMidnight = Date(
            timeIntervalSinceReferenceDate: shanghai2026Midnight.timeIntervalSinceReferenceDate.nextDown
        )
        XCTAssertEqual(provider.kind(for: shanghaiSubMicroBeforeMidnight, calendar: shanghaiCalendar), .workday)
        XCTAssertEqual(provider.kind(for: Date(timeIntervalSinceReferenceDate: -1e-9), calendar: utcCalendar), .workday)
        XCTAssertEqual(provider.kind(for: Date(timeIntervalSinceReferenceDate: 0), calendar: utcCalendar), .holiday)

        let feb28LateUTC = try XCTUnwrap(
            utcCalendar.date(from: DateComponents(year: 2024, month: 2, day: 28, hour: 20))
        )
        XCTAssertNil(provider.kind(for: feb28LateUTC, calendar: utcCalendar))
        XCTAssertEqual(provider.kind(for: feb28LateUTC, calendar: shanghaiCalendar), .holiday)

        XCTAssertEqual(provider.kind(for: Date(timeIntervalSince1970: -0.5), calendar: utcCalendar), .holiday)
        XCTAssertEqual(provider.kind(for: Date(timeIntervalSince1970: 0), calendar: utcCalendar), .workday)

        let beforeDST = try XCTUnwrap(
            newYorkCalendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 1, minute: 30))
        )
        let afterDST = try XCTUnwrap(
            newYorkCalendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 3, minute: 30))
        )
        XCTAssertEqual(provider.kind(for: beforeDST, calendar: newYorkCalendar), .workday)
        XCTAssertEqual(provider.kind(for: afterDST, calendar: newYorkCalendar), .workday)
    }

    func testIgnoresNonCanonicalKeysAndSupportsNonGregorianAndHistoricalCalendars() throws {
        let gregorian = Self.makeCalendar()
        let provider = try CalendarHolidayProvider(
            data: #"""
            {
              "1582": {"1004": 2},
              "2026": {"0101": 2, "101": 1, "01010": 1, "abcd": 2},
              "02026": {"0101": 1, "0102": 2},
              "+2026": {"0103": 2},
              "2569": {"0101": 1}
            }
            """#.data(using: .utf8)!
        )

        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 1582, month: 10, day: 4, calendar: gregorian), calendar: gregorian),
            .holiday
        )
        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 1, calendar: gregorian), calendar: gregorian),
            .holiday
        )
        XCTAssertNil(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 2, calendar: gregorian), calendar: gregorian)
        )
        XCTAssertNil(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 3, calendar: gregorian), calendar: gregorian)
        )
        XCTAssertNil(provider.kind(for: .distantPast, calendar: gregorian))
        XCTAssertNil(provider.kind(for: .distantFuture, calendar: gregorian))

        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(
            provider.kind(for: try Self.date(year: 2026, month: 1, day: 1, calendar: gregorian), calendar: buddhist),
            .workday
        )
    }

    private static func makeCalendar(timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func date(year: Int, month: Int, day: Int, calendar: Calendar) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day)))
    }
}
