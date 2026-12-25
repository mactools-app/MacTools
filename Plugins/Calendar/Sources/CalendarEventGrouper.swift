import Foundation
import MacToolsPluginKit

enum CalendarEventGrouper {
    static func group(
        events: [CalendarEventInput],
        visibleDates: [Date],
        calendar: Calendar,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) -> [Date: [CalendarEventSummary]] {
        let dayStarts = visibleDates.map { calendar.startOfDay(for: $0) }
        let locale = PluginRuntimeLocalization.locale
        var grouped = Dictionary(uniqueKeysWithValues: dayStarts.map { ($0, [CalendarEventSummary]()) })

        for event in events {
            for dayStart in dayStarts where overlaps(event: event, dayStart: dayStart, calendar: calendar) {
                grouped[dayStart, default: []].append(
                    summary(
                        for: event,
                        dayStart: dayStart,
                        calendar: calendar,
                        localization: localization,
                        locale: locale
                    )
                )
            }
        }

        return grouped.mapValues { summaries in
            summaries.sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay {
                    return lhs.isAllDay && !rhs.isAllDay
                }

                if lhs.isCompleted != rhs.isCompleted {
                    return !lhs.isCompleted && rhs.isCompleted
                }

                if lhs.startDate != rhs.startDate {
                    return lhs.startDate < rhs.startDate
                }

                return lhs.title.localizedCompare(rhs.title) == .orderedAscending
            }
        }
    }

    private static func overlaps(event: CalendarEventInput, dayStart: Date, calendar: Calendar) -> Bool {
        guard let nextDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return false
        }

        let eventEnd = normalizedEndDate(for: event, calendar: calendar)
        return event.startDate < nextDayStart && eventEnd > dayStart
    }

    private static func summary(
        for event: CalendarEventInput,
        dayStart: Date,
        calendar: Calendar,
        localization: PluginLocalization,
        locale: Locale
    ) -> CalendarEventSummary {
        CalendarEventSummary(
            id: "\(event.id)-\(CalendarComponentCalendars.dayID(for: dayStart, calendar: calendar))",
            title: event.title.isEmpty
                ? localization.string(
                    event.kind == .reminder ? "reminder.untitled" : "event.untitled",
                    defaultValue: event.kind == .reminder ? "未命名提醒事项" : "未命名日程"
                )
                : event.title,
            timeText: timeText(for: event, dayStart: dayStart, calendar: calendar, localization: localization, locale: locale),
            startDate: event.startDate,
            endDate: normalizedEndDate(for: event, calendar: calendar),
            isAllDay: event.isAllDay,
            color: event.color,
            calendarTitle: event.calendarTitle,
            kind: event.kind,
            isCompleted: event.isCompleted
        )
    }

    private static func normalizedEndDate(for event: CalendarEventInput, calendar: Calendar) -> Date {
        if event.endDate > event.startDate {
            return event.endDate
        }

        return calendar.date(byAdding: .minute, value: 1, to: event.startDate) ?? event.startDate
    }

    private static func timeText(
        for event: CalendarEventInput,
        dayStart: Date,
        calendar: Calendar,
        localization: PluginLocalization,
        locale: Locale
    ) -> String {
        guard !event.isAllDay else {
            return localization.string("event.allDay", defaultValue: "全天")
        }

        // A reminder only carries a single due (start) time. An event whose end
        // equals its start also represents a single point in time. Show the
        // start time alone in both cases instead of a synthetic one-minute range.
        if event.kind == .reminder || event.endDate <= event.startDate {
            return formatTime(event.startDate, locale: locale)
        }

        let endDate = normalizedEndDate(for: event, calendar: calendar)
        let nextDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let visibleStart = max(event.startDate, dayStart)
        let visibleEnd = min(endDate, nextDayStart)

        if visibleStart >= visibleEnd {
            return formatTime(event.startDate, locale: locale)
        }

        return "\(formatTime(visibleStart, locale: locale))–\(formatTime(visibleEnd, locale: locale))"
    }

    private static func formatTime(_ date: Date, locale: Locale) -> String {
        CalendarDateFormatterCache.shared.string(
            from: date,
            dateStyle: .none,
            timeStyle: .short,
            locale: locale
        )
    }
}
