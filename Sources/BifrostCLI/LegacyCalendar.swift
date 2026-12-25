import Foundation
import BifrostCore

/// Compatibility with the existing apple-calendar skill's arguments and JSON contract.
struct LegacyCalendar {
    static func occurrenceDate(_ text: String, style: Date.ISO8601FormatStyle, formatter: ISO8601DateFormatter) -> Date? {
        // FormatStyle parsing is more lenient about fractional seconds and invalid
        // clock fields. Only fast-path an exact round trip in the response zone;
        // retain the existing parser's acceptance/rejection for all other inputs.
        if let date = try? style.parse(text), style.format(date) == text { return date }
        return formatter.date(from: text)
    }

    /// The first instant of a `yyyy-MM-dd` day. Clock changes at midnight make some days start at 01:00.
    static func startOfDay(_ text: String, in calendar: Calendar) -> Date? {
        let day = dayFormatter(calendar)
        // Strict parsing rejects a day without a midnight. Parse leniently and
        // let the round trip reject dates that do not exist.
        day.isLenient = true
        guard text.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil,
              let date = day.date(from: text), day.string(from: date) == text else { return nil }
        return calendar.startOfDay(for: date)
    }

    static func startOfDay(_ days: Int, after date: Date, in calendar: Calendar) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: days, to: date)!)
    }

    /// The exclusive end of a range given by either its inclusive last day or its length.
    static func rangeEnd(start: Date, lastDay: Date?, days: Int, in calendar: Calendar) throws -> Date {
        if let lastDay, lastDay < start { throw BridgeError("invalid_range", "--end must be on or after --start.") }
        let end = lastDay.map { startOfDay(1, after: $0, in: calendar) } ?? startOfDay(days, after: start, in: calendar)
        guard end <= startOfDay(3660, after: start, in: calendar) else { throw BridgeError("invalid_range", "Use 1 through 3660 days per compatibility query.") }
        return end
    }

    private static func dayFormatter(_ calendar: Calendar) -> DateFormatter {
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = calendar; day.timeZone = calendar.timeZone; day.dateFormat = "yyyy-MM-dd"
        return day
    }

    static func run(_ arguments: [String]) throws {
        var startText: String?, endText: String?, days: Int?, names: [String] = []
        var zone = TimeZone.current, list = false, index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--help" || argument == "-h" {
                print("bifrost apple-calendar [--start YYYY-MM-DD] [--end YYYY-MM-DD | --days N] [--timezone IANA] [--calendar NAME ...] [--list-calendars]"); return
            }
            if argument == "--list-calendars" { list = true; index += 1; continue }
            if ["--start", "--end", "--days", "--timezone", "--calendar"].contains(argument) {
                guard index + 1 < arguments.count else { throw BridgeError("invalid_arguments", "Missing value for \(argument).") }
                let value = arguments[index + 1]
                switch argument {
                case "--start": startText = value
                case "--end": endText = value
                case "--days": guard let count = Int(value), (1...3660).contains(count) else { throw BridgeError("invalid_arguments", "--days must be 1 through 3660.") }; days = count
                case "--timezone": guard let value = TimeZone(identifier: value) else { throw BridgeError("invalid_arguments", "Unknown IANA time zone.") }; zone = value
                case "--calendar": names.append(value)
                default: preconditionFailure("Exhaustive option validation failed")
                }
                index += 2
            } else {
                guard !argument.hasPrefix("-") else { throw BridgeError("invalid_arguments", "Unknown option: \(argument)") }; names.append(argument); index += 1
            }
        }
        guard endText == nil || days == nil else { throw BridgeError("invalid_arguments", "--end and --days are mutually exclusive.") }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let day = dayFormatter(calendar)
        func parse(_ text: String) throws -> Date {
            guard let date = startOfDay(text, in: calendar) else { throw BridgeError("invalid_arguments", "Invalid date; expected YYYY-MM-DD.") }
            return date
        }
        let now = Date(), today = calendar.startOfDay(for: now)
        let start = try startText.map(parse) ?? today
        let end = try rangeEnd(start: start, lastDay: endText.map(parse), days: days ?? 2, in: calendar)
        let listing = try BridgeClient.call("calendar.list") as? [String: Any] ?? [:]
        let all = listing["calendars"] as? [[String: Any]] ?? []
        let requested = Set(names.map { $0.lowercased() })
        let selected = names.isEmpty ? all : all.filter { requested.contains(($0["name"] as? String ?? "").lowercased()) }
        let found = Set(selected.compactMap { ($0["name"] as? String)?.lowercased() })
        guard requested.isSubset(of: found) else { throw BridgeError("unknown_calendar", "Unknown calendar name. Available: \(all.compactMap { $0["name"] as? String }.sorted().joined(separator: ", "))") }
        let selectedNames = selected.compactMap { $0["name"] as? String }.sorted()
        if list { try output(["calendars": selectedNames]); return }
        let ids = selected.compactMap { $0["id"] as? String }, formatter = ISO8601DateFormatter(); formatter.timeZone = zone
        let timestampStyle = Date.ISO8601FormatStyle(timeZone: zone).timeZoneSeparator(.colon)
        func occurrences(_ first: Date, _ last: Date) throws -> [CalendarOccurrenceProjection] {
            guard !ids.isEmpty else { throw BridgeError("no_calendar_coverage", "No calendars are available. Verify Calendar setup before reporting an empty agenda.") }
            var records: [String: CalendarOccurrenceProjection] = [:], cursor = first
            while cursor < last {
                let upper = min(calendar.date(byAdding: .day, value: 365, to: cursor)!, last)
                let response = try BridgeClient.call("calendar.events", ["start": formatter.string(from: cursor), "end": formatter.string(from: upper), "calendarIDs": ids, "timezone": zone.identifier]) as? [String: Any] ?? [:]
                for event in response["events"] as? [[String: Any]] ?? [] {
                    guard let id = event["id"] as? String else { throw BridgeError("invalid_response", "Calendar occurrence has no identifier.") }
                    guard let start = event["start"] as? String, let date = occurrenceDate(start, style: timestampStyle, formatter: formatter) else { throw BridgeError("invalid_response", "Calendar occurrence has an invalid start time.") }
                    guard let end = event["end"] as? String, let endDate = occurrenceDate(end, style: timestampStyle, formatter: formatter) else { throw BridgeError("invalid_response", "Calendar occurrence has an invalid end time.") }
                    records[id] = CalendarOccurrenceProjection(start: date, end: endDate, row: event)
                }
                cursor = upper
            }
            return records.sorted { left, right in
                left.value.start == right.value.start ? left.key < right.key : left.value.start < right.value.start
            }.map(\.value)
        }
        func rows(_ occurrences: [CalendarOccurrenceProjection]) -> [[String: Any]] {
            occurrences.map { occurrence in
                let event = occurrence.row
                return ["calendar": event["calendar"] ?? "", "title": event["title"] ?? "", "start": event["start"] ?? "", "end": event["end"] ?? "", "isAllDay": event["isAllDay"] ?? false, "availability": event["availability"] ?? "unknown", "recurring": event["recurring"] ?? false, "recurrence": event["recurrence"] ?? NSNull(), "status": event["status"] ?? "unknown"]
            }
        }
        let range = try occurrences(start, end)
        func dayRows(_ first: Date, _ last: Date) throws -> [[String: Any]] {
            // Only reuse a fully covered interval. Historical/custom ranges still
            // fetch the independent today/tomorrow sections when necessary.
            if first >= start, last <= end {
                return rows(range.filter { $0.overlaps(start: first, end: last) })
            }
            return rows(try occurrences(first, last))
        }
        let tomorrow = startOfDay(1, after: today, in: calendar), afterTomorrow = startOfDay(2, after: today, in: calendar)
        try output(["timezone": zone.identifier, "now": formatter.string(from: now), "calendars": selectedNames,
                    "range": ["start": day.string(from: start), "end": day.string(from: calendar.date(byAdding: .day, value: -1, to: end)!), "events": rows(range)],
                    "today": try dayRows(today, tomorrow), "tomorrow": try dayRows(tomorrow, afterTomorrow)])
    }
}
