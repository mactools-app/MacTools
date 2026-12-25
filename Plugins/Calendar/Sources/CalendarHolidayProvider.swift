import Foundation
import MacToolsPluginKit

struct CalendarHolidayProvider: Sendable {
    private typealias RawData = [String: [String: Int]]

    private struct DateKey: Hashable, Sendable {
        let year: Int
        let month: Int
        let day: Int
    }

    private struct GregorianIndex: Sendable {
        enum Storage: Sendable {
            case dense(minDay: Int64, kinds: [CalendarHolidayKind?])
            case sparse([Int64: CalendarHolidayKind])
        }

        let minTimestamp: TimeInterval
        let maxTimestamp: TimeInterval
        let storage: Storage

        func kind(for referenceDay: Int64) -> CalendarHolidayKind? {
            switch storage {
            case let .dense(minDay, kinds):
                let offset = referenceDay - minDay
                guard offset >= 0, offset < Int64(kinds.count) else {
                    return nil
                }
                return kinds[Int(offset)]
            case let .sparse(map):
                return map[referenceDay]
            }
        }
    }

    private static let secondsPerDay: Int64 = 86_400
    private static let secondsPerDayInterval = TimeInterval(secondsPerDay)
    private static let timestampMarginDays: Int64 = 2
    private static let maxDenseDaySpan: Int64 = 36_600
    private static let minFastGregorianYear = 1583
    private static let maxFastGregorianYear = 9999
    private static let gregorianFastPathStartTimestamp: TimeInterval =
        TimeInterval(gregorianReferenceDay(year: minFastGregorianYear, month: 1, day: 1) + timestampMarginDays)
            * secondsPerDayInterval
    private static let gregorianFastPathEndTimestamp: TimeInterval =
        TimeInterval(gregorianReferenceDay(year: maxFastGregorianYear, month: 12, day: 31) - timestampMarginDays)
            * secondsPerDayInterval

    static let empty = CalendarHolidayProvider()

    private let recordsByDateKey: [DateKey: CalendarHolidayKind]
    private let gregorianIndex: GregorianIndex?
    private let hasOutsideFastGregorianRange: Bool

    init(data: Data) throws {
        let rawData = try JSONDecoder().decode(RawData.self, from: data)

        var recordsByDateKey: [DateKey: CalendarHolidayKind] = [:]
        var gregorianEntries: [(referenceDay: Int64, kind: CalendarHolidayKind)] = []
        var minReferenceDay = Int64.max
        var maxReferenceDay = Int64.min
        var hasOutsideFastGregorianRange = false

        for (yearKey, days) in rawData {
            guard let year = Self.parseCanonicalYear(yearKey) else {
                continue
            }

            let isFastGregorianYear =
                year >= Self.minFastGregorianYear && year <= Self.maxFastGregorianYear

            for (monthDayKey, rawValue) in days {
                guard let kind = CalendarHolidayKind(rawValue: rawValue),
                      let (month, day) = Self.parseMonthDay(monthDayKey) else {
                    continue
                }

                recordsByDateKey[DateKey(year: year, month: month, day: day)] = kind

                if isFastGregorianYear {
                    guard day <= Self.daysInGregorianMonth(year: year, month: month) else {
                        continue
                    }
                    let referenceDay = Self.gregorianReferenceDay(year: year, month: month, day: day)
                    gregorianEntries.append((referenceDay, kind))
                    if referenceDay < minReferenceDay { minReferenceDay = referenceDay }
                    if referenceDay > maxReferenceDay { maxReferenceDay = referenceDay }
                } else {
                    hasOutsideFastGregorianRange = true
                }
            }
        }

        self.recordsByDateKey = recordsByDateKey
        self.hasOutsideFastGregorianRange = hasOutsideFastGregorianRange

        if gregorianEntries.isEmpty {
            self.gregorianIndex = nil
        } else {
            let span = maxReferenceDay - minReferenceDay + 1
            let storage: GregorianIndex.Storage
            if span <= Self.maxDenseDaySpan {
                var table = [CalendarHolidayKind?](repeating: nil, count: Int(span))
                for entry in gregorianEntries {
                    table[Int(entry.referenceDay - minReferenceDay)] = entry.kind
                }
                storage = .dense(minDay: minReferenceDay, kinds: table)
            } else {
                var map: [Int64: CalendarHolidayKind] = [:]
                map.reserveCapacity(gregorianEntries.count)
                for entry in gregorianEntries {
                    map[entry.referenceDay] = entry.kind
                }
                storage = .sparse(map)
            }

            self.gregorianIndex = GregorianIndex(
                minTimestamp: TimeInterval(minReferenceDay - Self.timestampMarginDays) * Self.secondsPerDayInterval,
                maxTimestamp: TimeInterval(maxReferenceDay + 1 + Self.timestampMarginDays) * Self.secondsPerDayInterval,
                storage: storage
            )
        }
    }

    private init() {
        self.recordsByDateKey = [:]
        self.gregorianIndex = nil
        self.hasOutsideFastGregorianRange = false
    }

    @MainActor
    static func bundled(context: PluginRuntimeContext) -> CalendarHolidayProvider {
        guard let url = context.resourceURL(forResource: "ChinaHolidayOverrides", withExtension: "json") else {
            return .empty
        }

        do {
            let data = try Data(contentsOf: url)
            return try CalendarHolidayProvider(data: data)
        } catch {
            return .empty
        }
    }

    func kind(for date: Date, calendar: Calendar) -> CalendarHolidayKind? {
        if recordsByDateKey.isEmpty {
            return nil
        }

        let identifier = calendar.identifier
        if identifier == .gregorian || identifier == .iso8601 {
            let timestamp = date.timeIntervalSinceReferenceDate
            if !hasOutsideFastGregorianRange
                || (timestamp >= Self.gregorianFastPathStartTimestamp
                    && timestamp < Self.gregorianFastPathEndTimestamp) {
                return fastGregorianKind(for: date, timestamp: timestamp, calendar: calendar)
            }
        }

        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }

        return recordsByDateKey[DateKey(year: year, month: month, day: day)]
    }

    private func fastGregorianKind(
        for date: Date,
        timestamp: TimeInterval,
        calendar: Calendar
    ) -> CalendarHolidayKind? {
        guard let index = gregorianIndex,
              timestamp >= index.minTimestamp,
              timestamp < index.maxTimestamp else {
            return nil
        }

        let offsetSeconds = calendar.timeZone.secondsFromGMT(for: date)
        let localSeconds = Int64(floor(timestamp)) + Int64(offsetSeconds)
        let referenceDay = localSeconds >= 0
            ? localSeconds / Self.secondsPerDay
            : (localSeconds - (Self.secondsPerDay - 1)) / Self.secondsPerDay

        return index.kind(for: referenceDay)
    }

    private static func parseCanonicalYear(_ value: String) -> Int? {
        guard let year = Int(value), year >= 1, String(year) == value else {
            return nil
        }
        return year
    }

    private static func parseMonthDay(_ value: String) -> (month: Int, day: Int)? {
        let utf8 = value.utf8
        guard utf8.count == 4 else {
            return nil
        }

        var iterator = utf8.makeIterator()
        guard let b0 = iterator.next(),
              let b1 = iterator.next(),
              let b2 = iterator.next(),
              let b3 = iterator.next(),
              b0 >= 48, b0 <= 57,
              b1 >= 48, b1 <= 57,
              b2 >= 48, b2 <= 57,
              b3 >= 48, b3 <= 57 else {
            return nil
        }

        let month = Int(b0 - 48) * 10 + Int(b1 - 48)
        let day = Int(b2 - 48) * 10 + Int(b3 - 48)
        guard month >= 1, day >= 1 else {
            return nil
        }
        return (month, day)
    }

    private static func isGregorianLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInGregorianMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            return isGregorianLeapYear(year) ? 29 : 28
        default:
            return 0
        }
    }

    private static func gregorianReferenceDay(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let monthValue = Int64(month)
        let dayOfYear = (153 * (monthValue + (monthValue > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 730_791
    }
}
