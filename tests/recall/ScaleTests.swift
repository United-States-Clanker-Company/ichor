import Foundation

/// Time and space with 10,000 pages. The pages are made up, so this says nothing about search quality.
enum ScaleTests {
    /// The same numbers every run.
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ value >> 30) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ value >> 27) &* 0x94D0_49BB_1331_11EB
            return value ^ value >> 31
        }
    }

    /// Words as common as real ones: a few in most pages, most in almost none.
    struct Language {
        let words: [String]
        init(_ count: Int, _ random: inout Random) {
            let starts = ["b", "br", "c", "cl", "d", "dr", "f", "g", "gr", "h", "j", "k", "l", "m", "n", "p", "pl", "qu", "r", "s", "st", "t", "tr", "v", "w", "z"]
            let ends = ["a", "an", "ar", "e", "el", "en", "i", "in", "ip", "o", "ol", "on", "or", "u", "um", "un"]
            var seen = Set<String>(), words: [String] = []
            while words.count < count {
                let word = (0..<Int.random(in: 2...4, using: &random)).map { _ in starts.randomElement(using: &random)! + ends.randomElement(using: &random)! }.joined()
                if seen.insert(word).inserted { words.append(word) }
            }
            self.words = words
        }
        func word(_ random: inout Random) -> String { words[min(words.count - 1, Int(exp(Double.random(in: 0..<1, using: &random) * log(Double(words.count)))))] }
        func text(_ count: Int, _ random: inout Random) -> String { (0..<count).map { _ in word(&random) }.joined(separator: " ") }
    }

    static func run(_ check: Checks, folder: URL, pages: Int, paragraphs: Int) async throws {
        var random = Random(state: 7)
        let language = Language(60_000, &random)
        let pool = (0..<8000).map { _ in language.text(Int.random(in: 20...90, using: &random), &random) }
        let now = BehaviourTests.now
        // Many words found nowhere else, so some are likely to be used as signposts in the index.
        let solitary = (0..<400).map { "\(language.words[$0 * 50])solitary" }
        func page(_ number: Int) -> (address: String, document: PageDocument, date: Date) {
            let address = "https://\(language.words[number % 700]).example/\(language.words[number * 7 % 60_000])/\(number)"
            let body = (0..<max(1, Int(Double(paragraphs) * Double.random(in: 0.3...1.7, using: &random)))).map { _ in pool.randomElement(using: &random)! }
            return (address, BehaviourTests.document(address, language.text(6, &random), body + ["Only here: rare\(number)."] + (number == 3 ? [solitary.joined(separator: " ")] : [])), now - Double(pages - number) * 900)
        }
        var bytes = 0, recordTimes: [Double] = []
        do {
            let recall = try await Recall.open(folder)
            let start = clock()
            for number in 0..<pages {
                let (address, document, date) = page(number)
                bytes += document.blocks.reduce(0) { $0 + ($1.spans?.first?.t.utf8.count ?? 0) }
                let began = DispatchTime.now().uptimeNanoseconds
                let visit = try await recall.recordVisit(URL(string: address)!, title: document.title, at: date)!
                if number % 10 == 0 { recordTimes.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6) }
                _ = try await recall.index(document, visit: visit, at: date)
            }
            // Making the text up is part of this, so it overstates the cost.
            print(String(format: "ingest %.2f ms CPU a page of %d bytes", Double(clock() - start) / 1e3 / Double(pages), bytes / pages))
        }
        let opened = DispatchTime.now().uptimeNanoseconds
        let recall = try await Recall.open(folder)
        report("open", [Double(DispatchTime.now().uptimeNanoseconds - opened) / 1e6])
        let storage = try await recall.storage()
        check.equal(storage.pages, pages, "every page is stored")
        print("file \(storage.fileBytes / pages) bytes a page")

        func report(_ name: String, _ times: [Double], under limit: Double? = nil) {
            let p50 = percentile(times, 0.5), p95 = percentile(times, 0.95)
            print(name.padding(toLength: 34, withPad: " ", startingAt: 0), String(format: "p50 %7.2f  p95 %7.2f  worst %7.2f ms  n %d", p50, p95, times.max()!, times.count))
            if let limit { check.that(p95 < limit, "\(name) p95 is under \(limit) ms, found \(p95)") }
        }
        func timed(_ body: () async throws -> Void) async throws -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            try await body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        /// Three words from one page, one of them often common, sometimes misspelled or with a date.
        func question(_ number: Int) -> String {
            let words = pool[number * 37 % pool.count].split(separator: " ")
            var text = words.dropFirst(number % 8).prefix(3 + number % 3).joined(separator: " ")
            if number % 5 == 1, let last = words.max(by: { $0.count < $1.count }) { text += " " + last.dropLast(3) + "q" + last.suffix(2) }
            if number % 5 == 2 { text += " last week" }
            if number % 5 == 3 { text += " about 3 weeks ago" }
            return text
        }

        report("record a visit", recordTimes, under: 5)
        var searches: [Double] = [], found = 0
        for number in 0..<200 {
            searches.append(try await timed { found += try await BehaviourTests.find(recall, question(number)).isEmpty ? 0 : 1 })
        }
        check.that(found >= 195, "searches find something, \(found) of 200")
        report("search", searches, under: 60)
        check.equal(try await BehaviourTests.find(recall, "rare\(pages / 2)").first?.url.absoluteString, page(pages / 2).address, "a word on one page finds it")

        var typing: [Double] = []
        for number in 0..<60 {
            let word = language.words[number * 7]
            for length in 1...word.count {
                typing.append(try await timed { _ = try await recall.suggestions(String(word.prefix(length)), now: now) })
            }
            typing.append(try await timed { _ = try await recall.suggestions(String(word.dropLast(2)) + "xq", now: now) })
        }
        report("suggest while typing", typing, under: 8)
        report("a day of history", try await (0..<50).asyncMap { _ in try await timed { _ = try await recall.history(limit: 100) } }, under: 5)

        let extra = (pages..<pages + 400).map(page)
        let writer = Task {
            await withTaskGroup(of: Void.self) { group in
                for (address, document, date) in extra {
                    group.addTask {
                        guard let visit = try? await recall.recordVisit(URL(string: address)!, title: document.title, at: date) else { return }
                        _ = try? await recall.index(document, visit: visit, at: date)
                    }
                }
            }
        }
        var busy: [Double] = [], done = false
        let watcher = Task { await writer.value }
        while !done {
            busy.append(try await timed { _ = try await BehaviourTests.find(recall, question(busy.count)) })
            done = try await recall.storage(sites: 0).revisions >= pages + 400
        }
        await watcher.value
        report("search while pages pour in", busy, under: 100)

        check.equal(BehaviourTests.places(of: "solitar", in: folder).isEmpty, false, "the scan sees the page's words")
        let target = URL(string: page(3).address)!
        var during: [Double] = []
        let deletion = Task { try await timed { try await recall.forget(.page(target)) } }
        try await Task.sleep(for: .milliseconds(20))
        for number in 0..<40 { during.append(try await timed { _ = try await BehaviourTests.find(recall, question(number)) }) }
        report("delete a page and clear the index", [try await deletion.value])
        report("search meanwhile", during, under: 150)
        check.equal(BehaviourTests.places(of: "solitar", in: folder), [], "no word of the page is left on disk")
    }
}

private extension Sequence {
    func asyncMap<T>(_ body: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { result.append(try await body(element)) }
        return result
    }
}
