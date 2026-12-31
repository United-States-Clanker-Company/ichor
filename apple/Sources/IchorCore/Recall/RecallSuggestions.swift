import Foundation

extension Recall {
    /// Pages whose title or address holds words starting with what was typed, often and lately visited first.
    /// With nothing typed, the pages someone is most likely to want next. A slip in a word is forgiven
    /// when nothing matches it as typed.
    public func suggestions(_ text: String, now: Date = Date(), limit: Int = 8) throws -> [RecallSuggestion] {
        try Task.checkCancellation()
        guard limit > 0 else { return [] }
        // The scheme is never what someone is looking for.
        let typed = text.range(of: "://").map { String(text[$0.upperBound...]) } ?? text
        var words = Words.joined(typed, stems: false).split(separator: " ").map(String.init)
        if words.first == "www" { words.removeFirst() }
        if words.isEmpty {
            guard typed.allSatisfy(\.isWhitespace) else { return [] }
            return try ranked(database.query("SELECT id, visits, last_visit FROM pages ORDER BY last_visit DESC LIMIT 500", [], Self.visits), "", now: now, limit: limit)
        }
        var found = try matching(words)
        if found.isEmpty {
            let near = try words.map { try nearestStart($0) ?? $0 }
            if near != words { found = try matching(near) }
        }
        return try ranked(found, words.joined(separator: " "), now: now, limit: limit)
    }

    private typealias Visits = (page: Int64, count: Int, last: Date?)

    private static func visits(_ row: Database.Row) -> Visits { (Int64(row.int(0)), row.int(1), row.optional(2) { row.date($0) }) }

    private func matching(_ words: [String]) throws -> [Visits] {
        let pattern = "{title address} : (" + words.map { "\"\($0)\"*" }.joined(separator: " AND ") + ")"
        return try database.query("SELECT pages.id, visits, last_visit FROM titles JOIN pages ON pages.id = titles.rowid WHERE titles MATCH ?", [.text(pattern)], Self.visits)
    }

    private func ranked(_ pages: [Visits], _ typed: String, now: Date, limit: Int) throws -> [RecallSuggestion] {
        func habit(_ page: Visits) -> Double {
            let age = max(0, now.timeIntervalSince(page.last ?? .distantPast)) / 86_400
            return log2(1 + Double(page.count)) * (0.2 + exp(-age / 30))
        }
        // Reading titles is the slow part, so only the likeliest are looked at closely.
        let likely = pages.map { ($0, habit($0)) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.page > $1.0.page }.prefix(max(60, limit))
        let scored = try likely.compactMap { page, habit -> (RecallSuggestion, Double)? in
            try database.query("SELECT pages.address, pages.title, host, titles.title, titles.address FROM pages JOIN sites ON sites.id = site JOIN titles ON titles.rowid = pages.id WHERE pages.id = ?", [.integer(page.page)]) { row in
                guard let url = URL(string: row.text(0)) else { return nil }
                let fits = typed.isEmpty ? 1.0 : row.text(4).hasPrefix(typed) ? 3 : row.text(3).hasPrefix(typed) ? 2 : 1
                return (RecallSuggestion(id: page.page, url: url, title: row.text(1), site: row.text(2), visits: page.count, lastVisit: page.last), habit * fits)
            }.first ?? nil
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id > $1.0.id }.prefix(limit).map(\.0)
    }

    /// The most common word in titles and addresses that starts almost as typed.
    private func nearestStart(_ word: String) throws -> String? {
        guard word.count >= 3, let first = word.first else { return nil }
        let letters = Array(word.utf8), limit = letters.count < 6 ? 1 : 2
        var best: (word: String, distance: Int, count: Int)?
        for (other, count) in try database.query("SELECT term, sum(doc) FROM title_list WHERE term >= ? AND term < ? AND col <> 'stems' GROUP BY term",
                                                 [.text(String(first)), .text(String(first) + "\u{10FFFF}")], { ($0.text(0), $0.int(1)) }) {
            let distance = Self.distance(letters, Array(other.utf8), limit: limit, toStart: true)
            guard distance <= limit else { continue }
            if best.map({ distance != $0.distance ? distance < $0.distance : count > $0.count }) ?? true { best = (other, distance, count) }
        }
        return best?.word
    }
}
