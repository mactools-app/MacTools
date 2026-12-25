import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import CalendarPlugin

final class CalendarEventGrouperTests: XCTestCase {
    func testGroupsAllDayTimedAndCrossDayEventsByOverlappingDates() throws {
        let calendar = Self.makeCalendar()
        let april1 = try Self.date(year: 2026, month: 4, day: 1, hour: 0, calendar: calendar)
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let april3 = try Self.date(year: 2026, month: 4, day: 3, hour: 0, calendar: calendar)
        let visibleDates = [april1, april2, april3]
        let events = [
            CalendarEventInput(
                id: "timed",
                title: "Timed",
                startDate: try Self.date(year: 2026, month: 4, day: 1, hour: 10, calendar: calendar),
                endDate: try Self.date(year: 2026, month: 4, day: 1, hour: 11, calendar: calendar),
                isAllDay: false,
                color: .accent
            ),
            CalendarEventInput(
                id: "all-day",
                title: "All Day",
                startDate: april2,
                endDate: april3,
                isAllDay: true,
                color: .accent
            ),
            CalendarEventInput(
                id: "cross-day",
                title: "Cross Day",
                startDate: try Self.date(year: 2026, month: 4, day: 1, hour: 23, calendar: calendar),
                endDate: try Self.date(year: 2026, month: 4, day: 3, hour: 1, calendar: calendar),
                isAllDay: false,
                color: .accent
            )
        ]

        let grouped = CalendarEventGrouper.group(events: events, visibleDates: visibleDates, calendar: calendar)

        XCTAssertEqual(grouped[april1]?.map(\.title), ["Timed", "Cross Day"])
        XCTAssertEqual(grouped[april2]?.map(\.title), ["All Day", "Cross Day"])
        XCTAssertEqual(grouped[april3]?.map(\.title), ["Cross Day"])
    }

    func testZeroDurationEventsRemainVisibleOnStartDay() throws {
        let calendar = Self.makeCalendar()
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let noon = try Self.date(year: 2026, month: 4, day: 2, hour: 12, calendar: calendar)
        let event = CalendarEventInput(
            id: "zero",
            title: "Zero",
            startDate: noon,
            endDate: noon,
            isAllDay: false,
            color: .accent
        )

        let grouped = CalendarEventGrouper.group(events: [event], visibleDates: [april2], calendar: calendar)

        XCTAssertEqual(grouped[april2]?.map(\.title), ["Zero"])
    }

    func testRemindersKeepTheirKindAndAllDayPresentation() throws {
        let calendar = Self.makeCalendar()
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let reminder = CalendarEventInput(
            id: "reminder",
            title: "Pay bill",
            startDate: april2,
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 0, minute: 1, calendar: calendar),
            isAllDay: true,
            color: .accent,
            calendarTitle: "Home",
            kind: .reminder
        )

        let grouped = CalendarEventGrouper.group(events: [reminder], visibleDates: [april2], calendar: calendar)
        let summary = try XCTUnwrap(grouped[april2]?.first)

        XCTAssertEqual(summary.kind, .reminder)
        XCTAssertEqual(summary.timeText, "全天")
        XCTAssertEqual(summary.calendarTitle, "Home")
    }

    func testCompletedRemindersAreMarkedAndSortLast() throws {
        let calendar = Self.makeCalendar()
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let completed = CalendarEventInput(
            id: "completed",
            title: "Done",
            startDate: april2,
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 0, minute: 1, calendar: calendar),
            isAllDay: true,
            color: .accent,
            kind: .reminder,
            isCompleted: true
        )
        let pending = CalendarEventInput(
            id: "pending",
            title: "Pending",
            startDate: april2,
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 0, minute: 1, calendar: calendar),
            isAllDay: true,
            color: .accent,
            kind: .reminder
        )

        let grouped = CalendarEventGrouper.group(
            events: [completed, pending],
            visibleDates: [april2],
            calendar: calendar
        )
        let items = try XCTUnwrap(grouped[april2])

        XCTAssertEqual(items.map(\.title), ["Pending", "Done"])
        XCTAssertEqual(items.map(\.isCompleted), [false, true])
    }

    func testTimedReminderShowsOnlyStartTime() throws {
        let calendar = Self.makeCalendar()
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let reminder = CalendarEventInput(
            id: "timed-reminder",
            title: "Call dentist",
            startDate: try Self.date(year: 2026, month: 4, day: 2, hour: 10, calendar: calendar),
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 10, minute: 1, calendar: calendar),
            isAllDay: false,
            color: .accent,
            kind: .reminder
        )

        let grouped = CalendarEventGrouper.group(events: [reminder], visibleDates: [april2], calendar: calendar)
        let summary = try XCTUnwrap(grouped[april2]?.first)

        // A timed reminder has only a due time, so it must not render a range.
        // The assertion checks the range separator rather than a locale-specific
        // time string, which would vary between 12-hour and 24-hour locales.
        XCTAssertFalse(summary.timeText.contains("–"), "Reminder must not show an end-time range")
    }

    func testZeroDurationEventShowsOnlyStartTime() throws {
        let calendar = Self.makeCalendar()
        let april2 = try Self.date(year: 2026, month: 4, day: 2, hour: 0, calendar: calendar)
        let event = CalendarEventInput(
            id: "point-event",
            title: "Standup",
            startDate: try Self.date(year: 2026, month: 4, day: 2, hour: 9, calendar: calendar),
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 9, calendar: calendar),
            isAllDay: false,
            color: .accent
        )

        let grouped = CalendarEventGrouper.group(events: [event], visibleDates: [april2], calendar: calendar)
        let summary = try XCTUnwrap(grouped[april2]?.first)

        // An event that has only a start time must not render a one-minute range.
        XCTAssertFalse(summary.timeText.contains("–"), "Start-only event must not show an end-time range")

        // A real ranged event still renders a range, keeping the assertion above
        // meaningful (the separator is hard-coded by the renderer).
        let ranged = CalendarEventInput(
            id: "ranged",
            title: "Meeting",
            startDate: try Self.date(year: 2026, month: 4, day: 2, hour: 10, calendar: calendar),
            endDate: try Self.date(year: 2026, month: 4, day: 2, hour: 11, calendar: calendar),
            isAllDay: false,
            color: .accent
        )
        let rangedSummary = try XCTUnwrap(
            CalendarEventGrouper.group(events: [ranged], visibleDates: [april2], calendar: calendar)[april2]?.first
        )
        XCTAssertTrue(rangedSummary.timeText.contains("–"), "Ranged event should still render a range")
    }

    func testFormatterCacheMatchesFreshDateFormattersAcrossLocaleTimeZoneAndCalendarSwitches() throws {
        let notificationCenter = NotificationCenter()
        let cache = CalendarDateFormatterCache(maxEntries: 64, notificationCenter: notificationCenter)
        let utcCalendar = Self.makeCalendar()
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let sampleDate = try Self.date(year: 2026, month: 4, day: 1, hour: 8, calendar: utcCalendar)
        let endDate = try Self.date(year: 2026, month: 4, day: 3, hour: 8, calendar: utcCalendar)

        let locales = [
            Locale(identifier: "en_US"),
            Locale(identifier: "zh_Hans_CN"),
            Locale(identifier: "ja_JP"),
            Locale(identifier: "ja_JP@calendar=japanese"),
        ]

        for locale in locales {
            for timeZone in [utc, newYork, tokyo] {
                let expectedTime = Self.referenceStyleString(
                    from: sampleDate,
                    dateStyle: .none,
                    timeStyle: .short,
                    locale: locale,
                    timeZone: timeZone
                )
                XCTAssertEqual(
                    cache.string(from: sampleDate, dateStyle: .none, timeStyle: .short, locale: locale, timeZone: timeZone),
                    expectedTime
                )

                let expectedDate = Self.referenceTemplateString(
                    from: sampleDate,
                    template: "MMMd",
                    locale: locale,
                    timeZone: timeZone
                )
                XCTAssertEqual(
                    cache.string(from: sampleDate, template: "MMMd", locale: locale, timeZone: timeZone),
                    expectedDate
                )

                let expectedInterval = Self.referenceIntervalString(
                    from: sampleDate,
                    to: endDate,
                    template: "MMMd",
                    locale: locale,
                    timeZone: timeZone
                )
                XCTAssertEqual(
                    cache.intervalString(from: sampleDate, to: endDate, template: "MMMd", locale: locale, timeZone: timeZone),
                    expectedInterval
                )
            }
        }

        let originalTimeZone = NSTimeZone.default
        defer { NSTimeZone.default = originalTimeZone }
        NSTimeZone.default = tokyo

        var newYorkCalendar = Calendar(identifier: .gregorian)
        newYorkCalendar.timeZone = newYork
        let enUS = Locale(identifier: "en_US")
        XCTAssertEqual(
            cache.string(from: sampleDate, dateStyle: .none, timeStyle: .short, locale: enUS, calendar: newYorkCalendar),
            Self.referenceStyleString(from: sampleDate, dateStyle: .none, timeStyle: .short, locale: enUS, calendar: newYorkCalendar)
        )
        XCTAssertEqual(
            cache.string(from: sampleDate, template: "jmm", locale: enUS, calendar: newYorkCalendar),
            Self.referenceTemplateString(from: sampleDate, template: "jmm", locale: enUS, calendar: newYorkCalendar)
        )

        for calendarID in [Calendar.Identifier.gregorian, .japanese, .buddhist] {
            var calendar = Calendar(identifier: calendarID)
            calendar.timeZone = tokyo
            let locale = Locale(identifier: "ja_JP")
            let builder = CalendarMonthModelBuilder(calendar: calendar, displayLocale: locale)
            let model = builder.makeMonth(containing: sampleDate, today: sampleDate)
            let expectedTitle = Self.referenceTemplateString(
                from: model.displayedMonthStart,
                template: "yMMMM",
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
            XCTAssertEqual(model.title, expectedTitle)
        }

        let firstWeekdayCache = CalendarDateFormatterCache(maxEntries: 16)
        for firstWeekday in [1, 2] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = utc
            calendar.firstWeekday = firstWeekday
            XCTAssertEqual(
                firstWeekdayCache.string(from: sampleDate, template: "e", locale: enUS, calendar: calendar, timeZone: utc),
                Self.referenceTemplateString(from: sampleDate, template: "e", locale: enUS, calendar: calendar, timeZone: utc)
            )
        }
        XCTAssertEqual(firstWeekdayCache.cachedFormatterCount, 2)

        let localeKindCache = CalendarDateFormatterCache(maxEntries: 16)
        let fixedSystemLocale = Locale(identifier: Locale.current.identifier)
        _ = localeKindCache.string(from: sampleDate, dateStyle: .medium, timeStyle: .none, locale: fixedSystemLocale, timeZone: utc)
        _ = localeKindCache.string(from: sampleDate, dateStyle: .medium, timeStyle: .none, locale: .current, timeZone: utc)
        _ = localeKindCache.string(from: sampleDate, dateStyle: .medium, timeStyle: .none, locale: .autoupdatingCurrent, timeZone: utc)
        XCTAssertEqual(localeKindCache.cachedFormatterCount, 3)

        let bounded = CalendarDateFormatterCache(maxEntries: 3)
        _ = bounded.string(from: sampleDate, template: "MMMd", locale: enUS, timeZone: utc)
        _ = bounded.string(from: endDate, template: "MMMd", locale: enUS, timeZone: utc)
        XCTAssertEqual(bounded.cachedFormatterCount, 1)

        _ = bounded.string(from: sampleDate, template: "MMMd", locale: Locale(identifier: "zh_Hans_CN"), timeZone: utc)
        XCTAssertEqual(bounded.cachedFormatterCount, 2)

        _ = bounded.string(from: sampleDate, template: "MMMd", locale: enUS, timeZone: tokyo)
        XCTAssertEqual(bounded.cachedFormatterCount, 3)

        _ = bounded.string(from: sampleDate, template: "EEEE", locale: enUS, timeZone: utc)
        XCTAssertEqual(bounded.cachedFormatterCount, 1)

        XCTAssertGreaterThan(cache.cachedFormatterCount, 0)
        notificationCenter.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        XCTAssertEqual(cache.cachedFormatterCount, 0)
    }

    func testCalendarFormattingReflectsRuntimeLocaleAndDefaultTimeZoneSwitches() throws {
        let originalTimeZone = NSTimeZone.default
        let originalPreference = UserDefaults.standard.string(forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey)
        defer {
            NSTimeZone.default = originalTimeZone
            PluginRuntimeLocalization.source.setPreference(originalPreference)
        }

        let utcCalendar = Self.makeCalendar()
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let sampleDate = try Self.date(year: 2026, month: 4, day: 1, hour: 8, calendar: utcCalendar)
        let endDate = try Self.date(year: 2026, month: 4, day: 1, hour: 9, calendar: utcCalendar)
        let laterDate = try Self.date(year: 2026, month: 4, day: 3, hour: 8, calendar: utcCalendar)
        let localization = PluginLocalization(bundle: .main)

        var newYorkTimeText = ""
        var tokyoTimeText = ""
        var enWeekdayName = ""
        var zhWeekdayName = ""

        for preference in ["en", "system", "zh-Hans"] {
            PluginRuntimeLocalization.source.setPreference(preference)
            let runtimeLocale = PluginRuntimeLocalization.locale

            for timeZone in [newYork, tokyo] {
                NSTimeZone.default = timeZone
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                let dayStart = calendar.startOfDay(for: sampleDate)
                let event = CalendarEventInput(
                    id: "timed-\(preference)-\(timeZone.identifier)",
                    title: "Sync",
                    startDate: sampleDate,
                    endDate: endDate,
                    isAllDay: false,
                    color: .accent
                )

                let summary = try XCTUnwrap(
                    CalendarEventGrouper.group(
                        events: [event],
                        visibleDates: [dayStart],
                        calendar: calendar,
                        localization: localization
                    )[dayStart]?.first
                )
                let expectedRange = "\(Self.referenceStyleString(from: sampleDate, dateStyle: .none, timeStyle: .short, locale: runtimeLocale))–\(Self.referenceStyleString(from: endDate, dateStyle: .none, timeStyle: .short, locale: runtimeLocale))"
                XCTAssertEqual(summary.timeText, expectedRange)

                if preference == "en" {
                    if timeZone == newYork { newYorkTimeText = summary.timeText }
                    if timeZone == tokyo { tokyoTimeText = summary.timeText }
                }

                XCTAssertEqual(
                    CalendarAgendaPresentation.shortDate(sampleDate),
                    Self.referenceTemplateString(from: sampleDate, template: "MMMd", locale: runtimeLocale)
                )
                XCTAssertEqual(
                    CalendarAgendaPresentation.rangeText(dates: [sampleDate, laterDate]),
                    Self.referenceIntervalString(from: sampleDate, to: laterDate, template: "MMMd", locale: runtimeLocale)
                )
                let fourDaysLater = try XCTUnwrap(calendar.date(byAdding: .day, value: 4, to: dayStart))
                XCTAssertEqual(
                    CalendarAgendaPresentation.dayTitle(fourDaysLater, today: dayStart, localization: localization),
                    Self.referenceTemplateString(from: fourDaysLater, template: "EEEE", locale: runtimeLocale)
                )

                let dayModel = CalendarMonthModelBuilder(calendar: calendar).makeDay(for: dayStart, today: dayStart)
                XCTAssertEqual(
                    CalendarDayPresentation.dateTitle(for: dayModel),
                    Self.referenceStyleString(from: dayModel.date, dateStyle: .medium, timeStyle: .none, locale: runtimeLocale)
                )
            }

            let mondayName = CalendarWeekStartDay.monday.displayName(locale: runtimeLocale)
            let refFormatter = DateFormatter()
            refFormatter.calendar = Calendar(identifier: .gregorian)
            refFormatter.locale = runtimeLocale
            XCTAssertEqual(mondayName, refFormatter.weekdaySymbols[CalendarWeekStartDay.monday.calendarFirstWeekday - 1])
            if preference == "en" { enWeekdayName = mondayName }
            if preference == "zh-Hans" { zhWeekdayName = mondayName }
        }

        XCTAssertNotEqual(newYorkTimeText, tokyoTimeText)
        XCTAssertNotEqual(enWeekdayName, zhWeekdayName)
    }

    private static func referenceStyleString(
        from date: Date,
        dateStyle: DateFormatter.Style,
        timeStyle: DateFormatter.Style,
        locale: Locale,
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        if let calendar { formatter.calendar = calendar }
        if let timeZone { formatter.timeZone = timeZone }
        formatter.dateStyle = dateStyle
        formatter.timeStyle = timeStyle
        return formatter.string(from: date)
    }

    private static func referenceTemplateString(
        from date: Date,
        template: String,
        locale: Locale,
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        if let calendar { formatter.calendar = calendar }
        if let timeZone { formatter.timeZone = timeZone }
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    private static func referenceIntervalString(
        from start: Date,
        to end: Date,
        template: String,
        locale: Locale,
        timeZone: TimeZone? = nil
    ) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        if let timeZone { formatter.timeZone = timeZone }
        formatter.dateTemplate = template
        return formatter.string(from: start, to: end)
    }

    private static func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func date(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int = 0,
        calendar: Calendar
    ) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        )))
    }
}
