import Foundation
import IchorCore
import SQLite3
import Testing

final class SnapshotEditionTests: Sendable {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let source = URL(string: "https://articles.example/valve")!
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let picture = Data("saved diagram".utf8)

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func article(_ link: String, banner: Bool = false, captured: Double = 1) throws -> PageDocument {
        var blocks: [PageDocument.Block] = []
        if banner {
            blocks.append(.init(id: "", kind: .figure, image: .init(id: 0, width: 320, height: 240, alt: "")))
        }
        blocks.append(.init(id: "", kind: .figure, image: .init(id: banner ? 1 : 0, width: 64, height: 64, alt: "Diagram")))
        blocks.append(.init(id: "", kind: .paragraph, spans: [.init(t: "Mechanics of the valve", h: "https://parts.example/" + link)]))
        return try PageDocument.validated(.init(title: "Article", source: source.absoluteString, captured: captured,
                                                omitted: [], blocks: blocks))
    }

    @Test func automaticCapturesRespectThePinnedDocumentAndItsResourceIDs() async throws {
        let memory = try await Recall.open(folder)
        try await memory.setPolicy(.init(savesSnapshots: true))
        let visit = try #require(try await memory.recordVisit(source, title: "Article", at: date))
        let original = try article("old"), changedLink = try article("new"), moved = try article("new", banner: true)
        #expect(original.revision != changedLink.revision && changedLink.revision != moved.revision)
        let pin = try await memory.saveSnapshot(original, pictures: [0: picture], pinned: true, at: date)

        // A later text-only capture must not even change the displayed save date.
        let again = try article("old?token=privatevalue", captured: 2)
        #expect(try await memory.index(again, visit: visit, at: date + 1) == .indexed)
        #expect(try await memory.snapshots().map(\.id) == [pin])
        #expect(try await memory.snapshotInfo(pin)?.captured == date)
        #expect(try await memory.index(changedLink, visit: visit, at: date + 2) == .indexed)
        #expect(try await memory.index(moved, visit: visit, at: date + 3) == .indexed)
        let copies = try await memory.snapshots()
        #expect(copies.map(\.revision) == [moved.revision, changedLink.revision, original.revision])
        let latest = try #require(copies.first)
        #expect(try await memory.snapshot(pin) == original)
        #expect(try await memory.pictures(in: pin) == [0: picture])
        #expect(try await memory.snapshot(latest.id) == moved)
        #expect(try await memory.pictures(in: latest.id).isEmpty)
        let result = try #require(try await memory.search("valve").first)
        #expect(result.matchingSnapshot == latest.id && result.excerpt?.passage == "p3")
        let saved = try await memory.saveSnapshot(moved, pictures: [1: picture], pinned: true, at: date + 4)
        #expect(saved == latest.id)
        #expect(try await memory.pictures(in: saved) == [1: picture])
        #expect(try await memory.snapshotInfo(saved)?.isPinned == true)
        try await memory.deleteSnapshot(saved)
        #expect(try await memory.snapshot(pin) == original)
        #expect(try await memory.search("valve").first?.matchingSnapshot == nil)
    }

    @Test func staleCaptureCannotReplaceNewerPicturesDocumentOrPageTitle() async throws {
        let memory = try await Recall.open(folder)
        let old = try article("old"), current = try article("old", captured: 20)
        #expect(current.revision == old.revision)
        let id = try await memory.saveSnapshot(from: source, pinned: true, at: date) { [self] in
            try await memory.saveSnapshot(current, pictures: [0: picture], pinned: true, at: date + 20)
            var latest = try article("new", captured: 30)
            latest.title = "Newer engineering edition"
            try await memory.saveSnapshot(latest, pinned: true, at: date + 30)
            return (old, [0: Data("stale".utf8)])
        }
        #expect(try await memory.snapshotInfo(id)?.captured == date + 20)
        #expect(try await memory.snapshot(id) == current)
        #expect(try await memory.pictures(in: id) == [0: picture])
        #expect(try await memory.search("engineering").first?.title == "Newer engineering edition")
        #expect(try await memory.snapshots().count == 2)
    }

    @Test func aManualSaveFinishingAfterAutomaticIndexingStillAddsItsPictures() async throws {
        let memory = try await Recall.open(folder)
        try await memory.setPolicy(.init(savesSnapshots: true))
        let visit = try #require(try await memory.recordVisit(source, title: "Article", at: date))
        let older = try article("one"), newer = try article("one", captured: 2)
        let id = try await memory.saveSnapshot(from: source, pinned: true, at: date) { [self] in
            try await memory.index(newer, visit: visit, at: date + 1)
            return (older, [0: picture])
        }
        let copies = try await memory.snapshots()
        #expect(copies.count == 1 && copies.first?.id == id && copies.first?.isPinned == true)
        #expect(try await memory.snapshot(id) == newer)
        #expect(try await memory.pictures(in: id) == [0: picture])
        #expect(try await memory.storage().pinnedBytes == copies.first?.bytes)
    }

    @Test func tableAnchorsAndFiguresArePartOfAnEditionEvenWithUnchangedWords() async throws {
        let memory = try await Recall.open(folder)
        func table(_ anchor: String, width: Int) throws -> PageDocument {
            var document = try article("header")
            document.blocks[0].image?.width = width
            let cell = PageDocument.Cell(spans: [.init(t: "Parts", h: "https://parts.example/list#" + anchor)])
            document.blocks.append(.init(id: "p3", kind: .table, rows: [[cell]]))
            return document
        }
        let first = try table("one", width: 64), second = try table("two", width: 64)
        let third = try table("two", width: 128)
        #expect(first.passages == second.passages && second.passages == third.passages)
        let a = try await memory.saveSnapshot(first, pictures: [0: picture])
        let b = try await memory.saveSnapshot(second)
        let c = try await memory.saveSnapshot(third)
        #expect(a != b && b != c && a != c)
        #expect(try await memory.snapshot(a) == first)
        #expect(try await memory.snapshot(b) == second)
        #expect(try await memory.snapshot(c) == third)
        #expect(try await memory.pictures(in: c).isEmpty)
    }

    @Test func oldTextOnlyKeysRetainIDsAndResolvePassagesBeforeAndAfterTheFirstWrite() async throws {
        let original = try article("old"), saved = try article("new", banner: true)
        let id: SnapshotID, visit: VisitID
        do {
            let memory = try await Recall.open(folder)
            visit = try #require(try await memory.recordVisit(source, title: "Article", at: date))
            try await memory.index(original, visit: visit, at: date)
            id = try await memory.saveSnapshot(saved, pictures: [1: picture], pinned: true, at: date)
        }
        // The Mac text key for both editions at c75d08d. The index still had
        // p2 when an automatic save moved the passage in the document to p3.
        var database: OpaquePointer?
        try #require(sqlite3_open(folder.appending(path: "Memory.sqlite").path, &database) == SQLITE_OK)
        let status = sqlite3_exec(database, """
            UPDATE revisions SET hash = 'ba4dd22bbe159dc02177bbc06240a3e8';
            UPDATE snapshots SET revision = 'ba4dd22bbe159dc02177bbc06240a3e8';
            """, nil, nil, nil)
        sqlite3_close(database)
        try #require(status == SQLITE_OK)

        let memory = try await Recall.open(folder)
        let result = try #require(try await memory.search("valve").first)
        #expect(result.matchingSnapshot == id && result.excerpt?.passage == "p3")
        #expect(try await memory.index(saved, visit: visit, at: date + 1) == .unchanged)
        #expect(try await memory.snapshotInfo(id)?.revision == saved.revision)
        #expect(try await memory.storage().revisions == 1)
        let different = try await memory.saveSnapshot(original, pictures: [0: picture], at: date + 2)
        #expect(different != id)
        let reopened = try await Recall.open(folder)
        #expect(try await reopened.snapshot(id) == saved)
        #expect(try await reopened.pictures(in: id) == [1: picture])
        #expect(try await reopened.snapshotInfo(id)?.isPinned == true)
        #expect(try await reopened.search("valve").first?.excerpt?.passage == "p3")
        try await reopened.forget(.page(source))
        #expect(try await reopened.search("valve").isEmpty)
    }
}
