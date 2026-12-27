import Foundation

/// A snapshot compressed and ready to write. Made outside the actor.
struct PreparedSnapshot: Sendable {
    let title: String
    let revision: String
    let document: Data
    let pictures: [Int: Data]

    /// Nil address means the document must not be kept.
    init(_ document: PageDocument, pictures: [Int: Data]) throws {
        guard let address = URL(string: document.source).flatMap(KeptAddress.init) else { throw SnapshotRefused.address }
        let clean = document.keepingNoSecrets(at: address)
        title = clean.title
        revision = document.revision
        self.document = try PassageStore.compressed(clean.encoded())
        self.pictures = pictures
    }

    var bytes: Int { document.count + pictures.values.reduce(0) { $0 + $1.count } }
}

enum SnapshotRefused: LocalizedError, Equatable {
    case address, excludedSite, privateWindow

    var errorDescription: String? {
        switch self {
        case .address: "Only web pages and files can be saved."
        case .excludedSite: "This site is excluded from memory. Include it again to save its pages."
        case .privateWindow: "Pages in private windows are not saved."
        }
    }
}

extension Recall {
    /// Saves a page for offline reading because someone asked to. Works while collection is off, because
    /// asking is a choice to keep this page, but not for excluded sites or private windows.
    ///
    /// Saving the same content again keeps one snapshot, with the later date and any new pictures.
    @discardableResult
    func saveSnapshot(_ document: PageDocument, pictures: [Int: Data] = [:], pinned: Bool = false, at date: Date = Date()) async throws -> SnapshotID {
        guard !isPrivate else { throw SnapshotRefused.privateWindow }
        guard let url = URL(string: document.source), let address = KeptAddress(url) else { throw SnapshotRefused.address }
        let prepared = try await Self.prepareSnapshot(document, pictures: pictures)
        // Checked after the wait, because the site may have been excluded meanwhile.
        guard !isExcluded(address.url) else { throw SnapshotRefused.excludedSite }
        return try database.transaction {
            try keep(prepared, page: try page(address, title: prepared.title), captured: date, pinned: pinned)
        }
    }

    private nonisolated static func prepareSnapshot(_ document: PageDocument, pictures: [Int: Data]) async throws -> PreparedSnapshot {
        try PreparedSnapshot(document, pictures: pictures)
    }

    @discardableResult
    func keep(_ snapshot: PreparedSnapshot, page: Int64, captured: Date, pinned: Bool) throws -> SnapshotID {
        try database.run("""
            INSERT INTO snapshots (page, revision, captured, title, bytes, pinned, document) VALUES (?, ?, ?, ?, 0, ?, ?)
            ON CONFLICT (page, revision) DO UPDATE SET captured = max(captured, excluded.captured), title = excluded.title,
                pinned = max(pinned, excluded.pinned), document = excluded.document
            """, [.integer(page), .text(snapshot.revision), .date(captured), .text(snapshot.title), .bool(pinned), .blob(snapshot.document)])
        let id = Int64(try database.scalar("SELECT id FROM snapshots WHERE page = ? AND revision = ?", [.integer(page), .text(snapshot.revision)]))
        for (picture, data) in snapshot.pictures {
            try database.run("INSERT OR REPLACE INTO pictures (snapshot, picture, data) VALUES (?, ?, ?)", [.integer(id), .int(picture), .blob(data)])
        }
        try database.run("""
            UPDATE snapshots SET bytes = length(document) + (SELECT coalesce(sum(length(data)), 0) FROM pictures WHERE snapshot = snapshots.id) WHERE id = ?
            """, [.integer(id)])
        return SnapshotID(value: id)
    }

    /// Saved versions of a page, newest first. With no address, the latest saved pages.
    func snapshots(of url: URL? = nil, limit: Int = 200) throws -> [SnapshotInfo] {
        let address = url.flatMap(KeptAddress.init)
        if url != nil, address == nil { return [] }
        return try database.query("""
            SELECT snapshots.id, address, snapshots.title, revision, captured, bytes, pinned FROM snapshots JOIN pages ON pages.id = page
            WHERE ?1 IS NULL OR address = ?1 ORDER BY captured DESC, snapshots.id DESC LIMIT ?2
            """, [.optional(address) { .text($0.text) }, .int(max(0, limit))]) { row in
            URL(string: row.text(1)).map {
                SnapshotInfo(id: SnapshotID(value: Int64(row.int(0))), url: $0, title: row.text(2), revision: row.text(3), captured: row.date(4),
                             bytes: row.int(5), isPinned: row.bool(6))
            }
        }.compactMap { $0 }
    }

    /// The saved document. Nil if it was deleted.
    func snapshot(_ id: SnapshotID) throws -> PageDocument? {
        try database.query("SELECT document FROM snapshots WHERE id = ?", [.integer(id.value)]) {
            try JSONDecoder().decode(PageDocument.self, from: PassageStore.expanded($0.data(0)))
        }.first
    }

    func pictures(in id: SnapshotID) throws -> [Int: Data] {
        Dictionary(uniqueKeysWithValues: try database.query("SELECT picture, data FROM pictures WHERE snapshot = ?", [.integer(id.value)]) { ($0.int(0), $0.data(1)) })
    }

    func pinSnapshot(_ id: SnapshotID, _ pinned: Bool) throws {
        try database.run("UPDATE snapshots SET pinned = ? WHERE id = ?", [.bool(pinned), .integer(id.value)])
    }
}
