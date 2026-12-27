import Foundation

/// How phrases become a span of time, checked against fixed moments, calendars and time zones.
enum DateTests {
    static func calendar(_ zone: String = "America/New_York", _ locale: String = "en_US", firstWeekday: Int = 1) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.locale = Locale(identifier: locale)
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    static func date(_ text: String, _ calendar: Calendar) -> Date {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        format.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return format.date(from: text)!
    }

    static func run(_ check: Checks) throws {
        let eastern = calendar()
        // A Thursday, four days after clocks went forward.
        let thursday = "2026-03-12T15:00"
        func expect(_ text: String, _ words: String, _ start: String?, _ end: String?, now: String = thursday, in calendar: Calendar? = nil) {
            let calendar = calendar ?? eastern
            let query = RecallQuery(text, now: date(now, calendar), calendar: calendar)
            check.equal(query.words.map(\.text).joined(separator: " "), words, "words of “\(text)”")
            let span = query.when?.isGuess == true ? nil : query.when?.span
            check.equal(span?.start, start.map { date($0, calendar) }, "start of “\(text)”")
            check.equal(span?.end, end.map { date($0, calendar) }, "end of “\(text)”")
        }

        expect("that article about database indexing I read last Tuesday", "database indexing", "2026-03-10T00:00", "2026-03-11T00:00")
        expect("sqlite wal yesterday morning", "sqlite wal", "2026-03-11T04:00", "2026-03-11T12:00")
        expect("crows last night", "crows", "2026-03-11T18:00", "2026-03-12T04:00")
        expect("sourdough this morning", "sourdough", "2026-03-12T04:00", "2026-03-12T12:00")
        expect("tides yesterday around 3pm", "tides", "2026-03-11T14:00", "2026-03-11T16:00")
        expect("plate tectonics in October", "plate tectonics", "2025-10-01T00:00", "2025-11-01T00:00")
        expect("plate tectonics in late october", "plate tectonics", "2025-10-20T00:00", "2025-11-01T00:00")
        expect("haiku from January 15th", "haiku", "2026-01-15T00:00", "2026-01-16T00:00")
        expect("haiku 15 January 2026", "haiku", "2026-01-15T00:00", "2026-01-16T00:00")
        expect("haiku 2026-01-15", "haiku", "2026-01-15T00:00", "2026-01-16T00:00")
        expect("a couple of weeks ago kyoto", "kyoto", "2026-02-22T00:00", "2026-03-02T00:00")
        expect("kyoto 3 days ago", "kyoto", "2026-03-08T00:00", "2026-03-11T00:00")
        expect("kyoto last week", "kyoto", "2026-03-01T00:00", "2026-03-08T00:00")
        expect("kyoto last weekend", "kyoto", "2026-03-07T00:00", "2026-03-09T00:00")
        expect("kyoto last month", "kyoto", "2026-02-01T00:00", "2026-03-01T00:00")
        expect("kyoto tuesday of last week", "kyoto", "2026-03-03T00:00", "2026-03-04T00:00")
        expect("kyoto since february", "kyoto", "2026-02-01T00:00", thursday)
        expect("kyoto between november and december", "kyoto", "2025-11-01T00:00", "2026-01-01T00:00")
        expect("kyoto last summer", "kyoto", "2025-06-01T00:00", "2025-09-01T00:00")
        expect("yesterday", "", "2026-03-11T00:00", "2026-03-12T00:00")

        // The day that is 23 hours long, seen from both sides.
        expect("kyoto on sunday", "kyoto", "2026-03-08T00:00", "2026-03-09T00:00")
        expect("kyoto yesterday", "kyoto", "2026-03-08T00:00", "2026-03-09T00:00", now: "2026-03-09T00:30")
        let spring = RecallQuery("kyoto on sunday", now: date(thursday, eastern), calendar: eastern)
        check.equal(spring.when?.span.duration, 23 * 3600, "the day clocks go forward lasts 23 hours")
        let autumn = RecallQuery("kyoto yesterday", now: date("2025-11-03T09:00", eastern), calendar: eastern)
        check.equal(autumn.when?.span.duration, 25 * 3600, "the day clocks go back lasts 25 hours")
        // Midnight does not exist here on the day clocks go forward.
        let santiago = calendar("America/Santiago")
        let skipped = RecallQuery("kyoto yesterday", now: date("2025-09-08T09:00", santiago), calendar: santiago)
        check.equal(skipped.when?.span.duration, 23 * 3600, "a day with no midnight")

        // Weeks begin on Sunday in New York and on Monday in London.
        let london = calendar("Europe/London", "en_GB", firstWeekday: 2)
        expect("kyoto last week", "kyoto", "2026-03-02T00:00", "2026-03-09T00:00", in: london)
        expect("kyoto this week", "kyoto", "2026-03-15T00:00", "2026-03-22T00:00", now: "2026-03-15T10:00")
        expect("kyoto this week", "kyoto", "2026-03-09T00:00", "2026-03-16T00:00", now: "2026-03-15T10:00", in: london)
        // Month first, or day first.
        expect("kyoto 03/02/2026", "kyoto", "2026-03-02T00:00", "2026-03-03T00:00")
        expect("kyoto 03/02/2026", "kyoto", "2026-02-03T00:00", "2026-02-04T00:00", in: london)
        // Across a year boundary.
        expect("kyoto last week", "kyoto", "2025-12-28T00:00", "2026-01-04T00:00", now: "2026-01-06T10:00")
        expect("kyoto around new year", "kyoto", "2025-12-31T00:00", "2026-01-02T00:00")
        // Other calendars still mean the months people type.
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = eastern.timeZone
        let thai = RecallQuery("kyoto in october", now: date(thursday, eastern), calendar: buddhist)
        check.equal(thai.when?.span.start, date("2025-10-01T00:00", eastern), "October in a Buddhist calendar")

        // Said on a Thursday, last Tuesday may mean this week's or the one before.
        let tuesday = RecallQuery("last tuesday", now: date(thursday, eastern), calendar: eastern).when!
        check.equal(tuesday.closeness(date("2026-03-10T12:00", eastern)), 1, "this week's Tuesday")
        check.equal(tuesday.closeness(date("2026-03-03T12:00", eastern)), 0.7, "last week's Tuesday")
        check.equal(tuesday.closeness(date("2026-03-05T12:00", eastern)), 0, "a Thursday")

        // Words that only look like dates stay words.
        for text in ["features that may break", "the long march", "sun and planets", "second law thermodynamics", "page replacement algorithm",
                     "read committed isolation", "last in first out", "march of the penguins", "one week project", "day trading", "black hole site survey",
                     "may 2 processes share memory", "april ludgate", "ratio 10/14 screen"] {
            let query = RecallQuery(text, now: date(thursday, eastern), calendar: eastern)
            check.that(query.when == nil, "no date in “\(text)”")
            for word in text.split(separator: " ").map(String.init) where !RecallQuery.common.contains(word) && !word.contains("/") {
                check.that(query.words.contains { $0.text == word }, "“\(word)” kept from “\(text)”")
            }
        }
        expect("festival in may", "festival", "2025-05-01T00:00", "2025-06-01T00:00")
        expect("festival may 4th", "festival", "2025-05-04T00:00", "2025-05-05T00:00")
        let october = RecallQuery("hunt for red october", now: date(thursday, eastern), calendar: eastern)
        check.equal(october.words.map(\.text), ["hunt", "red", "october"], "a bare month stays a word")
        check.that(october.when?.isGuess == true, "a bare month is only a hint")
        for junk in ["", "   ", "???", "\u{0}", "last", "in", "a couple of", "0 days ago", "99999999999999999999 days ago", "31 february", "since", "between may and", "2026-99-99", "13/32/2026"] {
            _ = RecallQuery(junk, now: date(thursday, eastern), calendar: eastern)
        }
    }
}
