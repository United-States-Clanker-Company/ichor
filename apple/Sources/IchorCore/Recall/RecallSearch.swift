import Foundation

extension Recall {
    /// A term to look for, and how much finding it says about a page.
    private struct Wanted {
        var term: String
        /// The word as typed, for explaining a match.
        var typed: String
        var isPrefix = false
        var rarity: Double
        /// In over half the pages, where SQLite's ranking counts a word for nothing but still reads every match.
        var isEverywhere = false

        func matches(_ word: String) -> Bool { isPrefix ? word.hasPrefix(term) : word == term }
        var pattern: String { "\"\(term)\"" + (isPrefix ? "*" : "") }
    }

    private struct Candidate {
        var revision: Int64?
        var words = 0.0
        var fit = 1.0
        var visited: Date?
    }

    /// How many leading pages have their passages read again. The rest keep the score their words gave them.
    private static let reread = 20
    private static let shortlist = 200

    /// Finds pages from a description: remembered words, a rough time and a site, in any mix.
    ///
    /// `now` and `calendar` settle what "last Tuesday" means. A cancelled task throws
    /// `CancellationError`, so a palette can drop searches the user has typed past.
    public func search(_ text: String, now: Date = Date(), calendar: Calendar = .current, limit: Int = 20) throws -> [RecallResult] {
        try Task.checkCancellation()
        let query = try RecallQuery(text, now: now, calendar: calendar) { try sites(named: $0) }
        guard limit > 0, !query.words.isEmpty || query.when != nil || query.sites != nil else { return [] }
        // A pasted page is still a search. Its first words are enough.
        let terms = try wanted(Array(query.words.prefix(24)))
        var found = try terms.isEmpty ? [:] : candidates(terms, query)
        // With nothing but a time or a site, everything that fits is an answer, latest first.
        if query.words.isEmpty { found = try listed(query) }
        try Task.checkCancellation()
        try place(&found, query)

        // SQLite scores a word found in half the pages as worth nothing, which in a small memory is most words.
        // Measured against what the words could be worth, such scores stay small instead of looking like a match.
        let top = max(found.values.map(\.words).max() ?? 0, terms.isEmpty ? 1 : terms.reduce(0) { $0 + $1.rarity })
        var ranked = found.map { (page: $0.key, candidate: $0.value, score: $0.value.words / top * $0.value.fit, passage: nil as Passage?) }
        func order() {
            ranked.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.candidate.visited != b.candidate.visited { return a.candidate.visited ?? .distantPast > b.candidate.visited ?? .distantPast }
                return a.page > b.page
            }
        }
        order()
        for at in ranked.indices.prefix(max(limit, Self.reread)) {
            try Task.checkCancellation()
            let candidate = ranked[at].candidate
            guard !terms.isEmpty, let revision = candidate.revision else { ranked[at].score *= terms.isEmpty ? 1 : 1 - Self.coverageShare; continue }
            let title = try database.query("SELECT stems FROM titles WHERE rowid = ?", [.integer(ranked[at].page)]) { $0.text(0).split(separator: " ").map(String.init) }.first ?? []
            let (passage, coverage) = Self.best(try passages(revision: revision), title: title, terms)
            ranked[at].passage = passage
            ranked[at].score = (1 - Self.coverageShare) * ranked[at].score + Self.coverageShare * coverage * candidate.fit
        }
        // Pages that were not read again cannot overtake those that were.
        for at in ranked.indices.dropFirst(max(limit, Self.reread)) { ranked[at].score *= 1 - Self.coverageShare }
        order()
        return try ranked.prefix(limit).map { try result($0.page, $0.candidate, $0.score, $0.passage, terms, query) }
    }

    // MARK: Words

    /// Turns typed words into terms the index holds. A word it lacks may be the start of one, or a misspelling.
    private func wanted(_ words: [RecallQuery.Word]) throws -> [Wanted] {
        let total = Double(try database.scalar("SELECT max((SELECT count(*) FROM revisions), (SELECT count(*) FROM pages))"))
        var result: [Wanted] = []
        for word in words {
            for term in Words.terms(word.text).map(\.text) where !result.contains(where: { $0.term == term }) {
                func add(_ term: String, _ count: Int, _ weight: Double, prefix: Bool = false) {
                    let count = min(Double(count), total)
                    result.append(Wanted(term: term, typed: word.text, isPrefix: prefix, rarity: word.weight * weight * log(1 + (total - count + 0.5) / (count + 0.5)),
                                         isEverywhere: count * 2 > total))
                }
                let exact = try count(term, upTo: nil)
                if exact > 0 || term.count < 3 { add(term, exact, 1, prefix: exact == 0); continue }
                let longer = try count(term, upTo: term + "\u{10FFFF}")
                if longer > 0 { add(term, longer, 1, prefix: true) } else if let near = try nearest(term) { add(near.term, near.count, 0.8) }
            }
        }
        return result
    }

    private func count(_ term: String, upTo end: String?) throws -> Int {
        let test = end == nil ? "term = ?1" : "term >= ?1 AND term < ?2"
        let values: [SQLValue] = [.text(term)] + (end.map { [.text($0)] } ?? [])
        return try max(database.scalar("SELECT coalesce(sum(doc), 0) FROM word_list WHERE \(test)", values),
                       database.scalar("SELECT coalesce(sum(doc), 0) FROM title_list WHERE \(test) AND col = 'stems'", values))
    }

    /// The most common term a slip or two away. The first letter is taken as right, which keeps the scan short.
    private func nearest(_ term: String) throws -> (term: String, count: Int)? {
        let size = term.count
        guard size >= 4, let first = term.first else { return nil }
        let limit = size < 7 ? 1 : 2, letters = Array(term.utf8)
        var best: (term: String, count: Int, distance: Int)?
        for (table, test) in [("word_list", ""), ("title_list", "AND col = 'stems'")] {
            let near = try database.query("SELECT term, doc FROM \(table) WHERE term >= ? AND term < ? AND length(term) BETWEEN ? AND ? \(test)",
                                          [.text(String(first)), .text(String(first) + "\u{10FFFF}"), .int(size - limit), .int(size + limit)]) { ($0.text(0), $0.int(1)) }
            for (other, count) in near {
                let distance = Self.distance(letters, Array(other.utf8), limit: limit)
                guard distance <= limit else { continue }
                if best.map({ distance != $0.distance ? distance < $0.distance : count > $0.count }) ?? true { best = (other, count, distance) }
            }
        }
        return best.map { ($0.term, $0.count) }
    }

    /// Letters added, dropped, changed or swapped to turn one word into the other, or into the start of it.
    static func distance(_ a: [UInt8], _ b: [UInt8], limit: Int, toStart: Bool = false) -> Int {
        let b = toStart ? Array(b.prefix(a.count + limit)) : b
        guard abs(a.count - b.count) <= limit, !a.isEmpty, !b.isEmpty else { return limit + 1 }
        var before = [Int](repeating: 0, count: b.count + 1), last = Array(0...b.count), row = last
        for i in 1...a.count {
            row[0] = i
            var least = i
            for j in 1...b.count {
                row[j] = min(last[j] + 1, row[j - 1] + 1, last[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { row[j] = min(row[j], before[j - 2] + 1) }
                least = min(least, row[j])
            }
            if least > limit { return limit + 1 }
            (before, last, row) = (last, row, before)
        }
        return toStart ? last.min()! : last[b.count]
    }

    // MARK: Pages

    private func candidates(_ terms: [Wanted], _ query: RecallQuery) throws -> [Int64: Candidate] {
        let telling = terms.contains { !$0.isEverywhere } ? terms.filter { !$0.isEverywhere } : terms
        let pattern = telling.map(\.pattern).joined(separator: " OR ")
        var found: [Int64: Candidate] = [:]
        // CROSS JOIN and the plus signs keep SQLite reading the index once, instead of once for every page that fits.
        func gather(_ condition: String, _ values: [SQLValue]) throws {
            for (page, revision, score) in try database.query("""
                SELECT page, revisions.id, -bm25(words) AS score FROM words CROSS JOIN revisions ON revisions.id = words.rowid
                WHERE words MATCH ? \(condition.isEmpty ? "" : "AND +page IN (\(condition))")
                ORDER BY score DESC, last_seen DESC, revisions.id DESC LIMIT \(Self.shortlist)
                """, [.text(pattern)] + values, { (Int64($0.int(0)), Int64($0.int(1)), $0.double(2)) })
            where found[page]?.revision == nil || score > found[page]!.words { found[page] = Candidate(revision: revision, words: score) }
        }
        var titled: [Int64: Double] = [:]
        func titles(_ condition: String, _ values: [SQLValue]) throws {
            for (page, score) in try database.query("""
                SELECT rowid, -bm25(titles, 0, 0, 1) AS score FROM titles
                WHERE titles MATCH ? \(condition.isEmpty ? "" : "AND +rowid IN (\(condition))") ORDER BY score DESC LIMIT \(Self.shortlist)
                """, [.text("stems : (\(pattern))")] + values, { (Int64($0.int(0)), $0.double(1)) }) { titled[page] = score }
        }
        // Dates and sites are asked for on their own too, or common words could crowd out the page that fits.
        var narrowings: [(String, [SQLValue])] = [("", [])]
        if let when = query.when, !when.isGuess { narrowings.append(Self.visited(when)) }
        if let sites = query.sites { narrowings.append(("SELECT id FROM pages WHERE site IN (SELECT value FROM json_each(?))", [Self.list(sites)])) }
        for (condition, values) in narrowings {
            try gather(condition, values)
            try titles(condition, values)
        }
        for (page, score) in titled { found[page, default: Candidate()].words += score }
        for page in found.keys where found[page]?.revision == nil {
            found[page]?.revision = try database.query("SELECT id FROM revisions WHERE page = ? ORDER BY last_seen DESC, id DESC LIMIT 1", [.integer(page)]) { Int64($0.int(0)) }.first
        }
        return found
    }

    // Set on the development queries of the labelled corpus, where scores change little around these values.
    private static let coverageShare = 0.65
    private static let titleCredit = 0.5

    private static func list(_ sites: Set<Int64>) -> SQLValue { .text("[" + sites.map(String.init).joined(separator: ",") + "]") }

    private static func visited(_ when: RecallQuery.When) -> (String, [SQLValue]) {
        let spans = [when.span, when.alternative].compactMap { $0 }
        let tests = spans.map { _ in "at >= ? AND at < ?" }.joined(separator: " OR ")
        return ("SELECT page FROM visits WHERE \(tests)", spans.flatMap { [.date($0.start - when.slack), .date($0.end + when.slack)] })
    }

    private func listed(_ query: RecallQuery) throws -> [Int64: Candidate] {
        var tests: [String] = [], values: [SQLValue] = []
        if let when = query.when {
            let (condition, more) = Self.visited(when)
            tests.append("id IN (\(condition))")
            values += more
        }
        if let sites = query.sites {
            tests.append("site IN (SELECT value FROM json_each(?))")
            values.append(Self.list(sites))
        }
        let pages = try database.query("SELECT id FROM pages WHERE \(tests.joined(separator: " AND ")) ORDER BY last_visit DESC LIMIT 1000", values) { Int64($0.int(0)) }
        return Dictionary(uniqueKeysWithValues: pages.map { ($0, Candidate(words: 1)) })
    }

    /// Works out how well each page fits the time and site asked for, and which visit fits best.
    private func place(_ found: inout [Int64: Candidate], _ query: RecallQuery) throws {
        for page in found.keys {
            guard query.when != nil || query.sites != nil else { continue }
            if let when = query.when {
                var near = 0.0
                for date in try database.query("SELECT at FROM visits WHERE page = ? ORDER BY at DESC", [.integer(page)], { $0.date(0) }) {
                    let closeness = when.closeness(date)
                    if closeness > near { (near, found[page]!.visited) = (closeness, date) }
                }
                found[page]!.fit *= when.isGuess ? 0.85 + 0.15 * near : 0.25 + 0.75 * near
            }
            if let sites = query.sites, !sites.contains(Int64(try database.scalar("SELECT site FROM pages WHERE id = ?", [.integer(page)]))) { found[page]!.fit *= 0.2 }
        }
    }

    /// Sites a name could mean: a host, its parent domain, or one of its parts.
    private func sites(named name: String) throws -> Set<Int64>? {
        let name = name.hasPrefix("www.") ? String(name.dropFirst(4)) : name
        let plain = name.filter { $0.isLetter || $0.isNumber }
        guard !plain.isEmpty else { return nil }
        let found = try database.query("SELECT id, host FROM sites") { (Int64($0.int(0)), $0.text(1)) }.filter { _, host in
            if name.contains(".") { return host == name || host.hasSuffix("." + name) }
            let parts = host.split(separator: ".")
            return host == name || (parts.count > 1 ? parts.dropLast() : parts[...]).contains { $0.filter { $0 != "-" } == plain }
        }
        return found.isEmpty ? nil : Set(found.map(\.0))
    }

    // MARK: Passages

    private struct Passage {
        var id: String
        var text: String
    }

    /// The passage that holds the most of what was asked for, weighing rare words and words side by side,
    /// and how much of it the passage and title hold together, from 0 to a little over 1.
    private static func best(_ passages: [PageDocument.Passage], title: [String], _ terms: [Wanted]) -> (Passage?, coverage: Double) {
        let total = max(terms.reduce(0) { $0 + $1.rarity }, 1e-9), names = terms.map(\.term)
        let titled = terms.map { term in title.contains(where: term.matches) ? titleCredit * term.rarity : 0 }
        var best: Passage?, most = 0.0, coverage = titled.reduce(0, +) / total
        for passage in passages {
            var seen = [Bool](repeating: false, count: terms.count), previous = (term: -2, place: -2), run = 0.0
            for word in Words.terms(passage.text, near: names) {
                guard let hit = terms.firstIndex(where: { $0.matches(word.text) }) else { continue }
                if hit == previous.term + 1, word.place == previous.place + 1 { run = max(run, min(terms[hit].rarity, terms[hit - 1].rarity)) }
                seen[hit] = true
                previous = (hit, word.place)
            }
            guard seen.contains(true) else { continue }
            var found = 0.3 * run, both = 0.3 * run
            for at in terms.indices {
                found += seen[at] ? terms[at].rarity : 0
                both += seen[at] ? terms[at].rarity : titled[at]
            }
            let trim = (1 - 0.1 * min(1, Double(passage.text.utf8.count) / 2400)) * (passage.kind == .heading ? 0.9 : 1)
            if found * trim > most { (best, most) = (Passage(id: passage.id, text: passage.text), found * trim) }
            coverage = max(coverage, both * trim / total)
        }
        return (best, coverage)
    }

    /// About two lines around the matches, cut between words.
    private static func excerpt(_ passage: Passage, _ terms: [Wanted]) -> RecallResult.Excerpt {
        let length = 240
        let text = passage.text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        let words = Words.terms(text, near: terms.map(\.term)).filter { word in terms.contains { $0.matches(word.text) } }
        let bytes = text.utf8
        var start = 0
        if bytes.count > length, !words.isEmpty {
            // The stretch with the most different matches.
            var most = 0, variety = 0
            for first in words.indices {
                let end = words[first].range.lowerBound + length - 40
                let different = Set(words[first...].prefix { $0.range.upperBound <= end }.map(\.text)).count
                if different > variety { (most, variety) = (first, different) }
            }
            start = min(max(0, words[most].range.lowerBound - 40), bytes.count - length)
        }
        func boundary(_ offset: Int, forward: Bool) -> String.Index {
            guard offset > 0 else { return text.startIndex }
            guard offset < bytes.count else { return text.endIndex }
            var index = bytes.index(bytes.startIndex, offsetBy: offset)
            while index.samePosition(in: text) == nil { index = bytes.index(before: index) }
            let limit = forward ? text.index(index, offsetBy: 30, limitedBy: text.endIndex) ?? text.endIndex : text.index(index, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
            if forward { return text[index..<limit].firstIndex(of: " ").map { text.index(after: $0) } ?? index }
            return text[limit..<index].lastIndex(of: " ") ?? index
        }
        let from = boundary(start, forward: true), to = max(from, boundary(start + length, forward: false))
        let lead = from > text.startIndex ? "…" : "", tail = to < text.endIndex ? "…" : ""
        let highlights = words.compactMap { word -> NSRange? in
            let lower = bytes.index(bytes.startIndex, offsetBy: word.range.lowerBound), upper = bytes.index(bytes.startIndex, offsetBy: word.range.upperBound)
            guard lower >= from, upper <= to else { return nil }
            return NSRange(location: lead.utf16.count + text.utf16.distance(from: from, to: lower), length: text.utf16.distance(from: lower, to: upper))
        }
        let anchor = String(text[from..<to])
        return RecallResult.Excerpt(passage: passage.id, text: lead + anchor + tail, highlights: highlights, anchor: anchor)
    }

    private func result(_ page: Int64, _ candidate: Candidate, _ score: Double, _ passage: Passage?, _ terms: [Wanted], _ query: RecallQuery) throws -> RecallResult {
        let row = try database.query("""
            SELECT address, title, host, last_visit, position, position_passage, EXISTS (SELECT 1 FROM snapshots WHERE page = pages.id)
            FROM pages JOIN sites ON sites.id = site WHERE pages.id = ?
            """, [.integer(page)]) { row in
            (url: URL(string: row.text(0)) ?? URL(fileURLWithPath: "/"), title: row.text(1), host: row.text(2), last: row.optional(3) { row.date($0) },
             position: row.optional(4) { ReadingPosition(fraction: row.double($0), passage: row.isNull(5) ? nil : row.text(5)) }, saved: row.bool(6))
        }.first!
        let revision = try candidate.revision ?? database.query("SELECT id FROM revisions WHERE page = ? ORDER BY last_seen DESC, id DESC LIMIT 1",
                                                                [.integer(page)], { Int64($0.int(0)) }).first
        var chosen = passage
        // With no words to match, the opening says what the page is.
        if chosen == nil, let revision {
            chosen = try passages(revision: revision).first { $0.kind == .paragraph && $0.text.count > 40 }.map { Passage(id: $0.id, text: $0.text) }
        }
        var matchingSnapshot: SnapshotID?
        if row.saved, let revision, let copy = try database.query("""
            SELECT snapshots.id, length(snapshots.revision) = 32
            FROM snapshots JOIN revisions ON revisions.page = snapshots.page AND revisions.hash = snapshots.revision
            WHERE revisions.id = ? AND snapshots.page = ?
            """, [.integer(revision), .integer(page)], { (id: SnapshotID(value: Int64($0.int(0))), legacy: $0.bool(1)) }).first {
            matchingSnapshot = copy.id
            // A pre-upgrade copy could have acquired a new layout but kept
            // the old passage IDs. Map by occurrence, including repeated text.
            if copy.legacy, let hit = chosen {
                if let index = try passages(revision: revision).firstIndex(where: { $0.id == hit.id }),
                   let stored = try? snapshot(copy.id)?.passages, stored.indices.contains(index), stored[index].text == hit.text {
                    chosen?.id = stored[index].id
                } else {
                    matchingSnapshot = nil
                }
            }
        }
        let text = Set(Words.terms(row.title + " " + row.host + " " + (chosen?.text ?? "")).map(\.text))
        let words = terms.filter { term in text.contains { term.matches($0) } }.map(\.typed)
        var reasons: [RecallResult.Reason] = []
        if !words.isEmpty { reasons.append(.words(words.enumerated().filter { !words[..<$0.offset].contains($0.element) }.map(\.element))) }
        if query.when != nil, let visited = candidate.visited { reasons.append(.date(visited)) }
        if let sites = query.sites, sites.contains(Int64(try database.scalar("SELECT site FROM pages WHERE id = ?", [.integer(page)]))) { reasons.append(.site(row.host)) }
        return RecallResult(id: page, url: row.url, title: row.title, site: row.host, excerpt: chosen.map { Self.excerpt($0, terms) },
                            visited: candidate.visited ?? row.last, reasons: reasons, hasSnapshot: row.saved,
                            matchingSnapshot: matchingSnapshot, position: row.position, score: score)
    }
}
