import Foundation

enum ChatDays {
    /// Include the first day even when the previous page has been released.
    static func starts(in rows: ArraySlice<ChatRow>, calendar: Calendar = .current) -> Set<ChatRow.ID> {
        var result = Set<ChatRow.ID>()
        var day: DateInterval?
        for row in rows {
            guard row.history == nil else { continue }
            if let day, row.date >= day.start, row.date < day.end { continue }
            day = calendar.dateInterval(of: .day, for: row.date)
            result.insert(row.id)
        }
        return result
    }

    static func title(of date: Date, now: Date, l: L, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return l("Today", "Oggi") }
        if let before = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: before) {
            return l("Yesterday", "Ieri")
        }
        let locale = Locale(identifier: l("en_US", "it_IT"))
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.wide).day().month(.wide)
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        let text = date.formatted(style)
        return text.prefix(1).uppercased(with: locale) + text.dropFirst()
    }
}
