import Foundation

/// What someone typed, split into words to look for, a time and a site.
///
/// Phrases are English. Month and week arithmetic follows the calendar passed in, so the same
/// text, moment and calendar always give the same answer. A date is taken out of the words only
/// when its phrasing marks it as one: "in May" is a month, "may" is not. A bare "October"
/// could be either, so it stays a word and only nudges the order.
struct RecallQuery: Sendable, Equatable {
    struct When: Sendable, Equatable {
        var span: DateInterval
        /// A second reading, such as Tuesday of last week for "last Tuesday" said on a Thursday.
        var alternative: DateInterval?
        /// How far outside the span a visit may fall and still count for something.
        var slack: TimeInterval
        /// The phrase could also be content.
        var isGuess = false

        /// 1 inside the span, less for the second reading, falling to 0 at the end of the slack.
        func closeness(_ date: Date) -> Double {
            func near(_ span: DateInterval) -> Double {
                if date >= span.start && date < span.end { return 1 }
                let gap = date < span.start ? span.start.timeIntervalSince(date) : date.timeIntervalSince(span.end)
                return slack > 0 ? max(0, 0.8 * (1 - gap / slack)) : 0
            }
            return max(near(span), 0.7 * (alternative.map(near) ?? 0))
        }
    }

    struct Word: Sendable, Equatable {
        var text: String
        var weight = 1.0
    }

    var words: [Word] = []
    var when: When?
    /// Sites the text named, as understood by the `sites` lookup.
    var sites: Set<Int64>?

    /// `sites` maps a name such as "wikipedia" or "sqlite.org" to stored sites, or nil when it names none.
    init(_ text: String, now: Date, calendar: Calendar, sites lookup: (String) throws -> Set<Int64>?) rethrows {
        let reader = Reader(text, now: now, calendar: calendar)
        var kept: [Int] = []
        var at = 0
        while at < reader.tokens.count {
            if let site = try reader.site(at, lookup) {
                sites = site.sites
                at += site.count
            } else if when == nil || when!.isGuess, let found = reader.date(at) {
                when = found.when
                if found.when.isGuess { kept.append(at) }
                at += found.count
            } else if let count = reader.frame(at) {
                at += count
            } else {
                kept.append(at)
                at += 1
            }
        }
        let found = kept.flatMap { index in
            Self.split(reader.tokens[index]).map {
                Word(text: $0, weight: when?.isGuess == true && Reader.isCalendarWord(reader.tokens[index]) ? 0.3 : 1)
            }
        }
        let content = found.filter { !Self.common.contains($0.text) }
        words = content.isEmpty && when == nil && sites == nil ? found : content
    }

    init(_ text: String, now: Date, calendar: Calendar) {
        self.init(text, now: now, calendar: calendar) { _ in nil }
    }

    private static func split(_ token: String) -> [String] {
        token.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static let common: Set<String> = Set("""
        a an the this that these those it its is are was were be been being am i me my we our you your he she they them their
        his her to of in on at by for from with about as into over under after before up down out off and or but if then than
        so not no do does did doing have has had having can could would should will shall may might must there here where
        when which who whom whose what why how all any both each more most some such only own same too very just don s t d ll
        m re ve also get got
        """.split { $0.isWhitespace }.map(String.init))
}

private struct Reader {
    let tokens: [String]
    let now: Date
    let calendar: Calendar
    let today: Date

    init(_ text: String, now: Date, calendar given: Calendar) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = given.timeZone
        calendar.locale = given.locale
        calendar.firstWeekday = given.firstWeekday
        calendar.minimumDaysInFirstWeek = given.minimumDaysInFirstWeek
        self.calendar = calendar
        self.now = now
        today = calendar.startOfDay(for: now)
        let edges = CharacterSet.punctuationCharacters.union(.symbols)
        tokens = text.lowercased().replacingOccurrences(of: "’", with: "'").split { $0.isWhitespace }
            .map { $0.trimmingCharacters(in: edges) }.filter { !$0.isEmpty }
    }

    private func token(_ at: Int) -> String { tokens.indices.contains(at) ? tokens[at] : "" }

    // MARK: Sites

    func site(_ at: Int, _ lookup: (String) throws -> Set<Int64>?) rethrows -> (sites: Set<Int64>, count: Int)? {
        let word = token(at)
        if word.hasPrefix("site:") {
            // An unknown site was still asked for, so it matches nothing rather than everything.
            return (try lookup(String(word.dropFirst(5))) ?? [], 1)
        }
        if word.contains("."), let sites = try lookup(word) { return (sites, 1) }
        guard ["on", "from", "at", "in"].contains(word) else { return nil }
        let start = token(at + 1) == "the" ? at + 2 : at + 1
        for length in [3, 2, 1] where start + length <= tokens.count {
            let name = tokens[start..<start + length].joined()
            guard name.count > 2, !RecallQuery.common.contains(name), let sites = try lookup(name) else { continue }
            var end = start + length
            if ["site", "website", "docs", "documentation", "manual", "wiki", "blog", "page"].contains(token(end)) { end += 1 }
            return (sites, end - at)
        }
        return nil
    }

    // MARK: Framing

    private static let nouns: Set<String> = [
        "article", "articles", "page", "pages", "post", "site", "website", "thing", "something", "piece", "one", "webpage", "link", "tab",
    ]
    private static let verbs: Set<String> = [
        "read", "saw", "visited", "opened", "found", "viewed", "remember", "looked", "reading", "looking", "browsing", "seen",
    ]
    private static let after: Set<String> = [
        "about", "on", "where", "that", "which", "with", "i", "from", "explaining", "saying", "describing", "for", "we", "in",
    ]

    /// Words that talk about the memory, not the page: "that article about", "I was reading".
    func frame(_ at: Int) -> Int? {
        let word = token(at)
        if ["i", "i'd", "i've", "we"].contains(word) {
            var end = at + 1
            while ["was", "had", "have", "were", "think", "just"].contains(token(end)) { end += 1 }
            guard Self.verbs.contains(token(end)) else { return nil }
            end += 1
            if ["at", "about", "up"].contains(token(end)) { end += 1 }
            return end - at
        }
        let start = ["that", "this", "the", "a", "an", "some"].contains(word) ? at + 1 : at
        guard Self.nouns.contains(token(start)), at == 0 || start > at || token(start + 1) == "i" else { return nil }
        let next = token(start + 1)
        guard next.isEmpty || Self.after.contains(next) || date(start + 1).map({ !$0.when.isGuess }) == true else { return nil }
        return start + 1 - at
    }

    // MARK: Dates

    typealias Found = (when: RecallQuery.When, count: Int)
    private static let day: TimeInterval = 86_400
    private static let weekdays: [String: Int] = [
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
        "mon": 2, "tue": 3, "tues": 3, "wed": 4, "thu": 5, "thur": 5, "thurs": 5, "fri": 6, "sat": 7, "sun": 1,
    ]
    private static let months: [String: Int] = [
        "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8,
        "september": 9, "october": 10, "november": 11, "december": 12,
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10, "nov": 11, "dec": 12,
    ]
    // Common words or names, so on their own they are never dates.
    private static let doubtful: Set<String> = ["may", "march", "mar", "sat", "sun", "wed", "mon", "jan", "dec", "sep", "april", "june", "august", "fri"]
    private static let units: [String: Calendar.Component] = [
        "minute": .minute, "minutes": .minute, "hour": .hour, "hours": .hour, "day": .day, "days": .day,
        "week": .weekOfYear, "weeks": .weekOfYear, "month": .month, "months": .month, "year": .year, "years": .year,
    ]
    private static let numbers: [String: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
    ]

    static func isCalendarWord(_ word: String) -> Bool { weekdays[word] != nil || months[word] != nil }

    private func adding(_ value: Int, _ unit: Calendar.Component, to date: Date) -> Date {
        let moved = calendar.date(byAdding: unit, value: value, to: date) ?? date
        // Some zones skip midnight, so a day that starts at 1:00 must still end when the next one starts.
        return unit != .hour && unit != .minute && calendar.startOfDay(for: date) == date ? calendar.startOfDay(for: moved) : moved
    }

    private func span(_ start: Date, _ end: Date) -> DateInterval { DateInterval(start: min(start, end), end: max(start, end)) }

    private func days(_ first: Int, through last: Int) -> DateInterval { span(adding(first, .day, to: today), adding(last + 1, .day, to: today)) }

    private func hours(_ from: Int, _ to: Int, of start: Date) -> DateInterval {
        func at(_ hour: Int) -> Date {
            let base = adding(hour / 24, .day, to: start)
            return calendar.date(bySettingHour: hour % 24, minute: 0, second: 0, of: base) ?? base
        }
        return span(at(from), at(to))
    }

    /// "a couple of", "3", "a few". Gives the least and most it could mean.
    private func amount(_ at: Int) -> (least: Int, most: Int, count: Int)? {
        var at = at, skipped = 0
        while ["about", "around", "roughly", "maybe", "like", "almost", "over"].contains(token(at)) { at += 1; skipped += 1 }
        let article = token(at) == "a" ? 1 : 0
        switch token(at + article) {
        case "couple": return (2, 2, skipped + article + (token(at + article + 1) == "of" ? 2 : 1))
        case "few": return (2, 5, skipped + article + 1)
        case "several": return (3, 7, skipped + article + 1)
        default: break
        }
        guard let number = Self.numbers[token(at)] ?? Int(token(at)), (1...999).contains(number) else { return nil }
        return (number, number, skipped + 1)
    }

    /// A date phrase starting here, with its preposition.
    func date(_ at: Int) -> Found? {
        let word = token(at)
        switch word {
        case "since", "after", "before":
            guard let found = moment(at + 1, marked: true) else { return nil }
            let edge = found.when.span
            let whole = switch word {
            case "since": span(edge.start, max(now, edge.start))
            case "after": span(edge.end, max(now, edge.end))
            default: span(.distantPast, edge.start)
            }
            return (.init(span: whole, slack: found.when.slack / 2), found.count + 1)
        case "between":
            guard let first = moment(at + 1, marked: true), token(at + 1 + first.count) == "and",
                  let second = moment(at + 2 + first.count, marked: true) else { return nil }
            let whole = span(first.when.span.start, second.when.span.end)
            return (.init(span: whole, slack: Self.day), first.count + second.count + 2)
        case "around", "about":
            if let clock = clock(at) { return clock }
            guard var found = moment(at + 1, marked: true) else { return moment(at, marked: false) }
            found.when.slack = max(found.when.slack, 4 * Self.day)
            return (found.when, found.count + 1)
        case "in", "on", "during", "over", "from", "sometime", "of", "at", "back":
            let next = ["in", "the"].contains(token(at + 1)) ? at + 2 : at + 1
            if word == "at", let clock = clock(at) { return clock }
            guard let found = moment(next, marked: true, preposition: word) else { return nil }
            return (found.when, found.count + next - at)
        default:
            return moment(at, marked: false)
        }
    }

    /// "around 3pm" with no day means today or the most recent time it was 3pm.
    private func clock(_ at: Int) -> Found? {
        guard let time = time(at) else { return nil }
        var middle = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: today) ?? today
        if middle > now { middle = adding(-1, .day, to: middle) }
        return (.init(span: span(middle - 3600, middle + 3600), slack: 2 * 3600), time.count)
    }

    private func time(_ at: Int) -> (hour: Int, minute: Int, count: Int)? {
        guard ["at", "around", "about"].contains(token(at)) else { return nil }
        if token(at + 1) == "noon" { return (12, 0, 2) }
        if token(at + 1) == "midnight" { return (0, 0, 2) }
        var text = token(at + 1), count = 2
        if ["am", "pm"].contains(token(at + 2)) { text += token(at + 2); count = 3 }
        guard text.hasSuffix("am") || text.hasSuffix("pm") else { return nil }
        let parts = text.dropLast(2).split(separator: ":").map { Int($0) }
        guard let first = parts.first, let hour = first, (1...12).contains(hour), parts.count <= 2 else { return nil }
        let minute = parts.count == 2 ? parts[1] ?? 0 : 0
        guard (0..<60).contains(minute) else { return nil }
        return (hour % 12 + (text.hasSuffix("pm") ? 12 : 0), minute, count)
    }

    /// Narrows a single day by "morning" or "around 3pm" when either follows.
    private func narrowed(_ start: Date, _ count: Int, at: Int, slack: TimeInterval = 0) -> Found {
        let part = ["in", "the"].contains(token(at + count)) ? at + count + (token(at + count + 1) == "the" ? 2 : 1) : at + count
        let taken = part - at + 1
        switch token(part) {
        case "morning": return (.init(span: hours(4, 12, of: start), slack: 2 * 3600), taken)
        case "afternoon": return (.init(span: hours(12, 18, of: start), slack: 2 * 3600), taken)
        case "evening": return (.init(span: hours(17, 24, of: start), slack: 2 * 3600), taken)
        case "night": return (.init(span: hours(18, 28, of: start), slack: 2 * 3600), taken)
        default: break
        }
        if let time = time(at + count) {
            let middle = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: start) ?? start
            return (.init(span: span(middle - 3600, middle + 3600), slack: 2 * 3600), count + time.count)
        }
        return (.init(span: span(start, adding(1, .day, to: start)), slack: slack), count)
    }

    /// The latest such weekday, today included only when asked.
    private func latest(_ weekday: Int, includingToday: Bool) -> Date {
        let back = (calendar.component(.weekday, from: today) - weekday + 7) % 7
        return adding(-(back == 0 && !includingToday ? 7 : back), .day, to: today)
    }

    private func period(_ unit: Calendar.Component, back: Int) -> DateInterval? {
        calendar.dateInterval(of: unit, for: adding(-back, unit, to: today))
    }

    private func moment(_ at: Int, marked: Bool, preposition: String = "") -> Found? {
        let word = token(at), next = token(at + 1)
        switch word {
        case "today": return narrowed(today, 1, at: at)
        case "tonight": return (.init(span: hours(17, 28, of: today), slack: 3600), 1)
        case "yesterday": return narrowed(adding(-1, .day, to: today), 1, at: at)
        case "recently", "lately": return (.init(span: days(-14, through: 0), slack: 14 * Self.day), 1)
        case "earlier":
            if next == "today" { return narrowed(today, 2, at: at) }
            guard next == "this", let found = moment(at + 1, marked: true) else { return nil }
            return (found.when, found.count + 1)
        case "the":
            if next == "other", ["day", "night", "week"].contains(token(at + 2)) {
                return token(at + 2) == "week"
                    ? (.init(span: days(-21, through: -5), slack: 7 * Self.day), 3)
                    : (.init(span: days(-7, through: -1), slack: 7 * Self.day), 3)
            }
            if next == "day", token(at + 2) == "before", token(at + 3) == "yesterday" { return narrowed(adding(-2, .day, to: today), 4, at: at) }
            if ["last", "past"].contains(next) { return moment(at + 1, marked: true).map { ($0.when, $0.count + 1) } }
            return nil
        case "last", "past", "this": return relative(at)
        case "early", "late", "mid":
            guard let month = Self.months[next] else { return nil }
            let whole = monthSpan(month, year: Int(token(at + 2)), last: false)
            let (from, to) = word == "early" ? (0, 10) : word == "mid" ? (9, 21) : (19, 31)
            let piece = span(adding(from, .day, to: whole.start), min(adding(to, .day, to: whole.start), whole.end))
            return (.init(span: piece, slack: 5 * Self.day), year(at + 2) == nil ? 2 : 3)
        case "christmas", "xmas", "halloween":
            guard marked else { return nil }
            let halloween = word == "halloween"
            let start = latestDay(month: halloween ? 10 : 12, day: halloween ? 31 : 24)
            return (.init(span: span(start, adding(halloween ? 1 : 3, .day, to: start)), slack: 5 * Self.day), next == "day" || next == "eve" ? 2 : 1)
        case "new":
            guard marked, ["year", "years", "year's"].contains(next) else { return nil }
            let start = latestDay(month: 12, day: 31)
            return (.init(span: span(start, adding(2, .day, to: start)), slack: 5 * Self.day), ["day", "eve"].contains(token(at + 2)) ? 3 : 2)
        default: break
        }
        return ago(at) ?? weekday(at, marked: marked, preposition: preposition)
            ?? month(at, marked: marked, preposition: preposition) ?? numeric(at, marked: marked)
    }

    private func latestDay(month: Int, day: Int) -> Date {
        let year = calendar.component(.year, from: now)
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? today
        return date <= now ? date : calendar.date(from: DateComponents(year: year - 1, month: month, day: day)) ?? today
    }

    private func ago(_ at: Int) -> Found? {
        guard let amount = amount(at) else { return nil }
        var end = at + amount.count
        guard let unit = Self.units[token(end)] else { return nil }
        end += 1
        if token(end) == "or", ["so", "two"].contains(token(end + 1)) { end += 2 }
        guard ["ago", "back"].contains(token(end)) else { return nil }
        let count = end + 1 - at, (least, most) = (amount.least, amount.most)
        switch unit {
        case .minute, .hour:
            let size: TimeInterval = unit == .hour ? 3600 : 60
            let spread = max(600, 0.3 * size * Double(least))
            return (.init(span: span(now - Double(most) * size - spread, now - Double(least) * size + spread), slack: 2 * spread), count)
        case .day:
            if most == least && least <= 2 { return narrowed(adding(-least, .day, to: today), count, at: at, slack: Double(least) * Self.day / 2) }
            let spread = most > 6 ? 2 : 1
            return (.init(span: days(-most - spread, through: -least + (least == most ? spread : 0)), slack: Double(most) * Self.day / 2), count)
        case .weekOfYear:
            return (.init(span: days(-7 * most - 4, through: -7 * least + 3), slack: Double(most + 1) * 3 * Self.day), count)
        case .month:
            let start = adding(-most, .month, to: today), stop = adding(-least, .month, to: today)
            return (.init(span: span(start - 15 * Self.day, stop + 15 * Self.day), slack: Double(most + 1) * 10 * Self.day), count)
        default:
            let start = adding(-most, .year, to: today), stop = adding(-least, .year, to: today)
            return (.init(span: span(start - 90 * Self.day, stop + 90 * Self.day), slack: 120 * Self.day), count)
        }
    }

    /// "last week", "this morning", "past three days", "last October".
    private func relative(_ at: Int) -> Found? {
        let this = token(at) == "this", next = token(at + 1)
        switch next {
        case "morning", "afternoon", "evening": return this ? narrowed(today, 1, at: at) : nil
        case "night":
            return (.init(span: this ? hours(17, 28, of: today) : hours(18, 28, of: adding(-1, .day, to: today)), slack: 2 * 3600), 2)
        case "week":
            if let weekday = Self.weekdays[token(token(at + 2) == "on" ? at + 3 : at + 2)], let week = period(.weekOfYear, back: this ? 0 : 1) {
                let count = token(at + 2) == "on" ? 4 : 3
                let offset = (weekday - calendar.component(.weekday, from: week.start) + 7) % 7
                return narrowed(adding(offset, .day, to: week.start), count, at: at)
            }
            if token(at) == "past" { return (.init(span: span(adding(-7, .day, to: today), now), slack: Self.day), 2) }
            guard let week = period(.weekOfYear, back: this ? 0 : 1) else { return nil }
            return (.init(span: week, slack: this ? 0 : 2 * Self.day), 2)
        case "month", "year":
            let unit: Calendar.Component = next == "month" ? .month : .year
            if token(at) == "past" { return (.init(span: span(adding(-1, unit, to: today), now), slack: 3 * Self.day), 2) }
            guard let whole = period(unit, back: this ? 0 : 1) else { return nil }
            return (.init(span: whole, slack: this ? 0 : (next == "month" ? 5 : 20) * Self.day), 2)
        case "weekend":
            guard let recent = weekend(before: this ? adding(1, .day, to: today) : today) else { return nil }
            let earlier = weekend(before: recent.start)
            return (.init(span: recent, alternative: this ? nil : earlier, slack: 0), 2)
        case "spring", "summer", "fall", "autumn", "winter":
            let first = ["spring": 3, "summer": 6, "fall": 9, "autumn": 9, "winter": 12][next]!
            var start = latestDay(month: first, day: 1)
            if !this, adding(3, .month, to: start) > now { start = adding(-1, .year, to: start) }
            return (.init(span: span(start, adding(3, .month, to: start)), slack: 14 * Self.day), 2)
        default: break
        }
        if let weekday = Self.weekdays[next] {
            let day = latest(weekday, includingToday: this)
            var found = narrowed(day, 2, at: at)
            if !this, let week = period(.weekOfYear, back: 0), day >= week.start {
                let length = found.when.span.duration
                found.when.alternative = DateInterval(start: adding(-7, .day, to: found.when.span.start), duration: length)
            }
            return found
        }
        if let month = Self.months[next], !(this && Self.doubtful.contains(next)) || next == "may" || next == "march" {
            let year = year(at + 2)
            return (.init(span: monthSpan(month, year: year, last: !this), slack: 3 * Self.day), year == nil ? 2 : 3)
        }
        guard !this, let amount = amount(at + 1), let unit = Self.units[token(at + 1 + amount.count)] else { return nil }
        let start = adding(-amount.most, unit, to: unit == .hour || unit == .minute ? now : today)
        return (.init(span: span(start, now), slack: now.timeIntervalSince(start) / 4), amount.count + 2)
    }

    private func weekend(before date: Date) -> DateInterval? {
        guard let found = calendar.nextWeekend(startingAfter: date, direction: .backward) else { return nil }
        return found.start < date ? found : calendar.nextWeekend(startingAfter: found.start, direction: .backward)
    }

    private func weekday(_ at: Int, marked: Bool, preposition: String) -> Found? {
        let word = token(at)
        guard let weekday = Self.weekdays[word] else { return nil }
        let day = latest(weekday, includingToday: true)
        if token(at + 1) == "last", token(at + 2) == "week" || token(at + 2) == "of" { return nil }
        let week = token(at + 1) == "of" ? at + 2 : at + 1
        if token(week) == "last", token(week + 1) == "week", let last = period(.weekOfYear, back: 1) {
            let offset = (weekday - calendar.component(.weekday, from: last.start) + 7) % 7
            return narrowed(adding(offset, .day, to: last.start), week + 2 - at, at: at)
        }
        let found = narrowed(day, 1, at: at)
        if marked && preposition != "in" && !(Self.doubtful.contains(word) && preposition != "on") || found.count > 1 { return found }
        guard !marked, !Self.doubtful.contains(word), at + 1 == tokens.count else { return nil }
        var guess = found.when
        guess.isGuess = true
        return (guess, 1)
    }

    private func year(_ at: Int) -> Int? {
        guard token(at).count == 4, let year = Int(token(at)), (1990...calendar.component(.year, from: now)).contains(year) else { return nil }
        return year
    }

    private func dayNumber(_ at: Int) -> (day: Int, ordinal: Bool)? {
        let word = token(at)
        let digits = word.prefix { $0.isASCII && $0.isNumber }
        let suffix = word.dropFirst(digits.count)
        guard let day = Int(digits), (1...31).contains(day), suffix.isEmpty || ["st", "nd", "rd", "th"].contains(suffix) else { return nil }
        return (day, !suffix.isEmpty)
    }

    /// The given month, or the latest one that has started. `last` skips the month we are in.
    private func monthSpan(_ month: Int, year: Int?, last: Bool) -> DateInterval {
        var start = latestDay(month: month, day: 1)
        if let year { start = calendar.date(from: DateComponents(year: year, month: month, day: 1)) ?? start }
        else if last, adding(1, .month, to: start) > now { start = adding(-1, .year, to: start) }
        return span(start, adding(1, .month, to: start))
    }

    private func month(_ at: Int, marked: Bool, preposition: String) -> Found? {
        // "12 October", "12th of October"
        if let number = dayNumber(at) {
            let name = token(at + 1) == "of" ? at + 2 : at + 1
            guard let month = Self.months[token(name)], number.ordinal || marked || !Self.doubtful.contains(token(name)) else { return nil }
            return day(month, number.day, year: year(name + 1), at: at, count: name + 1 - at)
        }
        let word = token(at)
        guard let month = Self.months[word] else { return nil }
        let doubtful = Self.doubtful.contains(word)
        if let number = dayNumber(at + 1) {
            let ends = at + 2 == tokens.count || year(at + 2) != nil
            if !doubtful || number.ordinal || ends || preposition == "on" {
                return day(month, number.day, year: year(at + 2), at: at, count: 2)
            }
        }
        if let year = year(at + 1) { return (.init(span: monthSpan(month, year: year, last: false), slack: 3 * Self.day), 2) }
        if marked && ["in", "during", "from", "back", "over", "sometime", ""].contains(preposition) {
            return (.init(span: monthSpan(month, year: nil, last: false), slack: 3 * Self.day), 1)
        }
        guard !marked, !doubtful, at + 1 == tokens.count else { return nil }
        return (.init(span: monthSpan(month, year: nil, last: false), slack: 3 * Self.day, isGuess: true), 1)
    }

    private func day(_ month: Int, _ day: Int, year: Int?, at: Int, count: Int) -> Found? {
        guard let start = year.map({ calendar.date(from: DateComponents(year: $0, month: month, day: day)) }) ?? latestDay(month: month, day: day),
              calendar.component(.day, from: start) == day else { return nil }
        return narrowed(start, count + (year == nil ? 0 : 1), at: at, slack: Self.day)
    }

    /// 2025-10-14 always. 10/14 or 14/10 by locale, when it has a year or follows "on".
    private func numeric(_ at: Int, marked: Bool) -> Found? {
        let word = token(at)
        let dashed = word.split(separator: "-").compactMap { Int($0) }
        if dashed.count == 3, word.count == 10, dashed[0] > 1989 {
            return day(dashed[1], dashed[2], year: dashed[0], at: at, count: 0).flatMap { (1...12).contains(dashed[1]) ? $0 : nil }
        }
        let parts = word.split(whereSeparator: { "/.".contains($0) }).compactMap { Int($0) }
        guard word.split(whereSeparator: { "/.".contains($0) }).count == parts.count, parts.count == 3 || (parts.count == 2 && marked && word.contains("/")) else { return nil }
        let locale = calendar.locale ?? Locale(identifier: "en_US")
        let format = DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: locale) ?? "M/d"
        let monthFirst = (format.firstIndex(of: "M") ?? format.endIndex) < (format.firstIndex(of: "d") ?? format.endIndex)
        let (month, number) = monthFirst ? (parts[0], parts[1]) : (parts[1], parts[0])
        guard (1...12).contains(month), (1...31).contains(number) else { return nil }
        guard parts.count == 3 else { return day(month, number, year: nil, at: at, count: 1) }
        let year = parts[2] < 100 ? 2000 + parts[2] : parts[2]
        guard (1990...calendar.component(.year, from: now)).contains(year) else { return nil }
        return day(month, number, year: year, at: at, count: 0)
    }
}
