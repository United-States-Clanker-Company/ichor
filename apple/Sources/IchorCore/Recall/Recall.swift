import Foundation

/// What one profile remembers: visits, the text of pages, snapshots and reading positions.
///
/// It is the only thing that opens `Memory.sqlite`. Work that does not need the file, such as
/// splitting text into words and compressing it, happens before a caller takes its turn, and
/// each page is written in its own turn, so a search waits for at most one page.
public actor Recall {
    /// What happened to a damaged file when it was opened.
    public struct Damage: Sendable, Equatable {
        /// The damaged file, kept beside the new one until something is deleted.
        public let file: URL
        /// The policy and excluded sites could not be read back, so collection is off until someone turns it on.
        public let lostPolicy: Bool
    }

    /// Nil for a private window.
    public nonisolated let file: URL?
    public nonisolated let damage: Damage?
    var database: Database
    public private(set) var policy: RecallPolicy
    private var excluded: Set<String>
    // A deletion can interleave with document preparation outside the actor.
    // Only preparations still present here may commit their saved copy.
    var preparingSnapshots: [UUID: (address: KeptAddress, at: Date)] = [:]

    private var isWriting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public var isPrivate: Bool { file == nil }

    /// Check the tab library against this profile before restoring anything.
    /// Only look up referenced IDs, without opening and checking the text index.
    static func sessionRules(in folder: URL, copies: Set<SnapshotID>) throws -> (excluded: Set<String>, missing: Set<SnapshotID>) {
        let file = folder.appending(path: "Memory.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { return ([], []) }
        let database = try Database(.readOnly(file), migrations: migrations)
        let excluded = Set(try database.query("SELECT host FROM excluded") { $0.text(0) })
        let missing = try copies.filter { id in
            try database.scalar("SELECT count(*) FROM snapshots WHERE id = ?", [.integer(id.value)]) == 0
        }
        return (excluded, missing)
    }

    /// Opens the memory in a profile's folder, creating it if needed. Throws `NewerSchema` and changes
    /// nothing when a newer Ichor wrote it.
    public static func open(_ folder: URL) async throws -> Recall {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recall = try Recall(file: folder.appendingPathComponent("Memory.sqlite"))
        if try await recall.isBehind { Task.detached(priority: .background) { try? await recall.catchUp() } }
        return recall
    }

    /// For a private window. Nothing is recorded, on disk or in memory.
    public init() {
        file = nil
        damage = nil
        policy = RecallPolicy(collects: false)
        excluded = []
        database = try! Database(.memory, migrations: Self.migrations)
    }

    private init(file: URL) throws {
        // A backup would bring deleted history back, so there is none.
        let (opened, recovery) = try Database.recovering(file, backup: nil, migrations: Self.migrations)
        try Self.prepare(opened)
        self.file = file
        if case .startedEmpty(let damaged) = recovery {
            let saved = try? Self.settings(in: Database(.file(damaged), migrations: Self.migrations))
            damage = Damage(file: damaged, lostPolicy: saved == nil)
            var kept = saved ?? (RecallPolicy(), [])
            // Without the excluded sites, collecting could record a page the user ruled out.
            if saved == nil { kept.0.collects = false }
            try Self.write(kept.0, kept.1, in: opened)
        } else {
            damage = nil
        }
        (policy, excluded) = try Self.settings(in: opened)
        database = opened
    }

    // MARK: Schema

    // Words are indexed as `Words` splits them. Deleting a revision regenerates its words, so a change
    // to `Words` needs a migration that empties `words` and `revisions`.
    static let migrations = ["""
        CREATE TABLE sites (id INTEGER PRIMARY KEY, host TEXT NOT NULL UNIQUE);
        CREATE TABLE pages (
            id INTEGER PRIMARY KEY AUTOINCREMENT, visits INTEGER NOT NULL DEFAULT 0, last_visit REAL,
            site INTEGER NOT NULL REFERENCES sites, address TEXT NOT NULL UNIQUE, title TEXT NOT NULL,
            position REAL, position_passage TEXT, position_at REAL
        );
        CREATE INDEX pages_site ON pages (site);
        CREATE TABLE visits (
            id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES pages ON DELETE CASCADE,
            at REAL NOT NULL, dwell REAL NOT NULL DEFAULT 0
        );
        CREATE INDEX visits_at ON visits (at, page);
        CREATE INDEX visits_page ON visits (page, at);
        CREATE TABLE revisions (
            id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES pages ON DELETE CASCADE,
            hash TEXT NOT NULL, first_seen REAL NOT NULL, last_seen REAL NOT NULL, size INTEGER NOT NULL, passages BLOB NOT NULL,
            UNIQUE (page, hash)
        );
        CREATE TABLE snapshots (
            id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES pages ON DELETE CASCADE,
            revision TEXT NOT NULL, captured REAL NOT NULL, title TEXT NOT NULL, bytes INTEGER NOT NULL,
            pinned INTEGER NOT NULL, document BLOB NOT NULL, UNIQUE (page, revision)
        );
        CREATE INDEX snapshots_captured ON snapshots (captured);
        CREATE TABLE pictures (
            snapshot INTEGER NOT NULL REFERENCES snapshots ON DELETE CASCADE, picture INTEGER NOT NULL, data BLOB NOT NULL,
            PRIMARY KEY (snapshot, picture)
        ) WITHOUT ROWID;
        CREATE TABLE unfinished (chore TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE excluded (host TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE policy (id INTEGER PRIMARY KEY CHECK (id = 1), value TEXT NOT NULL);
        CREATE VIRTUAL TABLE words USING fts5(body, content = '', tokenize = "unicode61 categories 'L* N* Co Mn Mc'");
        CREATE VIRTUAL TABLE titles USING fts5(title, address, stems, prefix = '1 2 3', tokenize = "unicode61 categories 'L* N* Co Mn Mc'");
        CREATE VIRTUAL TABLE word_list USING fts5vocab(words, row);
        CREATE VIRTUAL TABLE title_list USING fts5vocab(titles, col);
        """]

    /// Has the index remove words in place where the system can. `scrub` clears what that leaves.
    private static func prepare(_ database: Database) throws {
        for table in ["words", "titles"] { try? database.execute("INSERT INTO \(table)(\(table), rank) VALUES ('secure-delete', 1)") }
        // Numbers for visits start somewhere random, so one from a file that was replaced means nothing here.
        if try database.scalar("SELECT count(*) FROM sqlite_sequence WHERE name = 'visits'") == 0 {
            for table in ["visits", "snapshots", "pages"] {
                try database.run("INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)", [.text(table), .integer(.random(in: 1 << 32..<1 << 52))])
            }
        }
    }

    // MARK: Policy

    private static func settings(in database: Database) throws -> (RecallPolicy, Set<String>) {
        let saved = try database.query("SELECT value FROM policy") { $0.text(0) }.first
        let policy = try saved.map { try JSONDecoder().decode(RecallPolicy.self, from: Data($0.utf8)) } ?? RecallPolicy()
        return (policy, Set(try database.query("SELECT host FROM excluded") { $0.text(0) }))
    }

    private static func write(_ policy: RecallPolicy, _ excluded: Set<String>, in database: Database) throws {
        let text = String(decoding: try JSONEncoder().encode(policy), as: UTF8.self)
        try database.transaction {
            try database.run("INSERT OR REPLACE INTO policy (id, value) VALUES (1, ?)", [.text(text)])
            try database.run("DELETE FROM excluded")
            for host in excluded { try database.run("INSERT INTO excluded (host) VALUES (?)", [.text(host)]) }
        }
    }

    /// Applies a policy at once, deleting whatever it no longer keeps.
    public func setPolicy(_ new: RecallPolicy, now: Date = Date()) async throws {
        guard !isPrivate else { return }
        try Self.write(new, excluded, in: database)
        policy = new
        try await prune(now: now)
    }

    public var excludedSites: [String] { excluded.sorted() }

    /// Stops remembering a site and its subdomains, and deletes what was stored. Takes a host or an address.
    /// Returns the host now excluded, or nil when the text names none.
    @discardableResult
    public func exclude(_ site: String) async throws -> String? {
        guard !isPrivate, let host = Self.host(from: site) else { return nil }
        // Written first. After a crash in between, `open` sees pages from an excluded site and deletes them.
        try Self.write(policy, excluded.union([host]), in: database)
        excluded.insert(host)
        try await forget(.site(host))
        return host
    }

    public func include(_ site: String) throws {
        guard !isPrivate, let host = Self.host(from: site) else { return }
        try Self.write(policy, excluded.subtracting([host]), in: database)
        excluded.remove(host)
    }

    public static func host(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text.contains("://") ? text : "https://" + text), let host = KeptAddress(url)?.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public func isExcluded(_ url: URL) -> Bool { KeptAddress(url).map { isExcluded($0.host) } ?? true }

    private func isExcluded(_ host: String) -> Bool {
        excluded.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    // MARK: Taking turns

    /// Runs `body` when no other page is being written. Searches that arrive meanwhile go first.
    private func turn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        if isWriting { await withCheckedContinuation { waiting.append($0) } } else { isWriting = true }
        defer { if waiting.isEmpty { isWriting = false } else { waiting.removeFirst().resume() } }
        await Task.yield()
        try Task.checkCancellation()
        return try await body()
    }

    // MARK: Visits

    /// Records a visit when a navigation commits. Nil when nothing may be recorded.
    public func recordVisit(_ url: URL, title: String, at date: Date = Date()) throws -> VisitID? {
        try Task.checkCancellation()
        guard policy.collects, let address = KeptAddress(url), !isExcluded(address.host) else { return nil }
        return try database.transaction {
            let page = try page(address, title: PageDocument.keptTitle(title), at: date)
            try database.run("INSERT INTO visits (page, at) VALUES (?, ?)", [.integer(page), .date(date)])
            let visit = database.lastInsertedID
            try database.run("UPDATE pages SET visits = visits + 1, last_visit = max(coalesce(last_visit, 0), ?) WHERE id = ?", [.date(date), .integer(page)])
            return VisitID(value: visit)
        }
    }

    /// Adds what became known later. Does nothing if the visit was deleted meanwhile.
    public func updateVisit(_ visit: VisitID, title: String? = nil, dwell: TimeInterval? = nil, position: ReadingPosition? = nil, at date: Date = Date()) throws {
        guard policy.collects, let page = try page(of: visit) else { return }
        try database.transaction {
            if let title { try setTitle(PageDocument.keptTitle(title), page: page.id, address: page.address, at: date) }
            if let dwell, dwell.isFinite { try database.run("UPDATE visits SET dwell = ? WHERE id = ?", [.real(max(0, dwell)), .integer(visit.value)]) }
            if let position { try updatePosition(position, page: page.id, at: date) }
        }
    }

    /// The offline reader shares the page's position without creating a visit.
    /// Resolving the snapshot at write time makes delayed updates harmless after deletion.
    public func updatePosition(_ position: ReadingPosition, for snapshot: SnapshotID, at date: Date = .now) throws {
        guard policy.collects, let page = try database.query("SELECT page FROM snapshots WHERE id = ?",
            [.integer(snapshot.value)], { Int64($0.int(0)) }).first else { return }
        try updatePosition(position, page: page, at: date)
    }

    private func updatePosition(_ position: ReadingPosition, page: Int64, at date: Date) throws {
        guard position.fraction.isFinite, date.timeIntervalSince1970.isFinite else { return }
        try database.run("""
            UPDATE pages SET position = ?1, position_passage = ?2, position_at = ?3
            WHERE id = ?4 AND (position_at IS NULL OR position_at <= ?3)
            """, [
            .real(min(1, max(0, position.fraction))), .optional(position.passage) { .text($0) }, .date(date), .integer(page),
        ])
    }

    private func page(of visit: VisitID) throws -> (id: Int64, address: KeptAddress)? {
        try database.query("SELECT pages.id, address FROM visits JOIN pages ON pages.id = page WHERE visits.id = ?", [.integer(visit.value)]) { row in
            URL(string: row.text(1)).flatMap(KeptAddress.init).map { (Int64(row.int(0)), $0) }
        }.first ?? nil
    }

    /// The row for an address, made if needed.
    func page(_ address: KeptAddress, title: String, at date: Date) throws -> Int64 {
        if let id = try pageID(address) {
            try setTitle(title, page: id, address: address, at: date)
            return id
        }
        try database.run("INSERT OR IGNORE INTO sites (host) VALUES (?)", [.text(address.host)])
        try database.run("INSERT INTO pages (site, address, title) SELECT id, ?, ? FROM sites WHERE host = ?", [.text(address.text), .text(title), .text(address.host)])
        let id = database.lastInsertedID
        let words = Self.titleWords(title, address)
        try database.run("INSERT INTO titles (rowid, title, address, stems) VALUES (?, ?, ?, ?)", [.integer(id), .text(words.title), .text(words.address), .text(words.stems)])
        return id
    }

    func pageID(_ address: KeptAddress) throws -> Int64? {
        try database.query("SELECT id FROM pages WHERE address = ?", [.text(address.text)]) { Int64($0.int(0)) }.first
    }

    private func setTitle(_ title: String, page: Int64, address: KeptAddress, at date: Date = .distantFuture) throws {
        guard !title.isEmpty, try database.run("""
            UPDATE pages SET title = ?1 WHERE id = ?2 AND title <> ?1 AND (last_visit IS NULL OR last_visit <= ?3)
                AND NOT EXISTS (SELECT 1 FROM snapshots WHERE page = ?2 AND captured > ?3)
                AND NOT EXISTS (SELECT 1 FROM revisions WHERE page = ?2 AND last_seen > ?3)
            """, [.text(title), .integer(page), .date(date)]) > 0 else { return }
        let words = Self.titleWords(title, address)
        try database.run("UPDATE titles SET title = ?, address = ?, stems = ? WHERE rowid = ?", [.text(words.title), .text(words.address), .text(words.stems), .integer(page)])
    }

    private static func titleWords(_ title: String, _ address: KeptAddress) -> (title: String, address: String, stems: String) {
        let host = address.host.hasPrefix("www.") ? String(address.host.dropFirst(4)) : address.host
        let path = address.url.path(percentEncoded: false)
        return (Words.joined(title, stems: false), Words.joined(host + " " + path, stems: false), Words.joined(title + " " + host))
    }

    public func readingPosition(for url: URL) throws -> ReadingPosition? {
        guard let address = KeptAddress(url) else { return nil }
        return try database.query("SELECT position, position_passage FROM pages WHERE address = ? AND position IS NOT NULL", [.text(address.text)]) {
            ReadingPosition(fraction: $0.double(0), passage: $0.isNull(1) ? nil : $0.text(1))
        }.first
    }

    // MARK: Text

    /// A page's text, ready to store. Made outside the actor.
    private struct Prepared: Sendable {
        /// Words past this many bytes of text are not indexed, so no page holds up a search for long.
        static let indexed = 1 << 20

        let address: KeptAddress
        let title: String
        let hash: String
        let legacy: String
        let size: Int
        let passages: Data
        let words: String
        let snapshot: PreparedSnapshot?
    }

    private nonisolated static func prepare(_ document: PageDocument, snapshot: Bool) async throws -> Prepared? {
        guard let url = URL(string: document.source), let address = KeptAddress(url) else { return nil }
        let kept = try KeptDocument(document, at: address)
        let passages = kept.page.passages
        try Task.checkCancellation()
        return Prepared(address: address, title: kept.page.title, hash: kept.revision, legacy: kept.legacy,
                        size: passages.reduce(0) { $0 + $1.text.utf8.count }, passages: try PassageStore.packed(passages),
                        words: words(passages), snapshot: snapshot ? try PreparedSnapshot(kept, pictures: [:]) : nil)
    }

    static func words(_ passages: [PageDocument.Passage]) -> String {
        var left = Prepared.indexed
        return passages.lazy.prefix { passage in
            defer { left -= passage.text.utf8.count }
            return left > 0
        }.map { Words.joined($0.text) }.joined(separator: " ")
    }

    /// Makes a page's text searchable. Call it after `recordVisit`, away from the navigation.
    ///
    /// A document that does not match the visit's address is refused, because the page moved on
    /// before it was read. So is one whose visit was deleted while the page was being read.
    @discardableResult
    public func index(_ document: PageDocument, visit: VisitID, at date: Date = Date()) async throws -> IndexOutcome {
        guard policy.collects, let known = try page(of: visit) else { return .refused }
        let request = policy.savesSnapshots ? UUID() : nil
        if let request { preparingSnapshots[request] = (known.address, date) }
        defer { if let request { preparingSnapshots[request] = nil } }
        guard let prepared = try await Self.prepare(document, snapshot: policy.savesSnapshots), prepared.address == known.address else { return .refused }
        return try await turn {
            guard policy.collects, let page = try page(of: visit) else { return .refused }
            return try database.transaction {
                try setTitle(prepared.title, page: page.id, address: page.address, at: date)
                try upgradeRevision(on: page.id, legacy: prepared.legacy, current: prepared.hash) {
                    try PassageStore.unpacked(prepared.passages)
                }
                if policy.savesSnapshots, let snapshot = prepared.snapshot, let request, preparingSnapshots[request] != nil {
                    try keep(snapshot, page: page.id, captured: date, pinned: false)
                }
                if try database.run("UPDATE revisions SET last_seen = max(last_seen, ?) WHERE page = ? AND hash = ?", [.date(date), .integer(page.id), .text(prepared.hash)]) > 0 {
                    return .unchanged
                }
                try database.run("INSERT INTO revisions (page, hash, first_seen, last_seen, size, passages) VALUES (?, ?, ?, ?, ?, ?)", [
                    .integer(page.id), .text(prepared.hash), .date(date), .date(date), .int(prepared.size), .blob(prepared.passages),
                ])
                try database.run("INSERT INTO words (rowid, body) VALUES (?, ?)", [.integer(database.lastInsertedID), .text(prepared.words)])
                let old = try database.query("SELECT id FROM revisions WHERE page = ? ORDER BY last_seen DESC, id DESC LIMIT -1 OFFSET ?",
                                             [.integer(page.id), .int(max(1, policy.revisionsPerPage))]) { Int64($0.int(0)) }
                for revision in old { try removeRevision(revision) }
                return .indexed
            }
        }
    }

    func passages(revision: Int64) throws -> [PageDocument.Passage] {
        try database.query("SELECT passages FROM revisions WHERE id = ?", [.integer(revision)]) { try PassageStore.unpacked($0.data(0)) }.first ?? []
    }

    // MARK: History

    private static func historyEntry(_ row: Database.Row) -> HistoryEntry? {
        guard let url = URL(string: row.text(1)) else { return nil }
        return HistoryEntry(id: VisitID(value: Int64(row.int(0))), url: url, title: row.text(2),
                            site: row.text(3), date: row.date(4), dwell: row.double(5))
    }

    /// Start pages show each titled article once, even after many visits to the same address.
    public func recentlyRead(_ limit: Int = 3) throws -> [HistoryEntry] {
        guard limit > 0 else { return [] }
        return try database.query("""
            SELECT visits.id, address, title, host, at, dwell FROM visits JOIN pages ON pages.id = page JOIN sites ON sites.id = site
            WHERE title <> '' AND visits.id = (
                SELECT id FROM visits AS latest WHERE latest.page = visits.page ORDER BY latest.at DESC, latest.id DESC LIMIT 1
            )
            ORDER BY at DESC, visits.id DESC LIMIT ?
            """, [.int(limit)], Self.historyEntry).compactMap { $0 }
    }

    /// Visits newest first, grouped by day in the given calendar.
    public func history(after cursor: HistoryPage.Cursor? = nil, limit: Int = 100, calendar: Calendar = .current) throws -> HistoryPage {
        let limit = min(Int.max - 1, max(1, limit))
        var entries = try database.query("""
            SELECT visits.id, address, title, host, at, dwell FROM visits JOIN pages ON pages.id = page JOIN sites ON sites.id = site
            WHERE (at, visits.id) < (?, ?) ORDER BY at DESC, visits.id DESC LIMIT ?
            """, [.real(cursor?.date.timeIntervalSince1970 ?? .greatestFiniteMagnitude), .integer(cursor?.visit ?? .max),
                  .int(limit + 1)], Self.historyEntry).compactMap { $0 }
        let more = entries.count > limit
        entries = Array(entries.prefix(limit))
        var days: [HistoryDay] = []
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            if days.last?.id == day { days[days.count - 1] = HistoryDay(id: day, entries: days[days.count - 1].entries + [entry]) }
            else { days.append(HistoryDay(id: day, entries: [entry])) }
        }
        return HistoryPage(days: days, next: more ? entries.last.map { .init(date: $0.date, visit: $0.id.value) } : nil)
    }

    // MARK: Deleting

    /// Deletes for good. When this returns, the words are gone from the file, its log and the index.
    ///
    /// They cannot be found from the first moment. Clearing the index afterwards takes seconds in a large
    /// memory. Searches go on meanwhile, and if Ichor quits first the next `open` finishes the job.
    public func forget(_ scope: RecallScope) async throws {
        guard !isPrivate else { return }
        try await turn {
            if !preparingSnapshots.isEmpty {
                let deletion = HistoryDeletion(scope: scope)
                preparingSnapshots = preparingSnapshots.filter { !deletion.contains($0.value.address.url, at: $0.value.at) }
            }
            switch scope {
            case .page(let url):
                guard let address = KeptAddress(url), let page = try pageID(address) else { return }
                try database.transaction { try removePages([page]) }
            case .site(let text):
                guard let host = Self.host(from: text) else { return }
                let pages = try database.query("SELECT pages.id, host FROM pages JOIN sites ON sites.id = site") { (Int64($0.int(0)), $0.text(1)) }
                    .filter { $0.1 == host || $0.1.hasSuffix("." + host) }.map(\.0)
                try database.transaction { try removePages(pages) }
            case .dates(let span): try database.transaction { try removeVisits(from: span.start, to: span.end, sparingPinned: false) }
            case .everything: return try startOver()
            }
            discardDamagedCopies()
            try await scrub()
        }
    }

    /// Removing one saved copy leaves independent visits and other revisions intact.
    /// The foreign key on pictures removes the associated image data in the same transaction.
    public func deleteSnapshot(_ id: SnapshotID) async throws {
        guard !isPrivate else { return }
        try await turn {
            guard let (page, address, visits) = try database.query("""
                SELECT page, address, visits FROM snapshots JOIN pages ON pages.id = page WHERE snapshots.id = ?
                """, [.integer(id.value)], { (Int64($0.int(0)), $0.text(1), $0.int(2)) }).first else { return }
            preparingSnapshots = preparingSnapshots.filter { $0.value.address.text != address }
            try database.transaction {
                try database.run("DELETE FROM snapshots WHERE id = ?", [.integer(id.value)])
                guard visits == 0 else { return }
                let remaining = try database.query("""
                    SELECT title FROM snapshots WHERE page = ? ORDER BY captured DESC, id DESC LIMIT 1
                    """, [.integer(page)]) { $0.text(0) }.first
                if let remaining, let source = URL(string: address).flatMap(KeptAddress.init) {
                    // A saved-only page gets its searchable title from a surviving edition.
                    try setTitle(remaining.isEmpty ? source.text : remaining, page: page, address: source)
                    try owesScrub()
                } else if remaining == nil {
                    try removePages([page])
                }
            }
            discardDamagedCopies()
            try await scrub()
        }
    }

    /// Applies the retention policy. Call it now and then, such as once a day.
    public func prune(now: Date = Date()) async throws {
        guard !isPrivate else { return }
        try await turn {
            try database.transaction {
                if let days = policy.snapshotDays {
                    try database.run("DELETE FROM snapshots WHERE pinned = 0 AND captured < ?", [.date(now - Double(days) * 86_400)])
                }
                var over = try database.scalar("SELECT coalesce(sum(bytes), 0) FROM snapshots") - policy.snapshotBytes
                if over > 0 {
                    for (id, bytes) in try database.query("SELECT id, bytes FROM snapshots WHERE pinned = 0 ORDER BY captured", [], { ($0.int(0), $0.int(1)) }) where over > 0 {
                        try database.run("DELETE FROM snapshots WHERE id = ?", [.int(id)])
                        over -= bytes
                    }
                }
                if let days = policy.historyDays { try removeVisits(from: .distantPast, to: now - Double(days) * 86_400, sparingPinned: true) }
                let extra = try database.query("""
                    SELECT id FROM (SELECT id, row_number() OVER (PARTITION BY page ORDER BY last_seen DESC, id DESC) AS place FROM revisions) WHERE place > ?
                    """, [.int(max(1, policy.revisionsPerPage))]) { Int64($0.int(0)) }
                for revision in extra { try removeRevision(revision) }
                if !extra.isEmpty { try owesScrub() }
                try removeEmptyPages()
            }
            if let days = policy.historyDays {
                for copy in damagedCopies() where Self.created(copy) < now - Double(days) * 86_400 { try? FileManager.default.removeItem(at: copy) }
            }
            try await scrub()
        }
    }

    private func removeRevision(_ revision: Int64) throws {
        try database.run("INSERT INTO words (words, rowid, body) VALUES ('delete', ?, ?)", [.integer(revision), .text(Self.words(try passages(revision: revision)))])
        try database.run("DELETE FROM revisions WHERE id = ?", [.integer(revision)])
    }

    /// Written with the deletion itself, so a crash cannot separate them.
    private func owesScrub() throws { try database.run("INSERT OR IGNORE INTO unfinished (chore) VALUES ('scrub')") }

    private func removePages(_ pages: [Int64]) throws {
        for page in pages {
            for revision in try database.query("SELECT id FROM revisions WHERE page = ?", [.integer(page)], { Int64($0.int(0)) }) { try removeRevision(revision) }
            try database.run("DELETE FROM titles WHERE rowid = ?", [.integer(page)])
            try database.run("DELETE FROM pages WHERE id = ?", [.integer(page)])
        }
        try database.run("DELETE FROM sites WHERE id NOT IN (SELECT site FROM pages)")
        if !pages.isEmpty { try owesScrub() }
    }

    private func removeEmptyPages() throws {
        try removePages(try database.query("""
            SELECT id FROM pages WHERE visits = 0 AND NOT EXISTS (SELECT 1 FROM snapshots WHERE page = pages.id)
            """) { Int64($0.int(0)) })
    }

    /// Removes visits in a stretch of time and whatever was only seen then.
    private func removeVisits(from start: Date, to end: Date, sparingPinned: Bool) throws {
        let span: [SQLValue] = [.date(start), .date(end)]
        let spared = sparingPinned ? "AND page NOT IN (SELECT page FROM snapshots WHERE pinned = 1)" : ""
        let touched = try database.query("SELECT DISTINCT page FROM visits WHERE at >= ? AND at < ?", span) { Int64($0.int(0)) }
        try database.run("DELETE FROM visits WHERE at >= ? AND at < ?", span)
        for page in touched {
            try database.run("UPDATE pages SET visits = (SELECT count(*) FROM visits WHERE page = pages.id), last_visit = (SELECT max(at) FROM visits WHERE page = pages.id) WHERE id = ?", [.integer(page)])
        }
        if !sparingPinned { try database.run("DELETE FROM snapshots WHERE captured >= ? AND captured < ?", span) }
        let revisions = try database.query("SELECT id FROM revisions WHERE first_seen >= ? AND last_seen < ? \(spared)", span) { Int64($0.int(0)) }
        for revision in revisions { try removeRevision(revision) }
        if !revisions.isEmpty { try owesScrub() }
        // Text also seen outside the span stays, without saying it was seen inside it.
        try database.run("UPDATE revisions SET first_seen = last_seen WHERE first_seen >= ? AND first_seen < ?", span)
        try database.run("UPDATE revisions SET last_seen = first_seen WHERE last_seen >= ? AND last_seen < ?", span)
        try database.run("UPDATE pages SET position = NULL, position_passage = NULL, position_at = NULL WHERE position_at >= ? AND position_at < ?", span)
        try removeEmptyPages()
    }

    private var needsScrub: Bool { get throws { try database.scalar("SELECT count(*) FROM unfinished") > 0 } }

    /// Ichor quit in the middle of a deletion, or between excluding a site and deleting it.
    private var isBehind: Bool { get throws { try needsScrub || !excludedButKept.isEmpty } }

    private var excludedButKept: [String] {
        get throws { try excluded.isEmpty ? [] : database.query("SELECT host FROM sites") { $0.text(0) }.filter(isExcluded) }
    }

    private func catchUp() async throws {
        for host in try excludedButKept { try await forget(.site(host)) }
        try await turn { try await scrub() }
    }

    /// Clears deleted words from the index and the log.
    ///
    /// The index removes words in place, but it also keeps some words as signposts between its pages, and
    /// those stay. Merging every page into new ones is the only supported way to drop them. It is done in
    /// slices, so searches can run in between.
    private func scrub() async throws {
        if try needsScrub {
            for table in ["words", "titles"] {
                // A lone segment is never rewritten, so there must be a second one to merge it with.
                let columns = table == "words" ? "(rowid, body) VALUES (0, 'a')" : "(rowid, title, address, stems) VALUES (0, 'a', 'a', 'a')"
                try database.run("INSERT INTO \(table)\(columns)")
                var pages = -Self.mergeSlice
                while true {
                    let before = try database.scalar("SELECT total_changes()")
                    try database.run("INSERT INTO \(table)(\(table), rank) VALUES ('merge', ?)", [.int(pages)])
                    if try database.scalar("SELECT total_changes()") - before < 2 { break }
                    pages = Self.mergeSlice
                    await Task.yield()
                }
                if table == "words" { try database.run("INSERT INTO words (words, rowid, body) VALUES ('delete', 0, 'a')") }
                else { try database.run("DELETE FROM titles WHERE rowid = 0") }
            }
            try database.run("DELETE FROM unfinished")
        }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// Index pages merged between chances for a search to run.
    private static let mergeSlice = 400

    /// Replaces the file with one that holds only the policy and excluded sites.
    private func startOver() throws {
        guard let file else { return }
        let files = FileManager.default
        let fresh = file.appendingPathExtension("new")
        for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: fresh.path + suffix) }
        do {
            let empty = try Database(.file(fresh), migrations: Self.migrations)
            try Self.prepare(empty)
            try Self.write(policy, excluded, in: empty)
            try empty.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        // The old connection has to close before its file is replaced.
        database = try Database(.memory, migrations: Self.migrations)
        for suffix in ["-wal", "-shm"] { try? files.removeItem(atPath: file.path + suffix) }
        guard rename(fresh.path, file.path) == 0 else {
            database = try Database(.file(file), migrations: Self.migrations)
            throw CocoaError(.fileWriteUnknown)
        }
        database = try Database(.file(file), migrations: Self.migrations)
        discardDamagedCopies()
    }

    private func damagedCopies() -> [URL] {
        guard let file else { return [] }
        let folder = file.deletingLastPathComponent()
        return (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey]))?
            .filter { $0.lastPathComponent.hasPrefix("Memory.damaged-") } ?? []
    }

    private static func created(_ file: URL) -> Date { (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }

    /// A damaged file cannot be edited, so a deletion removes it whole.
    private func discardDamagedCopies() {
        for copy in damagedCopies() { try? FileManager.default.removeItem(at: copy) }
    }

    // MARK: Storage

    public func storage(sites limit: Int = 100) throws -> RecallStorage {
        let sizes = ["", "-wal"].map { suffix in
            file.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path + suffix)[.size] as? Int } ?? 0
        }
        let sites = try database.query("""
            SELECT host, count(*), sum(visits), (SELECT coalesce(sum(bytes), 0) FROM snapshots JOIN pages AS saved ON saved.id = snapshots.page WHERE saved.site = sites.id)
            FROM sites JOIN pages ON pages.site = sites.id GROUP BY sites.id ORDER BY sum(visits) DESC, host LIMIT ?
            """, [.int(limit)]) { RecallStorage.Site(id: $0.text(0), pages: $0.int(1), visits: $0.int(2), snapshotBytes: $0.int(3)) }
        return RecallStorage(
            fileBytes: sizes.reduce(0, +), pages: try database.scalar("SELECT count(*) FROM pages"), visits: try database.scalar("SELECT count(*) FROM visits"),
            revisions: try database.scalar("SELECT count(*) FROM revisions"), textBytes: try database.scalar("SELECT coalesce(sum(size), 0) FROM revisions"),
            snapshots: try database.scalar("SELECT count(*) FROM snapshots"), snapshotBytes: try database.scalar("SELECT coalesce(sum(bytes), 0) FROM snapshots"),
            pinnedBytes: try database.scalar("SELECT coalesce(sum(bytes), 0) FROM snapshots WHERE pinned = 1"), sites: sites)
    }
}

/// Passages packed for storage: compact, and quick to read back when a search looks through them.
enum PassageStore {
    // Document text never holds these. `PageDocument.validated` removes control characters.
    private static let field: UInt8 = 1, record: UInt8 = 2

    static func packed(_ passages: [PageDocument.Passage]) throws -> Data {
        var data = Data()
        for passage in passages {
            if !data.isEmpty { data.append(record) }
            data.append(contentsOf: passage.id.utf8)
            data.append(field)
            data.append(contentsOf: passage.kind.rawValue.utf8)
            data.append(field)
            // A space, because words are split the same way at either, and deleting must regenerate the same words.
            data.append(contentsOf: passage.text.utf8.lazy.map { $0 == field || $0 == record ? 32 : $0 })
        }
        return try compressed(data)
    }

    /// Splits bytes, not characters, because every search does this to a few hundred kilobytes.
    static func unpacked(_ data: Data) throws -> [PageDocument.Passage] {
        try expanded(data).withUnsafeBytes { bytes in
            bytes.split(separator: record).compactMap { record in
                let fields = record.split(separator: field, maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3, let kind = PageDocument.Block.Kind(rawValue: String(decoding: fields[1], as: UTF8.self)) else { return nil }
                return PageDocument.Passage(id: String(decoding: fields[0], as: UTF8.self), kind: kind, text: String(decoding: fields[2], as: UTF8.self))
            }
        }
    }

    static func compressed(_ data: Data) throws -> Data {
        data.isEmpty ? data : try (data as NSData).compressed(using: .lzfse) as Data
    }

    static func expanded(_ data: Data) throws -> Data {
        data.isEmpty ? data : try (data as NSData).decompressed(using: .lzfse) as Data
    }
}
