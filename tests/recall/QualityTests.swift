import Foundation

/// The labelled corpus, asked through the public interface.
enum QualityTests {
    static func fill(_ recall: Recall, _ corpus: Corpus) async throws {
        for page in corpus.pages {
            var last: VisitID?
            for date in page.visits { last = try await recall.recordVisit(URL(string: page.address)!, title: page.document.title, at: date) }
            if let last { _ = try await recall.index(page.document, visit: last, at: page.visits.last!) }
        }
    }

    /// Floors sit a little under the measured scores, so a real loss fails and a tie decided differently does not.
    static func run(_ check: Checks, _ corpus: Corpus, folder: URL, verbose: Bool) async throws {
        let recall = try await Recall.open(folder)
        try await fill(recall, corpus)
        let names = Dictionary(uniqueKeysWithValues: corpus.pages.map { (KeptAddress(URL(string: $0.address)!)!.url, $0) })
        check.equal(try await recall.storage().pages, corpus.pages.count, "every page is remembered")
        for heldOut in [false, true] {
            var total = Score(), kinds: [String: Score] = [:], times: [Double] = []
            for query in corpus.queries where query.heldOut == heldOut {
                let start = DispatchTime.now().uptimeNanoseconds
                let results = try await recall.search(query.text, now: Corpus.now, calendar: Corpus.calendar, limit: 10)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                let found = results.map { result in
                    let page = names[result.url]!
                    return (page: page.name, passage: page.document.passages.first { $0.id == result.excerpt?.passage }?.text ?? "")
                }
                total.add(query, found)
                kinds[query.kind, default: Score()].add(query, found)
                guard verbose, !heldOut else { continue }
                let rank = found.firstIndex { query.pages.contains($0.page) }
                let right = rank.map { at in query.anchors.isEmpty || query.anchors.contains { found[at].passage.contains($0) } } ?? false
                if rank != 0 || !right {
                    print("  \(query.id) “\(query.text)” wants \(query.pages.sorted()), rank \(rank.map { "\($0 + 1)" } ?? "none"), passage \(right), got \(found.prefix(3).map(\.page))")
                    if rank == 0 { print("      ", results[0].excerpt?.text ?? "") }
                }
            }
            print(heldOut ? "held-out   " : "development", total.line, String(format: " p50 %.1f p95 %.1f ms", percentile(times, 0.5), percentile(times, 0.95)),
                  kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.first)/\($0.value.five)/\($0.value.count)" }.joined(separator: " "),
                  " passages", kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.passages)/\($0.value.anchored)" }.joined(separator: " "))
            guard heldOut else { continue }
            // Measured on 40 queries: 34 first, 37 in five, 11 of 27 passages.
            check.that(total.first >= 32, "held-out queries with the right page first, at least 32 of 40, found \(total.first)")
            check.that(total.five >= 35, "held-out queries with the right page in five, at least 35 of 40, found \(total.five)")
            check.that(total.passages >= 9, "held-out queries with the labelled passage, at least 9 of 27, found \(total.passages)")
        }
    }
}
