import Foundation
import IchorCore
import Testing

private func article(_ source: URL) -> PageDocument {
    PageDocument(title: "A database article", source: source.absoluteString, captured: 1, omitted: [], blocks: [
        .init(id: "p1", kind: .heading, level: 1, spans: [.init(t: "A database article")]),
        .init(id: "p2", kind: .quote, blocks: [
            .init(id: "p3", kind: .paragraph, spans: [.init(t: "An inverted index identifies each matching passage.")]),
        ]),
    ])
}

@Test func recallCleansDecoratedAddressesWithoutChangingOrdinaryWords() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let secret = "crimsoncanary"
    let source = try #require(URL(string: "https://db.example/guide"))
    let destination = "https://reader:\(secret)@db.example/guide?edition=3&access_token=\(secret)#notes"
    let cleaned = "https://db.example/guide?edition=3#notes"
    let original = "Preview – (\(destination)), then db.example/chapter?sig=\(secret)&n=8."
    let expected = "Preview – (\(cleaned)), then db.example/chapter?n=8."
    let mail = "mailto:guide+help@example.test?body=https%3A%2F%2Fdb.example%2F%3Fsig%3D\(secret)"
    let unsafe = "mailto:guide@example.test%3Fbody=\(secret)"
    var page = article(source)
    page.title = original
    page.blocks.append(.init(id: "", kind: .table, rows: [[.init(spans: [
        .init(t: "Notes", h: destination), .init(t: "Help", h: mail), .init(t: "Malformed", h: unsafe),
        .init(t: "Sign in", h: "\(source)#access_token%3D\(secret)"),
    ])]]))
    let id: SnapshotID
    do {
        let recall = try await Recall.open(folder)
        let recorded = try await recall.recordVisit(source, title: original)
        let visit = try #require(recorded)
        #expect(try await recall.recentlyRead().first?.title == expected)
        try await recall.updateVisit(visit, title: "Article “\(destination)” | Mail: \(mail)")
        #expect(try await recall.recentlyRead().first?.title == "Article “\(cleaned)” | Mail: mailto:guide+help@example.test")
        #expect(try await recall.index(page, visit: visit) == .indexed)
        #expect(try await recall.search("inverted index").first?.title == expected)
        id = try await recall.saveSnapshot(page, pinned: true)
    }
    let reopened = try await Recall.open(folder)
    #expect(try await reopened.history().days.flatMap(\.entries).map(\.title) == [expected])
    #expect(try await reopened.recentlyRead().first?.title == expected)
    #expect(try await reopened.search(secret).isEmpty)
    let saved = try await reopened.snapshot(id)
    let snapshot = try #require(saved)
    #expect(snapshot.title == expected)
    #expect(snapshot.blocks.last?.rows?.first?.first?.spans.map(\.h) ==
            [cleaned, "mailto:guide+help@example.test", nil, source.absoluteString])
    #expect(try snapshot.encoded().range(of: Data(secret.utf8)) == nil)
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
        #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil)
    }
    #expect(PageDocument.keptTitle(expected) == expected)
    #expect(PageDocument.keptTitle("Link: user:\(secret)@db.example/guide?lang=en&token=\(secret)") ==
            "Link: db.example/guide?lang=en")
    #expect(PageDocument.keptTitle("Inbox: https://db.example/#/mail?sort=up&access_token=\(secret)") ==
            "Inbox: https://db.example/#/mail?sort=up")
    for title in ["Why?", "Is $1.50? A price guide", "Tokens? access_token=word is a sample.", "Use swift.org? Yes!"] {
        #expect(PageDocument.keptTitle(title) == title)
    }
}

@Test func readerAndRecallReferToTheSamePassageAcrossRestartsAndExclusions() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try #require(URL(string: "https://db.example/guide?token=privatevalue"))
    let document = try PageDocument.validated(article(source))
    let tuesday = try Date("2026-03-10T12:00:00Z", strategy: .iso8601)
    let thursday = tuesday.addingTimeInterval(2 * 86400)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let photo = Data("Synthetic picture payload".utf8)
    let position = ReadingPosition(fraction: 0.45, passage: "p3")
    let normal = folder.appending(path: "Personal")
    let other = try await Recall.open(folder.appending(path: "Research"))
    let visit: VisitID
    do {
        let memory = try await Recall.open(normal)
        let recorded = try await memory.recordVisit(source, title: document.title, at: tuesday)
        visit = try #require(recorded)
        try await memory.updateVisit(visit, position: position)
        #expect(try await memory.index(document, visit: visit, at: tuesday) == .indexed)
        try await memory.saveSnapshot(document, pictures: [0: photo], pinned: true, at: tuesday)
    }
    let memory = try await Recall.open(normal)
    let articles = try await memory.search("that database article last Tuesday", now: thursday, calendar: calendar)
    #expect(articles.first?.visited == tuesday && articles.first?.position == position)
    let hits = try await memory.search("inverted index")
    let hit = try #require(hits.first)
    #expect(hit.url.absoluteString == "https://db.example/guide")
    #expect(hit.hasSnapshot && hit.excerpt?.passage == "p3")
    let copies = try await memory.snapshots(of: hit.url)
    let copy = try #require(copies.first)
    let saved = try await memory.snapshot(copy.id)
    #expect(saved?.blocksInOrder.map(\.id) == ["p1", "p2", "p3"])
    #expect(saved?.passages.last?.id == hit.excerpt?.passage && saved?.revision == document.revision)
    #expect(try await memory.pictures(in: copy.id) == [0: photo])
    #expect(try await other.search("inverted index").isEmpty)
    #expect(try await other.snapshot(copy.id) == nil)
    #expect(try await other.readingPosition(for: source) == nil)

    try await memory.exclude("db.example")
    #expect(try await memory.index(document, visit: visit) == .refused)
    #expect(try await memory.recordVisit(source, title: document.title) == nil)
    #expect(try await memory.search("inverted index").isEmpty)
    #expect(try await memory.snapshot(copy.id) == nil)
    #expect(try await memory.pictures(in: copy.id).isEmpty)
    #expect(try await memory.readingPosition(for: source) == nil)
    #expect(try await other.recordVisit(source, title: document.title) != nil)
    for file in try FileManager.default.contentsOfDirectory(at: normal, includingPropertiesForKeys: nil) {
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: photo) == nil)
        #expect(bytes.range(of: Data("privatevalue".utf8)) == nil)
    }
}

@Test func privateMemoryCannotBeEnabledOrSaveOffline() async throws {
    let memory = Recall()
    let source = try #require(URL(string: "https://secret.example/"))
    try await memory.setPolicy(RecallPolicy(collects: true, savesSnapshots: true))
    #expect(memory.file == nil)
    #expect(try await memory.recordVisit(source, title: "Do not keep") == nil)
    await #expect(throws: SnapshotRefused.privateWindow) {
        try await memory.saveSnapshot(article(source))
    }
    #expect(try await memory.history().days.isEmpty)
    #expect(try await memory.storage().pages == 0)
}

@Test func cancelledSnapshotLeavesNoPageOrPictures() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let source = try #require(URL(string: "https://cancelled.example/page"))
    let operation = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await memory.saveSnapshot(article(source), pictures: [1: Data([1])])
    }
    await #expect(throws: CancellationError.self) { try await operation.value }
    #expect(try await memory.storage().pages == 0)
}

@Test func documentLimitsApplyBeforeTheNativeBoundary() throws {
    let source = try #require(URL(string: "https://reader.example/"))
    var doc = article(source)
    #expect(throws: PageDocument.Rejected.self) { try PageDocument.validated(doc, limits: .init(depth: 1)) }
    #expect(throws: PageDocument.Rejected.self) { try PageDocument.validated(doc.encoded(), limits: .init(bytes: 8)) }
    doc.blocks = [.init(id: "f", kind: .figure, image: .init(id: -1, width: 1, height: 1, alt: "Invalid picture"))]
    #expect(throws: PageDocument.Rejected.self) { try PageDocument.validated(doc) }
    doc.blocks = []
    doc.captured = .nan
    #expect(throws: PageDocument.Rejected.self) { try PageDocument.validated(doc) }
}

@Test func liveCaptureValidatesTheArticleAndCombinesBothSensitivitySignals() async throws {
    let source = try #require(URL(string: "https://reader.example/guide?edition=4#field"))
    var document = article(source)
    document.blocks[0].id = "untrusted"
    func extracted(sensitive: Bool) throws -> ExtractedWebPage {
        let content = String(decoding: try document.encoded(), as: UTF8.self)
        return try JSONDecoder().decode(ExtractedWebPage.self, from: Data("""
            {"readable":true,"sensitive":\(sensitive),"page_title":"Guide","scripts":0,
             "pictures":[{"src":"story.jpg","width":320,"height":150}],"full_pictures":[],
             "controls":[],"forms":[],"document":\(content),"full_document":\(content)}
            """.utf8))
    }
    for engine in [false, true] {
        let page = try extracted(sensitive: engine)
        for host in [false, true] {
            let capture = try await PageCapture(page, at: source, sensitive: host)
            #expect(capture.sensitive == (engine || host))
            #expect(capture.document.source == source.absoluteString)
            #expect(capture.document.blocks.first?.id == "p1")
            #expect(capture.document.captured > 1)
            #expect(capture.pictures == [.init(src: "story.jpg", width: 320, height: 150)])
        }
        await #expect(throws: CancellationError.self) {
            try await PageCapture(page, at: source.appending(path: "different"))
        }
    }
    document.blocks[0].spans = [.init(t: "\u{2003} \n")]
    #expect(document.hasPassages && document.passages.map(\.id) == ["p3"])
    document.blocks[1].blocks = [.init(id: "empty", kind: .code, text: "\t \u{a0}")]
    #expect(!document.hasPassages && document.passages.isEmpty)
    document.ichorDocument += 1
    let unsupported = try extracted(sensitive: false)
    await #expect(throws: PageDocument.Rejected.self) {
        try await PageCapture(unsupported, at: source)
    }
}

@Test func recentlyReadCountsDistinctTitledPagesAfterRepeatedReloads() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let time = Date(timeIntervalSince1970: 1000)
    for title in ["Old", "Third", "Second"] {
        let url = try #require(URL(string: "https://recent.example/\(title)"))
        _ = try await memory.recordVisit(url, title: title, at: time)
    }
    let first = try #require(URL(string: "https://recent.example/first"))
    for reload in 0..<60 {
        let tracked = first.appending(queryItems: [.init(name: "utm_source", value: String(reload))])
        _ = try await memory.recordVisit(tracked, title: "First", at: time + Double(reload))
    }
    let untitled = try #require(URL(string: "https://recent.example/empty"))
    _ = try await memory.recordVisit(untitled, title: "", at: time + 90)
    let recent = try await memory.recentlyRead()
    #expect(recent.map(\.title) == ["First", "Second", "Third"])
    #expect(recent.first?.date == time + 59)
    #expect(try await memory.recentlyRead(0).isEmpty)
    try await memory.forget(.page(first))
    #expect(try await memory.recentlyRead().map(\.title) == ["Second", "Third", "Old"])
}

@Test func delayedPositionFromAnEarlierViewCannotOverwriteANewerOne() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let source = try #require(URL(string: "https://read.example/article"))
    let visit = try await memory.recordVisit(source, title: "Article")
    let id = try #require(visit)
    let first = ReadingPosition(fraction: 0.1, passage: "p2")
    let last = ReadingPosition(fraction: 0.7, passage: "p10")
    let now = Date()
    try await memory.updateVisit(id, position: last, at: now)
    try await memory.updateVisit(id, position: first, at: now - 1)
    #expect(try await memory.readingPosition(for: source) == last)
}

@Test func longPassageKeepsAnExactAnchorAndItsOwnOfflineRevision() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let source = try #require(URL(string: "https://archive.example/editions"))
    let text = String(repeating: "Old text for the first edition. ", count: 24)
        + "The hidden garden contains a single damask rose. "
        + String(repeating: "More text after the central clue. ", count: 24)
    var first = article(source)
    first.blocks = [.init(id: "p1", kind: .paragraph, spans: [.init(t: text)])]
    let recorded = try await memory.recordVisit(source, title: first.title)
    let visit = try #require(recorded)
    let now = Date()
    try await memory.index(first, visit: visit, at: now)
    let original = try await memory.saveSnapshot(first, at: now)
    let revised = article(source)
    try await memory.index(revised, visit: visit, at: now + 60)
    let latest = try await memory.saveSnapshot(revised, at: now + 60)
    let hits = try await memory.search("damask rose")
    let hit = try #require(hits.first)
    let excerpt = try #require(hit.excerpt)
    #expect(excerpt.text.hasPrefix("…") && excerpt.text.hasSuffix("…"))
    #expect(text.contains(excerpt.anchor) && excerpt.anchor.contains("damask rose"))
    #expect(excerpt.highlights.map { (excerpt.text as NSString).substring(with: $0) } == ["damask", "rose"])
    #expect(hit.matchingSnapshot == original)
    #expect(try await memory.snapshots(of: source).first?.id == latest)
}

@Test func archivedCopyMetadataUsesItsExactEditionAndProfileOutsideTheRecentList() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder.appending(path: "Personal"))
    let other = try await Recall.open(folder.appending(path: "Research"))
    let url = try #require(URL(string: "https://edition.example/index?token=secret"))
    let first = try await memory.saveSnapshot(article(url), pinned: true)
    let original = try #require(try await memory.snapshots().first)
    var next = article(url)
    next.blocks.append(.init(id: "p4", kind: .paragraph, spans: [.init(t: "New revision")]))
    let second = try await memory.saveSnapshot(next, at: original.captured + 10)
    #expect(try await memory.snapshots(limit: 1).map(\.id) == [second])
    #expect(try await memory.snapshotInfo(first) == original)
    #expect(original.url.absoluteString == "https://edition.example/index")
    #expect(try await other.snapshotInfo(first) == nil)
    try await memory.deleteSnapshot(first)
    #expect(try await memory.snapshotInfo(first) == nil)
    #expect(try await memory.snapshotInfo(second)?.id == second)
}

@Test func deletingOneSavedRevisionRetainsOtherCopiesAndLiveHistory() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let source = try #require(URL(string: "https://editions.example/story"))
    var changed = article(source)
    changed.blocks.append(.init(id: "p4", kind: .paragraph, spans: [.init(t: "The new edition arrived in August.")]))
    let recorded = try await memory.recordVisit(source, title: changed.title)
    let visit = try #require(recorded)
    _ = try await memory.index(changed, visit: visit)
    let earlier = try await memory.saveSnapshot(article(source), pictures: [1: Data([4, 9])])
    let marker = Data("removed-picture-8186".utf8)
    let later = try await memory.saveSnapshot(changed, pictures: [2: marker], pinned: true)
    let present = try await memory.search("August")
    #expect(present.first?.matchingSnapshot == later)
    try await memory.deleteSnapshot(later)
    try await memory.deleteSnapshot(later)
    #expect(try await memory.pictures(in: later).isEmpty)
    #expect(try await memory.snapshot(later) == nil)
    #expect(try await memory.pictures(in: earlier) == [1: Data([4, 9])])
    #expect(try await memory.snapshots(of: source).map(\.id) == [earlier])
    let kept = try await memory.search("August")
    #expect(kept.count == 1 && kept.first?.matchingSnapshot == nil && kept.first?.hasSnapshot == true)
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
        #expect(try Data(contentsOf: file).range(of: marker) == nil)
    }
    try await memory.deleteSnapshot(earlier)
    #expect(try await memory.history().days.flatMap(\.entries).map(\.id) == [visit])
    #expect(try await memory.search("August").first?.hasSnapshot == false)
}

@Test func offlineReadingRestoresAcrossLaunchWithoutCreatingAVisitAndRejectsStaleUpdates() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try #require(URL(string: "https://alone.example/book?utm_source=test"))
    let latest = ReadingPosition(fraction: 0.72, passage: "p3")
    let old = ReadingPosition(fraction: 0.3, passage: "p1")
    let saved: SnapshotID
    let now = Date()
    do {
        let memory = try await Recall.open(folder)
        saved = try await memory.saveSnapshot(article(source))
        try await memory.updatePosition(latest, for: saved, at: now)
        try await memory.updatePosition(old, for: saved, at: now - 60)
        try await memory.updatePosition(ReadingPosition(fraction: .nan), for: saved, at: now + 1)
    }
    let memory = try await Recall.open(folder)
    #expect(try await memory.history().days.isEmpty)
    #expect(try await memory.readingPosition(for: source) == latest)
    try await memory.setPolicy(.init(collects: false))
    try await memory.updatePosition(old, for: saved, at: now + 2)
    #expect(try await memory.readingPosition(for: source) == latest)
    try await memory.deleteSnapshot(saved)
    #expect(try await memory.storage().pages == 0)
    #expect(try await memory.search("database").isEmpty)
    try await memory.setPolicy(.init())
    let replacement = try await memory.saveSnapshot(article(source))
    #expect(replacement != saved)
    try await memory.updatePosition(old, for: saved, at: now + 3)
    #expect(try await memory.readingPosition(for: source) == nil)
    try await memory.updatePosition(ReadingPosition(fraction: 3), for: replacement)
    #expect(try await memory.readingPosition(for: source)?.fraction == 1)
    try await memory.forget(.everything)
    try await memory.updatePosition(old, for: replacement)
    #expect(try await memory.readingPosition(for: source) == nil)
    #expect(try await memory.storage().pages == 0)
}

@Test func removingTheLatestSavedOnlyEditionReindexesTheSurvivingTitle() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try #require(URL(string: "https://edition.example/"))
    let memory = try await Recall.open(folder)
    var document = article(source)
    document.title = "Retained landscape"
    let original = try await memory.saveSnapshot(document)
    document.title = "Removed meadowlark"
    let copy = try await memory.saveSnapshot(document)
    #expect(try await memory.search("meadowlark").first?.title == document.title)
    try await memory.deleteSnapshot(copy)
    #expect(try await memory.search("meadowlark").isEmpty)
    #expect(try await memory.search("landscape").first?.title == "Retained landscape")
    #expect(try await memory.snapshots().map(\.id) == [original])
}

@Test func forgettingDuringCaptureCancelsOnlyTheOldMatchingReservation() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = try await Recall.open(folder)
    let source = try #require(URL(string: "https://read.example/story?utm_source=inbox"))
    let clean = try #require(URL(string: "https://read.example/story"))
    let other = try #require(URL(string: "https://other.example/article"))
    let date = Date.now
    let picture = Data("latest picture".utf8)
    for scope in [RecallScope.page(clean), .site("read.example"), .dates(.init(start: date - 5, end: date + 5)), .everything] {
        await #expect(throws: CancellationError.self) {
            try await memory.saveSnapshot(from: source, pinned: true, at: date) {
                try await memory.forget(scope)
                // A later explicit save of the same edition must win even when
                // the obsolete operation is the last one to finish.
                try await memory.saveSnapshot(article(clean), pictures: [0: picture], pinned: true, at: date)
                return (article(source), [0: Data("stale picture".utf8)])
            }
        }
        let copies = try await memory.snapshots()
        let saved = try #require(copies.first)
        #expect(copies.count == 1 && saved.url == clean && saved.isPinned)
        #expect(try await memory.pictures(in: saved.id) == [0: picture])
    }

    let surviving = try await memory.saveSnapshot(from: other, pinned: true) {
        try await memory.forget(.page(source))
        return (article(other), [:])
    }
    #expect(try await memory.snapshots().map(\.id) == [surviving])
    await #expect(throws: CancellationError.self) {
        try await memory.saveSnapshot(from: source, pinned: true) { (article(other), [:]) }
    }
    await #expect(throws: CancellationError.self) {
        try await memory.saveSnapshot(from: other, pinned: true) {
            try await memory.deleteSnapshot(surviving)
            return (article(other), [:])
        }
    }
    #expect(try await memory.storage().pages == 0)
}
