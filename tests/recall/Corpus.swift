import Foundation

/// The labelled pages, visits and queries, as the tests and the comparison read them.
struct Corpus {
    struct Page {
        let name: String
        let address: String
        let document: PageDocument
        let visits: [Date]
    }
    struct Query {
        let id: String, kind: String, text: String
        let heldOut: Bool
        let pages: Set<String>
        /// Text the right passage contains. Empty when the whole page is the answer.
        let anchors: [String]
    }

    static let calendar = DateTests.calendar()
    static let now = DateTests.date("2026-03-12T15:00", calendar)
    let pages: [Page]
    let queries: [Query]

    init(folder: URL, tables: URL) throws {
        func rows(_ name: String) throws -> [[String]] {
            try String(contentsOf: tables.appendingPathComponent(name), encoding: .utf8).split(separator: "\n").dropFirst()
                .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        }
        pages = try rows("pages.tsv").map { row in
            let data = try Data(contentsOf: folder.appendingPathComponent(row[0] + ".json"))
            return Page(name: row[0], address: row[1], document: try PageDocument.validated(data),
                        visits: row[3].split(separator: ",").map { DateTests.date(String($0), Self.calendar) })
        }
        queries = try rows("queries.tsv").map {
            Query(id: $0[0], kind: $0[1], text: $0[3], heldOut: $0[2] == "1", pages: Set($0[4].split(separator: ",").map(String.init)),
                  anchors: $0[5] == "-" ? [] : $0[5].components(separatedBy: "||"))
        }
    }
}

/// How often the right page came first, near the top, and with the right passage.
struct Score {
    var count = 0, first = 0, five = 0, reciprocal = 0.0, passages = 0, anchored = 0

    mutating func add(_ query: Corpus.Query, _ found: [(page: String, passage: String)]) {
        count += 1
        let rank = found.firstIndex { query.pages.contains($0.page) }
        if rank == 0 { first += 1 }
        if let rank, rank < 5 { five += 1 }
        if let rank { reciprocal += 1 / Double(rank + 1) }
        guard !query.anchors.isEmpty else { return }
        anchored += 1
        if let rank, rank < 5, query.anchors.contains(where: { found[rank].passage.contains($0) }) { passages += 1 }
    }

    var line: String {
        String(format: "R@1 %.3f  R@5 %.3f  MRR %.3f  passage %.3f", Double(first) / Double(count), Double(five) / Double(count),
               reciprocal / Double(count), Double(passages) / Double(max(1, anchored)))
    }
}

/// Middle and slow-end values of a set of timings.
func percentile(_ values: [Double], _ fraction: Double) -> Double {
    let sorted = values.sorted()
    return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)]
}

func milliseconds(_ body: () throws -> Void) rethrows -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
}

func cpuMilliseconds(_ body: () throws -> Void) rethrows -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    try body()
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
}
