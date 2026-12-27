import Accelerate
import Foundation
import NaturalLanguage

/// Lexical, semantic and combined retrieval over the same pages, dates and queries.
///
/// usage: comparison <corpus folder> <tables folder> <work folder> [--held-out] [--once] [--failures <method>]
///        comparison --scale <work folder>
@main struct Comparison {
    /// Small neighbouring blocks share a row or vector, up to this many characters.
    static let chunkSize = 600

    struct Chunk { let page: Int; let text: String }

    static func chunks(_ document: PageDocument, page: Int) -> [Chunk] {
        var result: [Chunk] = [], open = ""
        for passage in document.passages {
            if !open.isEmpty, open.count + passage.text.count > chunkSize { result.append(Chunk(page: page, text: open)); open = "" }
            open += open.isEmpty ? passage.text : "\n" + passage.text
        }
        if !open.isEmpty { result.append(Chunk(page: page, text: open)) }
        return result
    }

    // MARK: Semantic

    final class Vectors {
        let size = 512
        var values: [Float] = []
        var spent = 0.0

        func normalized(_ vector: [Float]) -> [Float] {
            let length = sqrt(vDSP.sumOfSquares(vector))
            return length > 0 ? vDSP.divide(vector, length) : vector
        }

        init(cache: URL, texts: [String], embed: (String) -> [Float]) throws {
            if let data = try? Data(contentsOf: cache), data.count == texts.count * size * 4 + 8 {
                spent = data.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
                values = data.dropFirst(8).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                return
            }
            let start = clock()
            for text in texts { values += normalized(embed(text)) }
            spent = Double(clock() - start) / 1e3
            var data = withUnsafeBytes(of: spent) { Data($0) }
            values.withUnsafeBytes { data.append(contentsOf: $0) }
            try data.write(to: cache)
        }

        /// Raw vectors of these models all point roughly one way. Taking away what they share lets the rest count.
        lazy var mean: [Float] = {
            var sum = [Float](repeating: 0, count: size)
            for row in 0..<values.count / size { vDSP.add(sum, values[row * size..<(row + 1) * size], result: &sum) }
            return vDSP.divide(sum, Float(values.count / size))
        }()
        lazy var centered: [Float] = (0..<values.count / size).flatMap { normalized(vDSP.subtract(values[$0 * size..<($0 + 1) * size], mean)) }

        func similarities(_ query: [Float], centering: Bool) -> [Float] {
            let rows = values.count / size, query = normalized(query)
            var result = [Float](repeating: 0, count: rows)
            vDSP_mmul(centering ? centered : values, 1, centering ? normalized(vDSP.subtract(query, mean)) : query, 1, &result, 1, vDSP_Length(rows), 1, vDSP_Length(size))
            return result
        }
    }

    /// One row per page against one row per chunk, with 10,000 made-up pages of about 10 KB.
    static func scale(_ work: URL) throws {
        var random = ScaleTests.Random(state: 7)
        let language = ScaleTests.Language(60_000, &random)
        let pool = (0..<8000).map { _ in Words.joined(language.text(Int.random(in: 20...90, using: &random), &random)) }
        func database(_ name: String) throws -> (Database, URL) {
            let file = work.appendingPathComponent(name)
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
            return (try Database(.file(file), migrations: ["CREATE VIRTUAL TABLE words USING fts5(body, content = '', tokenize = 'unicode61')"]), file)
        }
        let whole = try database("scale-whole.sqlite"), parts = try database("scale-parts.sqlite")
        var spent = [0.0, 0.0], row = 0
        for start in stride(from: 0, to: 10_000, by: 20) {
            let pages = (start..<start + 20).map { _ in (0..<Int.random(in: 6...34, using: &random)).map { _ in pool.randomElement(using: &random)! } }
            for page in pages {
                spent[0] += try cpuMilliseconds { try whole.0.run("INSERT INTO words (rowid, body) VALUES (?, ?)", [.int(row + 1), .text(page.joined(separator: " "))]) }
                spent[1] += try cpuMilliseconds {
                    try parts.0.transaction { for (at, chunk) in page.enumerated() { try parts.0.run("INSERT INTO words (rowid, body) VALUES (?, ?)", [.int(row * 100 + at + 1), .text(chunk)]) } }
                }
                row += 1
            }
        }
        var times: [[Double]] = [[], []], cpu: [[Double]] = [[], []]
        for number in 0..<300 {
            let words = pool[number * 37 % pool.count].split(separator: " ").dropFirst(number % 8).prefix(3 + number % 4)
            let match = words.map { "\"\($0)\"" }.joined(separator: " OR ")
            for (side, (made, limit)) in [(whole, 200), (parts, 1000)].enumerated() {
                times[side].append(try milliseconds {
                    cpu[side].append(try cpuMilliseconds {
                        let found = try made.0.query("SELECT rowid, bm25(words) AS score FROM words WHERE words MATCH ? ORDER BY score LIMIT \(limit)", [.text(match)]) { $0.int(0) }
                        precondition(!found.isEmpty)
                    })
                })
            }
        }
        for (side, (name, made)) in [("by page", whole), ("by chunk", parts)].enumerated() {
            try made.0.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            let size = try FileManager.default.attributesOfItem(atPath: made.1.path)[.size] as! Int
            print(name, String(format: "p50 %.1f p95 %.1f ms, CPU p50 %.1f p95 %.1f ms, %d bytes and %.2f ms CPU a page", percentile(times[side], 0.5), percentile(times[side], 0.95),
                               percentile(cpu[side], 0.5), percentile(cpu[side], 0.95), size / 10_000, spent[side] / 10_000))
        }
    }

    static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments[1] == "--scale" { return try scale(URL(fileURLWithPath: arguments[2])) }
        let corpus = try Corpus(folder: URL(fileURLWithPath: arguments[1]), tables: URL(fileURLWithPath: arguments[2]))
        let work = URL(fileURLWithPath: arguments[3])
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let heldOut = arguments.contains("--held-out")
        let queries = corpus.queries.filter { $0.heldOut == heldOut }
        let rounds = arguments.contains("--once") ? 1 : 5
        let shown = arguments.firstIndex(of: "--failures").map { arguments[$0 + 1] }
        let pages = corpus.pages
        let hosts = pages.map { URL(string: $0.address)!.host()! }
        let chunked = pages.enumerated().flatMap { chunks($1.document, page: $0) }
        print("\(pages.count) pages, \(chunked.count) chunks, \(queries.count) \(heldOut ? "held-out" : "development") queries")

        // MARK: Lexical indexes

        func index(_ name: String, tokenizer: String, stems: Bool, byPage: Bool) throws -> (Database, URL, Double) {
            let file = work.appendingPathComponent(name + ".sqlite")
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
            let database = try Database(.file(file), migrations: ["""
                CREATE VIRTUAL TABLE words USING fts5(title, site, body, content = '', tokenize = "\(tokenizer)");
                CREATE VIRTUAL TABLE vocabulary USING fts5vocab(words, row);
                """])
            let prepare = { (text: String) in stems ? Words.joined(text) : text }
            let cost = try cpuMilliseconds {
                try database.transaction {
                    func add(_ id: Int, _ page: Int, _ body: String) throws {
                        try database.run("INSERT INTO words (rowid, title, site, body) VALUES (?, ?, ?, ?)", [
                            .int(id), .text(prepare(pages[page].document.title)),
                            .text(prepare(hosts[page] + " " + (pages[page].document.site ?? ""))), .text(prepare(body)),
                        ])
                    }
                    if byPage {
                        for (id, page) in pages.enumerated() { try add(id, id, page.document.passages.map(\.text).joined(separator: "\n")) }
                    } else {
                        for (id, chunk) in chunked.enumerated() { try add(id, chunk.page, chunk.text) }
                    }
                }
            }
            try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            return (database, file, cost)
        }
        let plain = try index("plain", tokenizer: "unicode61 remove_diacritics 2", stems: false, byPage: true)
        let porter = try index("porter", tokenizer: "porter unicode61 remove_diacritics 2", stems: false, byPage: true)
        let whole = try index("whole", tokenizer: "unicode61", stems: true, byPage: true)
        let parts = try index("parts", tokenizer: "unicode61", stems: true, byPage: false)

        // MARK: Shared treatment of dates and sites

        func parsed(_ text: String) -> RecallQuery {
            RecallQuery(text, now: Corpus.now, calendar: Corpus.calendar) { name in
                let found = pages.indices.filter { index in
                    let host = hosts[index]
                    if name.contains(".") { return host == name || host.hasSuffix("." + name) }
                    return host.split(separator: ".").dropLast().contains(Substring(name))
                        || pages[index].document.site?.lowercased().replacingOccurrences(of: " ", with: "") == name
                        || host.split(separator: ".").map { $0.replacingOccurrences(of: "-", with: "") }.contains(name.replacingOccurrences(of: "-", with: ""))
                }
                return found.isEmpty ? nil : Set(found.map { Int64($0) })
            }
        }

        func fit(_ query: RecallQuery, _ page: Int) -> Double {
            var fit = 1.0
            if let when = query.when {
                let near = pages[page].visits.map(when.closeness).max() ?? 0
                fit *= when.isGuess ? 0.85 + 0.15 * near : 0.25 + 0.75 * near
            }
            if let sites = query.sites, !sites.contains(Int64(page)) { fit *= 0.2 }
            return fit
        }

        /// Pages by content score, after dates and sites. With no words left, every page that fits.
        func settled(_ query: RecallQuery, _ scores: [Int: Double]) -> [(page: Int, score: Double)] {
            let scores = scores.isEmpty && query.words.isEmpty ? Dictionary(uniqueKeysWithValues: pages.indices.map { ($0, 1.0) }) : scores
            return scores.map { ($0.key, $0.value * fit(query, $0.key)) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        }

        // MARK: Lexical search

        func distance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int {
            guard abs(a.count - b.count) <= limit else { return limit + 1 }
            var before = [Int](repeating: 0, count: b.count + 1), last = Array(0...b.count), row = last
            for i in 1...a.count {
                row[0] = i
                for j in 1...b.count {
                    row[j] = min(last[j] + 1, row[j - 1] + 1, last[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                    if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { row[j] = min(row[j], before[j - 2] + 1) }
                }
                (before, last, row) = (last, row, before)
            }
            return last[b.count]
        }

        struct Wanted { var term: String; var weight: Double; var df: Int; var prefix = false }

        func wanted(_ query: RecallQuery, _ database: Database, stems: Bool, repairs: Bool) throws -> [Wanted] {
            var result: [Wanted] = []
            for word in query.words {
                for term in stems ? Words.terms(word.text).map(\.text) : [word.text] where !result.contains(where: { $0.term == term }) {
                    let df = try database.scalar("SELECT doc FROM vocabulary WHERE term = ?", [.text(term)])
                    if df > 0 || !repairs || term.count < 4 { result.append(Wanted(term: term, weight: word.weight, df: df)); continue }
                    let longer = try database.scalar("SELECT sum(doc) FROM vocabulary WHERE term >= ? AND term < ?", [.text(term), .text(term + "\u{10FFFF}")])
                    if longer > 0 { result.append(Wanted(term: term, weight: word.weight, df: longer, prefix: true)); continue }
                    let first = String(term.first!), limit = term.count < 7 ? 1 : 2, letters = Array(term.utf8)
                    let near = try database.query("SELECT term, doc FROM vocabulary WHERE term >= ? AND term < ? AND length(term) BETWEEN ? AND ?",
                                                  [.text(first), .text(first + "\u{10FFFF}"), .int(term.count - limit), .int(term.count + limit)]) { ($0.text(0), $0.int(1)) }
                        .map { ($0.0, $0.1, distance(letters, Array($0.0.utf8), limit: limit)) }.filter { $0.2 <= limit }
                        .min { $0.2 != $1.2 ? $0.2 < $1.2 : $0.1 > $1.1 }
                    if let near { result.append(Wanted(term: near.0, weight: word.weight * 0.8, df: near.1)) }
                }
            }
            return result
        }

        func bm25(_ database: Database, _ terms: [Wanted], limit: Int, weights: String = "4, 2, 1") throws -> [(id: Int, score: Double)] {
            guard !terms.isEmpty else { return [] }
            let match = terms.map { "\"\($0.term)\"" + ($0.prefix ? "*" : "") }.joined(separator: " OR ")
            return try database.query("SELECT rowid, -bm25(words, \(weights)) AS score FROM words WHERE words MATCH ? ORDER BY score DESC LIMIT \(limit)",
                                      [.text(match)]) { ($0.int(0), $0.double(1)) }
        }

        /// The passage holding most of what was asked for, and how much that was, from 0 to 1.
        func bestPassage(_ page: Int, _ terms: [Wanted]) -> (text: String, coverage: Double) {
            let rarity = terms.map { $0.weight * log(1 + (Double(pages.count - min($0.df, pages.count)) + 0.5) / (Double($0.df) + 0.5)) }
            let total = max(rarity.reduce(0, +), 1e-9)
            var best = ("", 0.0)
            for passage in pages[page].document.passages {
                var seen = [Bool](repeating: false, count: terms.count), previous = -2, runs = 0.0, count = 0
                for word in Words.terms(passage.text) {
                    count += 1
                    let hit = terms.firstIndex { $0.prefix ? word.text.hasPrefix($0.term) : $0.term == word.text }
                    if let hit {
                        if previous >= 0, hit == previous + 1 { runs = max(runs, min(rarity[hit], rarity[previous])) }
                        seen[hit] = true
                    }
                    previous = hit ?? -2
                }
                let found = zip(seen, rarity).reduce(0.0) { $0 + ($1.0 ? $1.1 : 0) }
                let value = (found + 0.3 * runs) / total * (1 - 0.1 * min(1, Double(count) / 400)) * (passage.kind == .heading ? 0.9 : 1)
                if value > best.1 { best = (passage.text, value) }
            }
            return best
        }

        typealias Found = [(page: String, passage: String)]
        func named(_ list: [(page: Int, score: Double)], _ passage: (Int) -> String) -> Found {
            list.prefix(10).map { (pages[$0.page].name, passage($0.page)) }
        }

        func pageOnly(_ source: Database, stems: Bool, repairs: Bool, _ query: RecallQuery) throws -> Found {
            let terms = try wanted(query, source, stems: stems, repairs: repairs)
            let own = stems ? terms : try wanted(query, whole.0, stems: true, repairs: repairs)
            let list = settled(query, Dictionary(uniqueKeysWithValues: try bm25(source, terms, limit: 200)))
            return named(list) { bestPassage($0, own).text }
        }

        func byChunk(_ query: RecallQuery) throws -> Found {
            let terms = try wanted(query, parts.0, stems: true, repairs: true)
            var best: [Int: (Double, Int)] = [:]
            for hit in try bm25(parts.0, terms, limit: 1000, weights: "1, 0.5, 1") where best[chunked[hit.id].page] == nil {
                best[chunked[hit.id].page] = (hit.score, hit.id)
            }
            return named(settled(query, best.mapValues(\.0))) { best[$0].map { chunked[$0.1].text } ?? "" }
        }

        /// Whole pages first, then the leaders are reread for the passage that best holds the query together.
        func reread(_ query: RecallQuery, share: Double = 0.65) throws -> [(page: Int, score: Double, passage: String)] {
            let terms = try wanted(query, whole.0, stems: true, repairs: true)
            let hits = try bm25(whole.0, terms, limit: 200)
            let top = max(hits.first?.score ?? 1, 1e-9)
            let list = settled(query, Dictionary(uniqueKeysWithValues: hits.map { ($0.id, $0.score / top) }))
            return list.prefix(20).map { item in
                let passage = bestPassage(item.page, terms)
                return (item.page, item.score * (1 - share) + share * passage.coverage * fit(query, item.page), passage.text)
            }.sorted { $0.1 > $1.1 }
        }

        // MARK: Words with similar meanings

        let similar = NLEmbedding.wordEmbedding(for: .english)!

        /// Nearby words the index holds, each standing for the word that was typed.
        func related(_ query: RecallQuery, _ terms: [Wanted], within: Double, count: Int) throws -> [(of: Int, term: Wanted)] {
            var result: [(Int, Wanted)] = []
            for word in query.words {
                guard let own = Words.terms(word.text).first?.text, let of = terms.firstIndex(where: { $0.term == own }) else { continue }
                for (near, distance) in similar.neighbors(for: word.text, maximumCount: count) where distance < within {
                    for term in Words.terms(near).prefix(1).map(\.text) where !terms.contains(where: { $0.term == term }) && !result.contains(where: { $0.1.term == term }) {
                        let df = try whole.0.scalar("SELECT doc FROM vocabulary WHERE term = ?", [.text(term)])
                        if df > 0 { result.append((of, Wanted(term: term, weight: word.weight, df: df))) }
                    }
                }
            }
            return result
        }

        func expanded(_ query: RecallQuery, within: Double, count: Int, weight: Double) throws -> [(page: Int, score: Double, passage: String)] {
            let terms = try wanted(query, whole.0, stems: true, repairs: true)
            let more = try related(query, terms, within: within, count: count)
            var scores = Dictionary(uniqueKeysWithValues: try bm25(whole.0, terms, limit: 200).map { ($0.id, $0.score) })
            for hit in try bm25(whole.0, more.map(\.term), limit: 200) { scores[hit.id, default: 0] += weight * hit.score }
            let top = max(scores.values.max() ?? 1, 1e-9)
            let rarity = terms.map { $0.weight * log(1 + (Double(pages.count - min($0.df, pages.count)) + 0.5) / (Double($0.df) + 0.5)) }
            let total = max(rarity.reduce(0, +), 1e-9)
            return settled(query, scores.mapValues { $0 / top }).prefix(20).map { item in
                var best = ("", 0.0)
                for passage in pages[item.page].document.passages {
                    var seen = [Double](repeating: 0, count: terms.count)
                    for word in Words.terms(passage.text) {
                        if let hit = terms.firstIndex(where: { $0.prefix ? word.text.hasPrefix($0.term) : $0.term == word.text }) { seen[hit] = 1 }
                        else if let hit = more.first(where: { $0.term.term == word.text }) { seen[hit.of] = max(seen[hit.of], weight) }
                    }
                    let value = zip(seen, rarity).reduce(0) { $0 + $1.0 * $1.1 } / total * (1 - 0.1 * min(1, Double(passage.text.utf8.count) / 2400)) * (passage.kind == .heading ? 0.9 : 1)
                    if value > best.1 { best = (passage.text, value) }
                }
                return (item.page, item.score / 2 + best.1 * fit(query, item.page) / 2, best.0)
            }.sorted { $0.1 > $1.1 }
        }

        // MARK: Semantic search

        let sentence = NLEmbedding.sentenceEmbedding(for: .english)!
        let context = NLContextualEmbedding(language: .english)!
        if !context.hasAvailableAssets { _ = try await context.requestAssets() }
        try context.load()
        func bySentence(_ text: String) -> [Float] { (sentence.vector(for: text) ?? [Double](repeating: 0, count: 512)).map(Float.init) }
        func byContext(_ text: String) -> [Float] {
            var sum = [Double](repeating: 0, count: context.dimension)
            guard let result = try? context.embeddingResult(for: text, language: .english) else { return sum.map(Float.init) }
            result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { vector, _ in
                vDSP.add(sum, vector, result: &sum)
                return true
            }
            return sum.map(Float.init)
        }
        let texts = chunked.map(\.text)
        let sentences = try Vectors(cache: work.appendingPathComponent("sentence.vectors"), texts: texts, embed: bySentence)
        let contexts = try Vectors(cache: work.appendingPathComponent("context.vectors"), texts: texts, embed: byContext)
        let leads = pages.map { $0.document.title + ". " + $0.document.passages.prefix(3).map(\.text).joined(separator: " ").prefix(500) }
        let titled = try Vectors(cache: work.appendingPathComponent("lead.vectors"), texts: leads, embed: bySentence)

        for (name, vectors, embed) in [("sentence", sentences, bySentence), ("contextual", contexts, byContext)] {
            let same = stride(from: 100, to: texts.count, by: 2000).filter { row in
                let scores = vectors.similarities(embed(texts[row]), centering: true)
                return scores[row] >= scores.max()! - 1e-4
            }.count
            print("\(name) vectors find \(same) of \(stride(from: 100, to: texts.count, by: 2000).underestimatedCount) chunks given their own text")
        }
        nonisolated(unsafe) var asked = ""
        func semantic(_ vectors: Vectors, _ embed: (String) -> [Float], _ query: RecallQuery, raw: Bool = true, centering: Bool = false) -> [(page: Int, score: Double, passage: String)] {
            guard !query.words.isEmpty else { return settled(query, [:]).map { ($0.page, $0.score, "") } }
            let scores = vectors.similarities(embed(raw ? asked : query.words.map(\.text).joined(separator: " ")), centering: centering)
            var best: [Int: (Double, Int)] = [:]
            for (row, score) in scores.enumerated() {
                let page = vectors === titled ? row : chunked[row].page
                if Double(score) > best[page]?.0 ?? -1 { best[page] = (Double(score), row) }
            }
            return settled(query, best.mapValues { max(0, $0.0) }).map { ($0.page, $0.score, vectors === titled ? leads[$0.page] : texts[best[$0.page]!.1]) }
        }

        /// Reciprocal rank fusion. The passage comes from the lexical side when it has one.
        func fused(_ first: [(page: Int, score: Double, passage: String)], _ second: [(page: Int, score: Double, passage: String)], weight: Double) -> Found {
            var scores: [Int: Double] = [:], passages: [Int: String] = [:]
            for (list, share) in [(first, 1.0), (second, weight)] {
                for (rank, item) in list.prefix(50).enumerated() {
                    scores[item.page, default: 0] += share / Double(60 + rank + 1)
                    if passages[item.page, default: ""].isEmpty { passages[item.page] = item.passage }
                }
            }
            return named(scores.map { ($0.key, $0.value) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }) { passages[$0] ?? "" }
        }
        /// Adds a share of the similarity to the lexical score, stretched so the 200 closest pages span 0 to 1.
        func added(_ query: RecallQuery, _ second: [(page: Int, score: Double, passage: String)], weight: Double) throws -> Found {
            let first = try reread(query)
            let low = second.prefix(200).last?.score ?? 0, high = second.first?.score ?? 1
            var scores = Dictionary(uniqueKeysWithValues: first.map { ($0.page, $0.score) }), passages = Dictionary(uniqueKeysWithValues: first.map { ($0.page, $0.passage) })
            for item in second.prefix(200) {
                scores[item.page, default: 0] += weight * (item.score - low) / max(high - low, 1e-9)
                if passages[item.page, default: ""].isEmpty { passages[item.page] = item.passage }
            }
            return named(scores.map { ($0.key, $0.value) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }) { passages[$0] ?? "" }
        }
        func listed(_ list: [(page: Int, score: Double, passage: String)]) -> Found { list.prefix(10).map { (pages[$0.page].name, $0.passage) } }

        let methods: [(String, (RecallQuery) throws -> Found)] = [
            ("words, no stems or repair", { try pageOnly(plain.0, stems: false, repairs: false, $0) }),
            ("words, SQLite porter", { try pageOnly(porter.0, stems: false, repairs: false, $0) }),
            ("words, our stems", { try pageOnly(whole.0, stems: true, repairs: false, $0) }),
            ("words, stems + repair", { try pageOnly(whole.0, stems: true, repairs: true, $0) }),
            ("words by chunk", byChunk),
            ("words + reread", { listed(try reread($0)) }),
            ("reread + similar 1.0/0.3", { listed(try expanded($0, within: 1.0, count: 5, weight: 0.3)) }),
            ("reread + similar 1.05/0.5", { listed(try expanded($0, within: 1.05, count: 8, weight: 0.5)) }),
            ("reread + similar 0.9/0.5", { listed(try expanded($0, within: 0.9, count: 5, weight: 0.5)) }),
            ("sentence, words only", { listed(semantic(sentences, bySentence, $0, raw: false)) }),
            ("sentence, centred", { listed(semantic(sentences, bySentence, $0, centering: true)) }),
            ("contextual, words only", { listed(semantic(contexts, byContext, $0, raw: false)) }),
            ("contextual, centred", { listed(semantic(contexts, byContext, $0, centering: true)) }),
            ("sentence vectors", { listed(semantic(sentences, bySentence, $0)) }),
            ("contextual vectors", { listed(semantic(contexts, byContext, $0)) }),
            ("title + lead vectors", { listed(semantic(titled, bySentence, $0)) }),
            ("ranks fused, sentence 1", { fused(try reread($0), semantic(sentences, bySentence, $0), weight: 1) }),
            ("ranks fused, contextual 1", { fused(try reread($0), semantic(contexts, byContext, $0), weight: 1) }),
            ("ranks fused, contextual 0.1", { fused(try reread($0), semantic(contexts, byContext, $0), weight: 0.1) }),
            ("scores added, sentence 0.1", { try added($0, semantic(sentences, bySentence, $0), weight: 0.1) }),
            ("scores added, contextual 0.1", { try added($0, semantic(contexts, byContext, $0), weight: 0.1) }),
            ("scores added, contextual 0.2", { try added($0, semantic(contexts, byContext, $0), weight: 0.2) }),
            ("scores added, contextual 0.4", { try added($0, semantic(contexts, byContext, $0), weight: 0.4) }),
            ("scores added, lead 0.1", { try added($0, semantic(titled, bySentence, $0), weight: 0.1) }),
        ]
        var times = [[Double]](repeating: [], count: methods.count), scores = [Score](repeating: Score(), count: methods.count)
        var kinds = [[String: Score]](repeating: [:], count: methods.count)
        for round in 0..<rounds {
            for query in queries {
                asked = query.text
                for (at, method) in methods.enumerated() {
                    var found: Found = []
                    times[at].append(try cpuMilliseconds { found = try method.1(parsed(query.text)) })
                    guard round == 0 else { continue }
                    scores[at].add(query, found)
                    kinds[at][query.kind, default: Score()].add(query, found)
                    if shown == method.0 {
                        let rank = found.firstIndex { query.pages.contains($0.page) }
                        let right = rank.map { r in query.anchors.isEmpty || query.anchors.contains { found[r].passage.contains($0) } } ?? false
                        if rank != 0 || !right {
                            print("  \(query.id) \(query.text) wanted \(query.pages.sorted()) rank \(rank.map { "\($0 + 1)" } ?? "none") passage \(right) got \(found.prefix(3).map(\.page))")
                            if rank == 0 { print("      ", found[0].passage.prefix(160)) }
                        }
                    }
                }
            }
        }
        for (at, method) in methods.enumerated() {
            print(method.0.padding(toLength: 28, withPad: " ", startingAt: 0), scores[at].line,
                  String(format: " CPU p50 %.2f p95 %.2f ms", percentile(times[at], 0.5), percentile(times[at], 0.95)),
                  kinds[at].sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.first)/\($0.value.five)/\($0.value.count)" }.joined(separator: " "))
        }
        func size(_ file: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0 }
        for (name, made) in [("plain", plain), ("porter", porter), ("whole", whole), ("parts", parts)] {
            print("\(name) index: \(size(made.1) / pages.count) bytes and \(String(format: "%.2f", made.2 / Double(pages.count))) ms CPU a page")
        }
        for (name, made) in [("sentence", sentences), ("context", contexts), ("lead", titled)] {
            print("\(name) vectors: \(made.values.count / pages.count) bytes at 8 bits and \(String(format: "%.1f", made.spent / Double(pages.count))) ms CPU a page")
        }
    }
}
