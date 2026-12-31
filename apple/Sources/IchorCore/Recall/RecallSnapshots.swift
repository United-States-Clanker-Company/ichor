import Foundation

/// Use exactly the same sanitized content for the index and the saved edition.
/// Only the old key, never the original links, is needed for an existing row.
struct KeptDocument {
    let page: PageDocument
    let revision: String
    let legacy: String

    init(_ document: PageDocument, at address: KeptAddress) throws {
        page = try PageDocument.validated(document).keepingNoSecrets(at: address)
        revision = page.revision
        legacy = document.textRevision
    }
}

/// A snapshot compressed and ready to write. Made outside the actor.
struct PreparedSnapshot: Sendable {
    let title: String
    let revision: String
    let legacy: String
    let document: Data
    let pictures: [Int: Data]

    init(_ document: KeptDocument, pictures: [Int: Data]) throws {
        let encoded = try document.page.encoded()
        guard encoded.count <= PageDocument.Limits().bytes else {
            throw PageDocument.Rejected("This page is too large to save as a document.")
        }
        title = document.page.title
        revision = document.revision
        legacy = document.legacy
        self.document = try PassageStore.compressed(encoded)
        self.pictures = pictures
    }
}

public enum SnapshotRefused: LocalizedError, Equatable {
    case address, excludedSite, privateWindow

    public var errorDescription: String? {
        switch self {
        case .address: "Only web pages and files can be saved."
        case .excludedSite: "This site is excluded from memory. Include it again to save its pages."
        case .privateWindow: "Pages in private windows are not saved."
        }
    }
}

extension Recall {
    /// Retiring a profile must also invalidate captures held by an open Reader.
    func cancelSnapshotPreparations() { preparingSnapshots.removeAll() }

    /// Saves a page for offline reading because someone asked to. Works while collection is off, because
    /// asking is a choice to keep this page, but not for excluded sites or private windows.
    ///
    /// Saving the same content again keeps one snapshot. Automatic captures
    /// cannot replace a pinned edition or change the date shown for it.
    @discardableResult
    public func saveSnapshot(_ document: PageDocument, pictures: [Int: Data] = [:], pinned: Bool = false, at date: Date = Date()) async throws -> SnapshotID {
        guard !isPrivate else { throw SnapshotRefused.privateWindow }
        guard let url = URL(string: document.source) else { throw SnapshotRefused.address }
        return try await saveSnapshot(from: url, pinned: pinned, at: date) { (document, pictures) }
    }

    /// Reserve the address before the first await in capture. Forget can then
    /// cancel this particular save even while its pictures are still loading.
    @discardableResult
    public func saveSnapshot(from url: URL, pinned: Bool, at date: Date = Date(),
                             capture: @Sendable () async throws -> (PageDocument, [Int: Data])) async throws -> SnapshotID {
        guard !isPrivate else { throw SnapshotRefused.privateWindow }
        guard let address = KeptAddress(url) else { throw SnapshotRefused.address }
        guard !isExcluded(address.url) else { throw SnapshotRefused.excludedSite }
        try Task.checkCancellation()
        let request = UUID()
        preparingSnapshots[request] = (address, date)
        defer { preparingSnapshots[request] = nil }
        let (document, pictures) = try await capture()
        try Task.checkCancellation()
        guard preparingSnapshots[request] != nil, URL(string: document.source).flatMap(KeptAddress.init) == address else {
            throw CancellationError()
        }
        let prepared = try await Self.prepareSnapshot(document, at: address, pictures: pictures)
        try Task.checkCancellation()
        // Checked after the wait, because the site may have been excluded meanwhile.
        guard !isExcluded(address.url) else { throw SnapshotRefused.excludedSite }
        guard preparingSnapshots[request] != nil else { throw CancellationError() }
        return try database.transaction {
            let page = try page(address, title: prepared.title, at: date)
            try upgradeRevision(on: page, legacy: prepared.legacy, current: prepared.revision) {
                try PageDocument.validated(document).passages
            }
            return try keep(prepared, page: page, captured: date, pinned: pinned)
        }
    }

    private nonisolated static func prepareSnapshot(_ document: PageDocument, at address: KeptAddress,
                                                    pictures: [Int: Data]) async throws -> PreparedSnapshot {
        try PreparedSnapshot(KeptDocument(document, at: address), pictures: pictures)
    }

    /// Upgrade only the affected old edition, in the same transaction as its
    /// next write. Prefer the structure actually on disk, even when the new
    /// page has exactly its text. IDs, pins, FTS rows and photos stay in place.
    func upgradeRevision(on page: Int64, legacy: String, current: String,
                         passages: () throws -> [PageDocument.Passage]) throws {
        let key: [SQLValue] = [.integer(page), .text(legacy)]
        let saved = try database.query("SELECT document FROM snapshots WHERE page = ? AND revision = ?", key) {
            try PageDocument.validated(PassageStore.expanded($0.data(0)))
        }.first
        let revision = saved?.revision ?? current
        if saved != nil {
            // Old titles could differ only by a tracking parameter. If their
            // sanitized contents coincide, keep both existing IDs usable.
            try database.run("UPDATE OR IGNORE snapshots SET revision = ? WHERE page = ? AND revision = ?", [.text(revision)] + key)
        }
        guard let indexed = try database.query("SELECT passages FROM revisions WHERE page = ? AND hash = ?", key,
                                               { try PassageStore.unpacked($0.data(0)) }).first else { return }
        // FTS deletion regenerates the original words from these passages.
        // An old, inconsistent row must never be retagged with different text.
        let updated = try saved?.passages ?? passages()
        guard indexed.elementsEqual(updated, by: { $0.kind == $1.kind && $0.text == $1.text }) else { return }
        try database.run("UPDATE OR IGNORE revisions SET hash = ?, passages = ? WHERE page = ? AND hash = ?",
                         [.text(revision), .blob(try PassageStore.packed(updated))] + key)
    }

    @discardableResult
    func keep(_ snapshot: PreparedSnapshot, page: Int64, captured: Date, pinned: Bool) throws -> SnapshotID {
        let changed = try database.run("""
            INSERT INTO snapshots (page, revision, captured, title, bytes, pinned, document) VALUES (?, ?, ?, ?, 0, ?, ?)
            ON CONFLICT (page, revision) DO UPDATE SET captured = excluded.captured, title = excluded.title,
                pinned = excluded.pinned, document = excluded.document
            WHERE excluded.captured > captured AND excluded.pinned >= pinned
            """, [.integer(page), .text(snapshot.revision), .date(captured), .text(snapshot.title), .bool(pinned), .blob(snapshot.document)])
        let id = Int64(try database.scalar("SELECT id FROM snapshots WHERE page = ? AND revision = ?", [.integer(page), .text(snapshot.revision)]))
        if changed == 0 {
            // A manual save may still be fetching pictures when the automatic
            // text capture finishes. Honor the pin and fill only empty slots.
            guard pinned, try database.run("UPDATE snapshots SET pinned = 1 WHERE id = ? AND pinned = 0", [.integer(id)]) > 0
            else { return SnapshotID(value: id) }
        }
        for (picture, data) in snapshot.pictures {
            try database.run("""
                INSERT INTO pictures (snapshot, picture, data) VALUES (?, ?, ?)
                ON CONFLICT (snapshot, picture) DO UPDATE SET data = excluded.data WHERE ?
                """, [.integer(id), .int(picture), .blob(data), .bool(changed > 0)])
        }
        try database.run("""
            UPDATE snapshots SET bytes = length(document) + (SELECT coalesce(sum(length(data)), 0) FROM pictures WHERE snapshot = snapshots.id) WHERE id = ?
            """, [.integer(id)])
        return SnapshotID(value: id)
    }

    private static let snapshotMetadata = """
        SELECT snapshots.id, address, snapshots.title, revision, captured, bytes, pinned
        FROM snapshots JOIN pages ON pages.id = page
        """

    private static func readSnapshotInfo(_ row: Database.Row) -> SnapshotInfo? {
        URL(string: row.text(1)).map {
            SnapshotInfo(id: SnapshotID(value: Int64(row.int(0))), url: $0, title: row.text(2), revision: row.text(3),
                         captured: row.date(4), bytes: row.int(5), isPinned: row.bool(6))
        }
    }

    /// Resolve an archived tab without expanding its document or loading any pictures.
    public func snapshotInfo(_ id: SnapshotID) throws -> SnapshotInfo? {
        try database.query(Self.snapshotMetadata + " WHERE snapshots.id = ?", [.integer(id.value)],
                           Self.readSnapshotInfo).first ?? nil
    }

    /// Saved versions of a page, newest first. With no address, the latest saved pages.
    public func snapshots(of url: URL? = nil, limit: Int = 200) throws -> [SnapshotInfo] {
        let address = url.flatMap(KeptAddress.init)
        if url != nil, address == nil { return [] }
        return try database.query("""
            \(Self.snapshotMetadata)
            WHERE ?1 IS NULL OR address = ?1 ORDER BY captured DESC, snapshots.id DESC LIMIT ?2
            """, [.optional(address) { .text($0.text) }, .int(max(0, limit))], Self.readSnapshotInfo).compactMap { $0 }
    }

    /// The saved document. Nil if it was deleted.
    public func snapshot(_ id: SnapshotID) throws -> PageDocument? {
        try database.query("SELECT document FROM snapshots WHERE id = ?", [.integer(id.value)]) {
            try PageDocument.validated(PassageStore.expanded($0.data(0)))
        }.first
    }

    public func pictures(in id: SnapshotID) throws -> [Int: Data] {
        Dictionary(uniqueKeysWithValues: try database.query("SELECT picture, data FROM pictures WHERE snapshot = ?", [.integer(id.value)]) { ($0.int(0), $0.data(1)) })
    }

    public func pinSnapshot(_ id: SnapshotID, _ pinned: Bool) throws {
        try database.run("UPDATE snapshots SET pinned = ? WHERE id = ?", [.bool(pinned), .integer(id.value)])
    }
}
