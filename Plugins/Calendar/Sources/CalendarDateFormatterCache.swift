import Foundation

final class CalendarDateFormatterCache: @unchecked Sendable {
    static let shared = CalendarDateFormatterCache()

    private enum Format: Hashable, Sendable {
        case styles(date: UInt, time: UInt)
        case template(String)
    }

    private enum LocaleKey: Hashable, Sendable {
        case autoupdatingCurrent(identifier: String)
        case current(identifier: String)
        case fixed(Locale)

        init(_ locale: Locale) {
            if locale == .autoupdatingCurrent {
                self = .autoupdatingCurrent(identifier: locale.identifier)
            } else if locale == .current {
                self = .current(identifier: locale.identifier)
            } else {
                self = .fixed(locale)
            }
        }
    }

    private enum CalendarKey: Hashable, Sendable {
        case inherited(Calendar.Identifier, firstWeekday: Int)
        case explicit(Calendar.Identifier, firstWeekday: Int)
    }

    private struct Key: Hashable, Sendable {
        let format: Format
        let locale: LocaleKey
        let calendar: CalendarKey
        let timeZoneIdentifier: String
    }

    private struct IntervalKey: Hashable, Sendable {
        let template: String
        let locale: LocaleKey
        let calendar: CalendarKey
        let timeZoneIdentifier: String
    }

    private static let gregorianCalendar = Calendar(identifier: .gregorian)

    private let lock = NSLock()
    private let maxEntries: Int
    private let notificationCenter: NotificationCenter
    private var localeChangeObserver: NSObjectProtocol?
    private var formatters: [Key: DateFormatter] = [:]
    private var intervalFormatters: [IntervalKey: DateIntervalFormatter] = [:]
    private var weekdaySymbolsByLocale: [LocaleKey: [String]] = [:]

    init(
        maxEntries: Int = 128,
        notificationCenter: NotificationCenter = .default
    ) {
        self.maxEntries = max(1, maxEntries)
        self.notificationCenter = notificationCenter
        self.localeChangeObserver = notificationCenter.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearAll()
        }
    }

    deinit {
        if let localeChangeObserver {
            notificationCenter.removeObserver(localeChangeObserver)
        }
    }

    func string(
        from date: Date,
        dateStyle: DateFormatter.Style,
        timeStyle: DateFormatter.Style,
        locale: Locale,
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil
    ) -> String {
        let resolved = resolveContext(calendar: calendar, timeZone: timeZone)
        let key = Key(
            format: .styles(date: dateStyle.rawValue, time: timeStyle.rawValue),
            locale: LocaleKey(locale),
            calendar: resolved.calendarKey,
            timeZoneIdentifier: resolved.timeZone.identifier
        )

        return lock.withLock {
            let formatter = cachedFormatter(for: key) {
                let formatter = DateFormatter()
                formatter.locale = locale
                if let calendar {
                    formatter.calendar = calendar
                }
                formatter.timeZone = resolved.timeZone
                formatter.dateStyle = dateStyle
                formatter.timeStyle = timeStyle
                return formatter
            }
            return formatter.string(from: date)
        }
    }

    func string(
        from date: Date,
        template: String,
        locale: Locale,
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil
    ) -> String {
        let resolved = resolveContext(calendar: calendar, timeZone: timeZone)
        let key = Key(
            format: .template(template),
            locale: LocaleKey(locale),
            calendar: resolved.calendarKey,
            timeZoneIdentifier: resolved.timeZone.identifier
        )

        return lock.withLock {
            let formatter = cachedFormatter(for: key) {
                let formatter = DateFormatter()
                formatter.locale = locale
                if let calendar {
                    formatter.calendar = calendar
                }
                formatter.timeZone = resolved.timeZone
                formatter.setLocalizedDateFormatFromTemplate(template)
                return formatter
            }
            return formatter.string(from: date)
        }
    }

    func intervalString(
        from startDate: Date,
        to endDate: Date,
        template: String,
        locale: Locale,
        timeZone: TimeZone? = nil
    ) -> String {
        let resolved = resolveContext(calendar: nil, timeZone: timeZone)
        let key = IntervalKey(
            template: template,
            locale: LocaleKey(locale),
            calendar: resolved.calendarKey,
            timeZoneIdentifier: resolved.timeZone.identifier
        )

        return lock.withLock {
            let formatter: DateIntervalFormatter
            if let existing = intervalFormatters[key] {
                formatter = existing
            } else {
                if intervalFormatters.count >= maxEntries {
                    intervalFormatters.removeAll(keepingCapacity: true)
                }
                let created = DateIntervalFormatter()
                created.locale = locale
                created.timeZone = resolved.timeZone
                created.dateTemplate = template
                intervalFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: startDate, to: endDate)
        }
    }

    func weekdaySymbols(locale: Locale) -> [String] {
        let key = LocaleKey(locale)

        return lock.withLock {
            if let existing = weekdaySymbolsByLocale[key] {
                return existing
            }
            if weekdaySymbolsByLocale.count >= maxEntries {
                weekdaySymbolsByLocale.removeAll(keepingCapacity: true)
            }
            let formatter = DateFormatter()
            formatter.calendar = Self.gregorianCalendar
            formatter.locale = locale
            let symbols = formatter.weekdaySymbols ?? []
            weekdaySymbolsByLocale[key] = symbols
            return symbols
        }
    }

    var cachedFormatterCount: Int {
        lock.withLock { formatters.count }
    }

    private func clearAll() {
        lock.withLock {
            formatters.removeAll()
            intervalFormatters.removeAll()
            weekdaySymbolsByLocale.removeAll()
        }
    }

    private func resolveContext(
        calendar: Calendar?,
        timeZone: TimeZone?
    ) -> (calendarKey: CalendarKey, timeZone: TimeZone) {
        let resolvedTimeZone = timeZone ?? NSTimeZone.default
        if let calendar {
            return (
                .explicit(calendar.identifier, firstWeekday: calendar.firstWeekday),
                resolvedTimeZone
            )
        }
        let currentCalendar = Calendar.current
        return (
            .inherited(currentCalendar.identifier, firstWeekday: currentCalendar.firstWeekday),
            resolvedTimeZone
        )
    }

    private func cachedFormatter(for key: Key, create: () -> DateFormatter) -> DateFormatter {
        if let existing = formatters[key] {
            return existing
        }
        if formatters.count >= maxEntries {
            formatters.removeAll(keepingCapacity: true)
        }
        let created = create()
        formatters[key] = created
        return created
    }
}
