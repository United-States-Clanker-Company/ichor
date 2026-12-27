import Foundation

/// What the memory promises, checked through its public interface and, for deletion, in the bytes on disk.
enum BehaviourTests {
    static let calendar = DateTests.calendar()
    static let now = DateTests.date("2026-03-12T15:00", calendar)
    static func day(_ back: Double) -> Date { now - back * 86_400 }

    static func document(_ address: String, _ title: String, _ paragraphs: [String]) -> PageDocument {
        var blocks = [PageDocument.Block(id: "p1", kind: .heading, level: 1, spans: [.init(t: title)])]
        for text in paragraphs { blocks.append(PageDocument.Block(id: "p\(blocks.count + 1)", kind: .paragraph, spans: [.init(t: text)])) }
        return PageDocument(title: title, source: address, captured: 0, omitted: [], blocks: blocks)
    }

    @discardableResult
    static func read(_ recall: Recall, _ address: String, _ title: String, _ paragraphs: [String], at date: Date = now) async throws -> VisitID? {
        let visit = try await recall.recordVisit(URL(string: address)!, title: title, at: date)
        if let visit { _ = try await recall.index(document(address, title, paragraphs), visit: visit, at: date) }
        return visit
    }

    static func find(_ recall: Recall, _ text: String, limit: Int = 20) async throws -> [RecallResult] {
        try await recall.search(text, now: now, calendar: calendar, limit: limit)
    }

    static func run(_ check: Checks, folder: URL, program: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func place(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try await story(check, place("story"))
        try await visits(check, place("visits"))
        try await revisions(check, place("revisions"))
        addresses(check)
        try await secrets(check, place("secrets"))
        try await exclusions(check, place("exclusions"))
        try await deletion(check, place("deletion"))
        try await retention(check, place("retention"))
        try await snapshots(check, place("snapshots"))
        try await privacy(check)
        try await damage(check, place("damage"))
        try await newer(check, place("newer"))
        try await crash(check, place("crash"), program: program)
        try await interruptedDeletion(check, place("interrupted"))
        try await concurrency(check, place("concurrency"))
        try await suggestions(check, place("suggestions"))
        try await languages(check, place("languages"))
    }

    // MARK: Finding

    static func story(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let indexing = "A B-tree keeps keys in order, so the planner can answer range conditions without sorting the table first."
        try await read(recall, "https://use-the-index.example/btree", "Anatomy of an index", [
            "Databases lean on a few structures.", indexing, "Hash structures answer only equality."], at: DateTests.date("2026-03-10T10:20", calendar))
        try await read(recall, "https://blog.example/indexing-books", "Indexing a book by hand", ["Database of terms for the index of a book."], at: day(40))
        try await read(recall, "https://db.example/vacuum", "Database maintenance", ["Vacuuming reclaims dead rows in a database table."], at: day(9))
        try await read(recall, "https://news.example/", "Morning news", ["Nothing about storage today."], at: DateTests.date("2026-03-10T09:00", calendar))

        let results = try await find(recall, "that article about database indexing I read last Tuesday")
        check.equal(results.first?.title, "Anatomy of an index", "the article read last Tuesday comes first")
        check.equal(results.first?.visited, DateTests.date("2026-03-10T10:20", calendar), "the visit is the one on Tuesday")
        check.that(results.first?.reasons.contains(.date(DateTests.date("2026-03-10T10:20", calendar))) == true, "the date is given as a reason")

        let passage = try await find(recall, "range conditions without sorting").first
        check.equal(passage?.excerpt?.passage, "p3", "the passage is named by its block")
        let text = passage?.excerpt?.text as NSString?
        check.equal(passage?.excerpt?.highlights.map { text!.substring(with: $0) }, ["range", "conditions", "without", "sorting"], "highlights cover the matching words")
        check.that(passage?.reasons.contains(.words(["range", "conditions", "without", "sorting"])) == true, "the matching words are given as a reason")
        check.equal(try await find(recall, "database on db.example").first?.site, "db.example", "a named site comes first")
        check.that(try await find(recall, "site:db.example").allSatisfy { $0.site == "db.example" }, "a site alone lists that site")
        check.equal(try await find(recall, "last tuesday").map(\.title), ["Anatomy of an index", "Morning news", "Database maintenance"],
                    "a time alone lists that time, latest first, then its second reading")
        check.equal(try await find(recall, "zxqv wvutq").count, 0, "nonsense finds nothing")
        for text in ["", "\"", "*", "NEAR(a b)", "title:x OR", "a\u{0}b", "((((", "-", String(repeating: "word ", count: 2000)] { _ = try await find(recall, text) }
        check.that(true, "query syntax in a search is only text")
        let long = "An emoji 👩‍👩‍👧‍👦 opening. " + String(repeating: "Filler naïve prose, é. ", count: 40) + "The quagga vanished 👩‍👩‍👧‍👦 entirely. " + String(repeating: "More filler. ", count: 40)
        try await read(recall, "https://long.example/", "Long", [long])
        let cut = try await find(recall, "quagga vanished").first?.excerpt
        check.equal(cut?.highlights.map { (cut!.text as NSString).substring(with: $0) }, ["quagga", "vanished"], "highlights stay right after a cut among wide characters")
        check.that((cut?.text.count ?? 999) < 280, "excerpts are short")
    }

    static func visits(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let address = URL(string: "https://a.example/one#part")!
        let first = try await recall.recordVisit(address, title: "", at: day(1))!
        try await recall.updateVisit(first, title: "One", dwell: 42, position: .init(fraction: 0.4, passage: "p7"), at: day(1))
        for hour in 0..<25 { _ = try await recall.recordVisit(URL(string: "https://a.example/one")!, title: "One", at: now - Double(hour) * 3600) }
        check.equal(try await recall.storage().pages, 1, "an anchor does not make another page")
        check.equal(try await recall.readingPosition(for: address), .init(fraction: 0.4, passage: "p7"), "the reading position is found by address")
        check.that(try await recall.readingPosition(for: URL(string: "https://a.example/two")!) == nil, "no position for an unknown page")
        try await recall.updateVisit(first, position: .init(fraction: 7), at: now)
        check.equal(try await recall.readingPosition(for: address)?.fraction, 1, "positions stay within the page")

        var days: [Date: Int] = [:], seen = Set<VisitID>(), cursor: HistoryPage.Cursor?, pages = 0, order: [Date] = []
        repeat {
            let page = try await recall.history(after: cursor, limit: 10, calendar: calendar)
            for day in page.days {
                days[day.id, default: 0] += day.entries.count
                for entry in day.entries { seen.insert(entry.id); order.append(entry.date) }
            }
            cursor = page.next
            pages += 1
        } while cursor != nil
        check.equal(seen.count, 26, "paging shows every visit once")
        check.equal(pages, 3, "pages hold as many visits as asked")
        check.equal(order, order.sorted(by: >), "history is newest first")
        check.equal(days, [calendar.startOfDay(for: now): 16, calendar.startOfDay(for: day(1)): 10], "visits are grouped by day")
        check.equal(try await recall.history(limit: 100, calendar: calendar).days.last?.entries.first { $0.id == first }?.dwell, 42, "time spent is kept")
    }

    static func revisions(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let address = "https://a.example/changing"
        let visit = try await recall.recordVisit(URL(string: address)!, title: "Changing", at: day(5))!
        func index(_ word: String, _ back: Double) async throws -> IndexOutcome {
            try await recall.index(document(address, "Changing", ["This version mentions \(word)."]), visit: visit, at: day(back))
        }
        check.equal(try await index("aardvark", 5), .indexed, "first text is indexed")
        check.equal(try await index("aardvark", 4), .unchanged, "the same text is skipped")
        for (number, word) in ["badger", "caribou", "dormouse"].enumerated() { check.equal(try await index(word, 3 - Double(number)), .indexed, "changed text is indexed") }
        check.equal(try await recall.storage().revisions, 3, "only the newest versions are kept")
        check.equal(try await find(recall, "aardvark").count, 0, "a dropped version is not found")
        check.equal(try await find(recall, "badger").count, 1, "an earlier version is still found")
        let other = document("https://a.example/elsewhere", "Else", ["Moved on."])
        check.equal(try await recall.index(other, visit: visit), .refused, "text from another address is refused")
        try await recall.forget(.page(URL(string: address)!))
        check.equal(try await index("elephant", 0), .refused, "a page deleted while it was read stays deleted")
        check.equal(try await recall.storage().pages, 0, "nothing came back")
        try await recall.updateVisit(visit, title: "Back", dwell: 1)
        check.equal(try await recall.storage().pages, 0, "updating a deleted visit does nothing")
    }

    // MARK: Secrets

    static func addresses(_ check: Checks) {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.dozjgNryP4J3jVmNHl0w5N"
        let controls = [PageDocument.Passage(id: "p1", kind: .paragraph, text: "one\u{1}two\u{2}three")]
        check.equal(try? PassageStore.unpacked(PassageStore.packed(controls)).map { Words.joined($0.text) }, ["on two three"], "stray control characters do not change the words")
        for (address, kept) in [
            ("https://user:hunter2@a.example/x", "https://a.example/x"),
            ("HTTPS://A.Example:443", "https://a.example/"),
            ("http://a.example:8080/x", "http://a.example:8080/x"),
            ("https://a.example/s?q=database+index&page=2", "https://a.example/s?q=database+index&page=2"),
            ("https://a.example/s?q=x&access_token=abc", "https://a.example/s?q=x"),
            ("https://a.example/s?API-Key=abc&q=x", "https://a.example/s?q=x"),
            ("https://a.example/s?api%5Fkey=abc", "https://a.example/s"),
            ("https://a.example/cb?code=4/0AX4XfWh7QpZ&state=af0ifjsldkj1&x=1", "https://a.example/cb?x=1"),
            ("https://shop.example/p?code=AB12&state=NY", "https://shop.example/p?code=AB12&state=NY"),
            ("https://a.example/cb#access_token=abc&token_type=bearer", "https://a.example/cb"),
            ("https://a.example/#/inbox/3", "https://a.example/#/inbox/3"),
            ("https://a.example/#/inbox?token=abc&tab=2", "https://a.example/#/inbox?tab=2"),
            ("https://a.example/reset/\(jwt)", "https://a.example/reset/"),
            ("https://a.example/reset-password/aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z", "https://a.example/reset-password/"),
            ("https://docs.example/document/d/1aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3zAb4/edit", "https://docs.example/document/d/1aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3zAb4/edit"),
            ("https://a.example/x;jsessionid=9F3A?y=1", "https://a.example/x?y=1"),
            ("https://a.example/x?utm_source=mail&fbclid=1&id=7", "https://a.example/x?id=7"),
            ("https://a.example/login?next=https%3A%2F%2Fb.example%2F%3Ftoken%3Dabc", "https://a.example/login"),
            ("https://a.example/view?doc=\(jwt)", "https://a.example/view"),
            ("https://s3.example/f.pdf?X-Amz-Credential=a&X-Amz-Signature=b&X-Amz-Date=c", "https://s3.example/f.pdf?X-Amz-Date=c"),
            ("https://video.example/watch?v=dQw4w9WgXcQ&t=10", "https://video.example/watch?v=dQw4w9WgXcQ&t=10"),
            ("https://git.example/c?sha=3b18e512dba79e4c8300dd08aeb37f8e728b8dad", "https://git.example/c?sha=3b18e512dba79e4c8300dd08aeb37f8e728b8dad"),
            ("file:///Users/me/notes.html", "file:///Users/me/notes.html"),
        ] { check.equal(KeptAddress(URL(string: address)!)?.text, kept, "kept form of \(address)") }
        for address in ["javascript:alert(1)", "data:text/html,hi", "about:blank", "blob:https://a.example/1", "ichor://settings", "ftp://a.example/", "mailto:a@b.example", "relative/path"] {
            check.that(KeptAddress(URL(string: address)!) == nil, "\(address) is refused")
        }
    }

    static func secrets(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let address = "https://me:Xpassphrase@a.example/inbox?tab=1&session_id=Xsessionvalue#access_token=Xfragmentvalue"
        var page = document(address, "Inbox", ["Hello there reader."])
        page.blocks.append(.init(id: "p9", kind: .paragraph, spans: [.init(t: "sign out", h: "https://a.example/logout?csrf_token=Xlinkvalue#end")]))
        let visit = try await recall.recordVisit(URL(string: address)!, title: address, at: now)!
        check.equal(try await recall.index(page, visit: visit, at: now), .indexed, "a page behind a secret address is still remembered")
        let snapshot = try await recall.saveSnapshot(page, at: now)
        check.equal(try await recall.snapshot(snapshot)?.source, "https://a.example/inbox?tab=1", "the snapshot holds the kept address")
        check.equal(try await recall.snapshot(snapshot)?.blocks.last?.spans?.first?.h, "https://a.example/logout#end", "links in snapshots lose their secrets")
        check.equal(try await find(recall, "hello reader").first?.url.absoluteString, "https://a.example/inbox?tab=1", "results open the kept address")
        for secret in ["Xpassphrase", "Xsessionvalue", "Xfragmentvalue", "Xlinkvalue"] { check.equal(places(of: secret, in: folder), [], "\(secret) is not on disk") }
        for address in ["about:blank", "data:text/html,x", "javascript:1"] {
            check.that(try await recall.recordVisit(URL(string: address)!, title: "x") == nil, "\(address) is not recorded")
        }
    }

    // MARK: Forgetting

    /// Files in a folder that hold some text, in any letter case and in UTF-8 or UTF-16.
    static func places(of text: String, in folder: URL) -> [String] {
        let small = text.lowercased()
        let forms = [Data(small.utf8), small.data(using: .utf16LittleEndian)!]
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { file in
            guard let data = try? Data(contentsOf: file) else { return false }
            let lowered = Data(data.map { $0 &- 65 < 26 ? $0 | 32 : $0 })
            return forms.contains { lowered.range(of: $0) != nil }
        }.map(\.lastPathComponent)
    }

    static func exclusions(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        for address in ["https://bank.example/a", "https://www.bank.example/b", "https://mail.bank.example/c", "https://notbank.example/d"] {
            try await read(recall, address, "Balance", ["Your zebrafish balance."])
        }
        check.equal(try await recall.exclude("https://www.bank.example/login"), "bank.example", "an address excludes its site")
        check.equal(try await find(recall, "zebrafish").map(\.site), ["notbank.example"], "excluding deletes the site and its subdomains only")
        check.equal(places(of: "mail.bank", in: folder), [], "excluded hosts leave the file")
        check.that(try await read(recall, "https://mail.bank.example/c", "Balance", ["x"]) == nil, "an excluded site is not recorded")
        await check.throwing(SnapshotRefused.self, "an excluded site cannot be saved") {
            _ = try await recall.saveSnapshot(document("https://bank.example/a", "Balance", ["Kept?"]))
        }
        let again = try await Recall.open(folder)
        check.equal(await again.excludedSites, ["bank.example"], "exclusions last")
        try await again.include("bank.example")
        check.that(try await read(again, "https://bank.example/a", "Balance", ["x"]) != nil, "an included site is recorded again")
        check.that(try await again.exclude("   ") == nil, "nothing to exclude in blank text")

        try await again.setPolicy(RecallPolicy(collects: false), now: now)
        check.that(try await read(again, "https://new.example/", "New", ["x"]) == nil, "nothing is recorded while collection is off")
        check.that(try await !find(again, "zebrafish").isEmpty, "what was kept can still be found")
        _ = try await again.saveSnapshot(document("https://new.example/", "New", ["Chosen."]), at: now)
        check.equal(try await again.snapshots().count, 1, "a page can still be saved on purpose")
    }

    static func deletion(_ check: Checks, _ folder: URL) async throws {
        /// Fills a memory where one page holds words nothing else does, runs `delete`, and looks for them on disk.
        func trial(_ name: String, _ delete: (Recall) async throws -> Void) async throws {
            let folder = folder.appendingPathComponent(name)
            let recall = try await Recall.open(folder)
            for number in 0..<60 {
                try await read(recall, "https://keep\(number % 7).example/\(number)", "Keep \(number)", (0..<30).map { "Ordinary keepsake paragraph \($0) of page \(number) about sailing \($0 * number)." }, at: day(20 + Double(number)))
            }
            let address = "https://quokkahost.example/wombatpath?q=numbatquery"
            for (revision, word) in ["platypusword", "echidnaword"].enumerated() {
                let visit = try await read(recall, address, "Kookaburratitle", (0..<40).map { "The \(word) wrote \($0) bilbytext\($0) lines." } + ["Bandicootphrase, dingo_term and Cassowaryname."], at: day(2 + Double(revision) / 10))
                try await recall.updateVisit(visit!, position: .init(fraction: 0.5, passage: "potoroopassage"), at: day(2))
            }
            _ = try await recall.saveSnapshot(document(address, "Kookaburratitle", ["Quollsnapshot text."]), pictures: [1: Data("galahpicture".utf8)], pinned: true, at: day(2))
            // More writes, so the deleted text has been merged and copied around the index.
            for number in 60..<120 {
                try await read(recall, "https://keep\(number % 7).example/\(number)", "Keep \(number)", (0..<30).map { "Ordinary keepsake paragraph \($0) of page \(number) about sailing \($0 * number)." }, at: day(20 + Double(number)))
            }
            let words = ["quokkahost", "wombatpath", "numbatquery", "kookaburratitle", "platypusword", "echidnaword", "bilbytext", "bandicootphrase",
                         "dingo", "cassowaryname", "potoroopassage", "galahpicture", "platypus", "echidna", "bilby", "kookaburra", "quokka", "wombat", "numbat", "bandicoot", "cassowari"]
            check.that(!places(of: "quokkahost", in: folder).isEmpty && !places(of: "platypusword", in: folder).isEmpty, "\(name): the scan can see what is stored")
            try await delete(recall)
            for word in words { check.equal(places(of: word, in: folder), [], "\(name): “\(word)” is gone from every file") }
            check.equal(try await find(recall, "platypusword bandicootphrase").count, 0, "\(name): not found")
            check.equal(try await recall.suggestions("quokka", now: now).count, 0, "\(name): not suggested")
            check.equal(try await recall.snapshots(of: URL(string: address)!).count, 0, "\(name): no snapshot")
            check.that(try await recall.readingPosition(for: URL(string: address)!) == nil, "\(name): no reading position")
            if name != "everything" {
                check.equal(try await recall.storage().pages, 120, "\(name): other pages stay")
                check.equal(try await find(recall, "keepsake sailing", limit: 200).count, 120, "\(name): other pages are still found")
            }
            let reopened = try await Recall.open(folder)
            check.that(reopened.damage == nil, "\(name): the file is sound")
            check.equal(places(of: "platypusword", in: folder), [], "\(name): still gone after reopening")
        }
        let address = URL(string: "https://quokkahost.example/wombatpath?q=numbatquery")!
        try await trial("page") { try await $0.forget(.page(address)) }
        try await trial("site") { try await $0.forget(.site("quokkahost.example")) }
        try await trial("dates") { try await $0.forget(.dates(DateInterval(start: day(4), end: day(1)))) }
        try await trial("retention") { recall in
            // Everything is older than the limit except what is visited now.
            for number in 0..<120 { _ = try await recall.recordVisit(URL(string: "https://keep\(number % 7).example/\(number)")!, title: "Keep \(number)", at: now + 86_400) }
            try await recall.pinSnapshot(recall.snapshots(of: address)[0].id, false)
            try await recall.setPolicy(RecallPolicy(historyDays: 1, snapshotDays: 1), now: now)
            check.equal(try await recall.storage().visits, 120, "retention: old visits go")
            // Their text was last seen before the limit, so it goes too. Read it again.
            for number in 0..<120 {
                try await read(recall, "https://keep\(number % 7).example/\(number)", "Keep \(number)", ["Ordinary keepsake about sailing."], at: now)
            }
        }
        try await trial("everything") { recall in
            _ = try await recall.exclude("rule.example")
            try await recall.forget(.everything)
            check.equal(try await recall.storage().pages, 0, "everything: no pages")
            check.equal(await recall.excludedSites, ["rule.example"], "everything: exclusions stay")
        }

        // A page seen on both sides of a deleted stretch keeps only the visits outside it.
        let recall = try await Recall.open(folder.appendingPathComponent("span"))
        for back in [9.0, 5, 1] { try await read(recall, "https://a.example/", "Steady", ["Always the same."], at: day(back)) }
        try await recall.forget(.dates(DateInterval(start: day(6), end: day(4))))
        check.equal(try await recall.storage().visits, 2, "only visits in the stretch go")
        check.equal(try await find(recall, "always same").count, 1, "text also seen outside it stays")
        let stale = try await read(recall, "https://b.example/", "Before", ["Old."])!
        try await recall.forget(.everything)
        let fresh = try await read(recall, "https://c.example/", "After", ["New."])!
        check.that(stale != fresh, "visit numbers are not reused after everything is deleted")
        check.equal(try await recall.index(document("https://c.example/", "After", ["Wrong."]), visit: stale), .refused, "an old visit means nothing afterwards")
    }

    static func retention(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        try await read(recall, "https://a.example/old", "Old", ["Ancient text."], at: day(100))
        try await read(recall, "https://a.example/both", "Both", ["Lasting text."], at: day(100))
        _ = try await recall.recordVisit(URL(string: "https://a.example/both")!, title: "Both", at: day(1))
        try await read(recall, "https://a.example/pinned", "Pinned", ["Treasured text."], at: day(100))
        let pinned = try await recall.saveSnapshot(document("https://a.example/pinned", "Pinned", ["Treasured text."]), pinned: true, at: day(100))
        try await recall.saveSnapshot(document("https://a.example/old", "Old", ["Ancient text."]), at: day(100))
        try await recall.setPolicy(RecallPolicy(historyDays: 90, snapshotDays: 30), now: now)
        check.equal(Set(try await recall.storage().sites.map(\.pages)), [2], "old pages go, visited and pinned ones stay")
        check.equal(try await recall.snapshots().map(\.id), [pinned], "a pinned snapshot is never pruned")
        check.equal(try await find(recall, "treasured").count, 1, "a pinned page can still be found")
        check.equal(try await recall.storage().visits, 1, "visits past the limit go")
        try await recall.prune(now: now)
        check.equal(try await recall.storage().pages, 2, "pruning twice changes nothing")
    }

    // MARK: Snapshots

    static func snapshots(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let address = "https://a.example/article"
        let first = document(address, "Article", ["First version of the text."]), second = document(address, "Article", ["Second version of the text."])
        let picture = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        let one = try await recall.saveSnapshot(first, pictures: [3: picture], at: day(3))
        let two = try await recall.saveSnapshot(second, pinned: true, at: day(2))
        check.equal(try await recall.saveSnapshot(first, at: day(1)), one, "saving the same content again keeps one snapshot")
        let list = try await recall.snapshots(of: URL(string: address)!)
        check.equal(list.map(\.id), [one, two], "snapshots are listed newest first")
        check.equal(list.map(\.revision), [first.revision, second.revision], "each names its revision")
        check.equal(list.map(\.isPinned), [false, true], "pins are kept")
        check.equal(try await recall.snapshot(one), first, "a snapshot reads back whole")
        check.equal(try await recall.pictures(in: one), [3: picture], "pictures read back whole")
        let storage = try await recall.storage()
        check.equal(storage.snapshotBytes, list.reduce(0) { $0 + $1.bytes }, "totals add up")
        check.that(storage.snapshotBytes > picture.count && storage.pinnedBytes == list[1].bytes, "pictures and pins are counted")
        check.that(try await find(recall, "site:a.example").first?.hasSnapshot == true, "results say a snapshot exists")

        for number in 0..<10 { try await recall.saveSnapshot(document("https://b.example/\(number)", "B", ["Page \(number)."]), pictures: [1: picture], at: day(10 - Double(number))) }
        try await recall.setPolicy(RecallPolicy(snapshotBytes: 4 * picture.count), now: now)
        let kept = try await recall.snapshots()
        check.that(kept.reduce(0) { $0 + $1.bytes } <= 4 * picture.count, "snapshots are pruned to the byte limit")
        check.that(kept.contains { $0.id == two }, "pinned ones are spared")
        check.that(!kept.contains { $0.url.absoluteString == "https://b.example/0" } && kept.contains { $0.url.absoluteString == "https://b.example/9" }, "the oldest go first")

        try await recall.setPolicy(RecallPolicy(savesSnapshots: true), now: now)
        try await read(recall, "https://auto.example/", "Auto", ["Saved by policy."])
        check.equal(try await recall.snapshots(of: URL(string: "https://auto.example/")!).count, 1, "a policy can save every page")
        check.that(try await recall.snapshot(SnapshotID(value: 12)) == nil, "an unknown snapshot is nil")
    }

    static func privacy(_ check: Checks) async throws {
        let recall = Recall()
        check.that(try await recall.recordVisit(URL(string: "https://a.example/")!, title: "A") == nil, "a private window records no visit")
        await check.throwing(SnapshotRefused.self, "a private window saves no page") { _ = try await recall.saveSnapshot(document("https://a.example/", "A", ["B"])) }
        try await recall.setPolicy(RecallPolicy(collects: true))
        check.that(try await recall.recordVisit(URL(string: "https://a.example/")!, title: "A") == nil, "a private window cannot be made to record")
        try await recall.forget(.everything)
        check.equal(try await find(recall, "anything").count, 0, "a private window finds nothing")
        check.equal(try await recall.suggestions("a").count, 0, "a private window suggests nothing")
        check.equal(try await recall.history().days.count, 0, "a private window has no history")
    }

    // MARK: Trouble

    static func damage(_ check: Checks, _ folder: URL) async throws {
        let file = folder.appendingPathComponent("Memory.sqlite")
        do {
            let recall = try await Recall.open(folder)
            for number in 0..<200 { try await read(recall, "https://a.example/\(number)", "Page \(number)", (0..<20).map { "Paragraph \($0) of \(number)." }) }
            _ = try await recall.exclude("secret.example")
        }
        // Break the middle, leaving the header and the small tables readable.
        let handle = try FileHandle(forUpdating: file)
        let size = try handle.seekToEnd()
        for offset in stride(from: size / 2 / 4096 * 4096, to: size - 8192, by: 8192) {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data(repeating: 0xA5, count: 4096))
        }
        try handle.close()
        let recall = try await Recall.open(folder)
        let damage = recall.damage
        check.that(damage != nil && FileManager.default.fileExists(atPath: damage!.file.path), "a damaged file is set aside and kept")
        check.equal(try await recall.storage().pages, 0, "memory starts again")
        check.equal(await recall.excludedSites, ["secret.example"], "excluded sites are read back from the damaged file")
        check.equal(damage?.lostPolicy, false, "and the policy with them")
        check.that(try await read(recall, "https://a.example/", "A", ["Again."]) != nil, "recording goes on")
        try await recall.forget(.page(URL(string: "https://a.example/")!))
        check.that(!FileManager.default.fileExists(atPath: damage!.file.path), "deleting anything also removes the damaged copy")

        let ruined = folder.appendingPathComponent("ruined")
        try FileManager.default.createDirectory(at: ruined, withIntermediateDirectories: true)
        try Data("not a database at all, just some text that is long enough to look at".utf8).write(to: ruined.appendingPathComponent("Memory.sqlite"))
        let unread = try await Recall.open(ruined)
        check.equal(unread.damage?.lostPolicy, true, "a ruined file has no policy to read")
        check.that(try await read(unread, "https://a.example/", "A", ["x"]) == nil, "collection waits until someone turns it on")
        try await unread.setPolicy(RecallPolicy())
        check.that(try await read(unread, "https://a.example/", "A", ["x"]) != nil, "and then goes on")
    }

    static func newer(_ check: Checks, _ folder: URL) async throws {
        let file = folder.appendingPathComponent("Memory.sqlite")
        do {
            let recall = try await Recall.open(folder)
            try await read(recall, "https://a.example/", "A", ["From the future."])
        }
        do {
            let database = try Database(.file(file), migrations: Recall.migrations)
            try database.execute("PRAGMA user_version = 99; PRAGMA wal_checkpoint(TRUNCATE)")
        }
        let before = try Data(contentsOf: file)
        await check.throwing(NewerSchema.self, "a newer file is reported") { _ = try await Recall.open(folder) }
        check.equal(try Data(contentsOf: file), before, "and left as it was")
        check.equal(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("damaged") }, [], "and not taken for damage")
    }

    /// Writes pages until it is killed.
    static func ingestForever(_ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        for number in 0... {
            try await read(recall, "https://a.example/\(number)", "Page \(number)", (0..<200).map { "Paragraph \($0) of page \(number) with a marker\(number)." })
            print(number)
            fflush(stdout)
        }
    }

    static func crash(_ check: Checks, _ folder: URL, program: String) async throws {
        for round in 0..<3 {
            let writer = Process(), output = Pipe()
            writer.executableURL = URL(fileURLWithPath: program)
            writer.arguments = ["ingest", folder.path]
            writer.standardOutput = output
            try writer.run()
            var lines = 0
            while lines < 40 + 17 * round { lines += output.fileHandleForReading.availableData.filter { $0 == 10 }.count }
            kill(writer.processIdentifier, SIGKILL)
            writer.waitUntilExit()
            check.equal(writer.terminationReason, .uncaughtSignal, "the writer was killed")
            let recall = try await Recall.open(folder)
            check.that(recall.damage == nil, "the file is sound after a kill")
            let storage = try await recall.storage()
            check.that(storage.pages >= lines - 1, "finished pages survive a kill")
            check.that(storage.pages - storage.revisions <= 1, "at most the page in progress lacks its text")
            check.equal(try await find(recall, "marker\(lines - 2)").first?.title, "Page \(lines - 2)", "the last finished page is found")
        }
    }

    /// Leaves the file as a crash would, between a deletion and the clearing after it.
    static func interruptedDeletion(_ check: Checks, _ folder: URL) async throws {
        do {
            let recall = try await Recall.open(folder)
            for number in 0..<40 { try await read(recall, "https://keep.example/\(number)", "Keep", ["Ordinary paragraph \(number)."]) }
            try await read(recall, "https://bank.example/", "Bank", ["Marsupial savings."])
        }
        do {
            let database = try Database(.file(folder.appendingPathComponent("Memory.sqlite")), migrations: Recall.migrations)
            try database.run("INSERT INTO excluded (host) VALUES ('bank.example')")
            try database.run("INSERT INTO unfinished (chore) VALUES ('scrub')")
        }
        let recall = try await Recall.open(folder)
        for _ in 0..<200 where try await recall.storage().pages > 40 { try await Task.sleep(for: .milliseconds(20)) }
        // Takes its turn after the unfinished work.
        try await recall.prune(now: now)
        check.equal(try await recall.storage().pages, 40, "an exclusion interrupted by a crash is finished on opening")
        check.equal(places(of: "marsupial", in: folder), [], "and nothing of the site is left")
    }

    static func concurrency(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        let outcomes = try await withThrowingTaskGroup(of: Int.self) { group in
            for number in 0..<150 {
                group.addTask {
                    let visit = try await read(recall, "https://a.example/\(number)", "Page \(number)", ["Shared words and unique\(number) ones."])
                    return visit == nil ? 0 : 1
                }
                if number % 3 == 0 { group.addTask { _ = try await find(recall, "shared unique\(number)"); return 0 } }
                if number % 10 == 0 { group.addTask { _ = try await recall.suggestions("page"); return 0 } }
            }
            return try await group.reduce(0, +)
        }
        check.equal(outcomes, 150, "concurrent writers all finish")
        check.equal(try await recall.storage().revisions, 150, "and every page is indexed once")
        let visit = try await recall.recordVisit(URL(string: "https://b.example/")!, title: "B")!
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await recall.index(document("https://b.example/", "B", ["Cancelled giraffe."]), visit: visit)
        }
        check.that(await task.result.isCancelled, "a cancelled index stops")
        let search = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await find(recall, "shared")
        }
        check.that(await search.result.isCancelled, "a cancelled search stops")
        check.equal(try await find(recall, "giraffe").count, 0, "a cancelled page is not half written")
        check.equal(try await recall.index(document("https://b.example/", "B", ["Later giraffe."]), visit: visit), .indexed, "and writing goes on after it")
    }

    // MARK: Suggestions and languages

    static func suggestions(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        for (address, title, count, back) in [
            ("https://github.example/ichor/ichor", "ichor/ichor: a browser", 9, 1.0), ("https://github.example/ichor/issues", "Issues for ichor", 2, 1),
            ("https://news.example/", "The Morning Gazette", 5, 2), ("https://git.example/docs", "Git reference", 1, 200), ("https://recipes.example/dal", "Weeknight dal", 1, 3),
        ] { for visit in 0..<count { _ = try await recall.recordVisit(URL(string: address)!, title: title, at: day(back) + Double(visit)) } }
        func titles(_ text: String) async throws -> [String] { try await recall.suggestions(text, now: now).map(\.title) }
        check.equal(try await titles("git").first, "ichor/ichor: a browser", "the page visited most comes first")
        check.equal(try await titles("ichor iss"), ["Issues for ichor"], "every word has to start something")
        check.equal(try await titles("https://news"), ["The Morning Gazette"], "a typed address matches")
        check.equal(try await titles("gazete"), ["The Morning Gazette"], "a slip is forgiven")
        check.equal(try await titles("").first, "ichor/ichor: a browser", "with nothing typed, the likeliest page comes first")
        check.equal(try await titles("zzzz"), [], "nothing for nonsense")
        check.equal(try await titles("\"*"), [], "punctuation is not a search")
    }

    static func languages(_ check: Checks, _ folder: URL) async throws {
        let recall = try await Recall.open(folder)
        try await read(recall, "https://ja.example/", "東京都の天気", ["明日の東京は晴れのち曇りです。"])
        try await read(recall, "https://de.example/", "Straßenbau", ["Über den Fußgängerüberweg führt eine Brücke."])
        try await read(recall, "https://hi.example/", "मौसम", ["आज दिल्ली में बारिश होगी।"])
        try await read(recall, "https://ru.example/", "Погода", ["Завтра в Москве снег."])
        for (text, site) in [("東京 晴れ", "ja.example"), ("fussgangeruberweg", "de.example"), ("brucke", "de.example"), ("बारिश", "hi.example"), ("МОСКВЕ", "ru.example")] {
            check.equal(try await find(recall, text).first?.site, site, "“\(text)” is found")
        }
    }
}

private extension Result {
    var isCancelled: Bool {
        if case .failure(let error) = self { return error is CancellationError }
        return false
    }
}
