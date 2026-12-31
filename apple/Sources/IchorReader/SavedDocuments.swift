import Foundation
import IchorCore

public extension ReaderPage {
    static func reading(_ page: any LivePage, requireArticle: Bool) async throws -> ReaderPage {
        let visit = page.visit, navigation = page.navigationID
        let capture = try await page.capture()
        guard capture.document.hasPassages, !requireArticle || capture.readable else {
            throw Message(requireArticle ? "Reader couldn’t find an article on this page." : "This page has no text to read.")
        }
        try Task.checkCancellation()
        guard page.visit == visit, page.navigationID == navigation else { throw CancellationError() }
        let pictures = await PictureReader.read(capture.pictures)
        try Task.checkCancellation()
        guard page.visit == visit, page.navigationID == navigation else { throw CancellationError() }
        return ReaderPage(capture.document, pictures: pictures, origin: .live, sensitive: capture.sensitive)
    }

    static func saved(_ id: SnapshotID, in recall: Recall) async throws -> ReaderPage {
        guard let doc = try await recall.snapshot(id) else { throw Message("This saved copy is gone.") }
        let data = try await recall.pictures(in: id)
        let pictures = await expand(data)
        try Task.checkCancellation()
        return ReaderPage(doc, pictures: pictures, origin: .saved(Date(timeIntervalSince1970: doc.captured)))
    }

    /// A snapshot never fetches missing pictures from the original website.
    private nonisolated static func expand(_ data: [Int: Data]) async -> [DocumentRenderer.Picture] {
        var pictures: [DocumentRenderer.Picture] = []
        var left = PictureReader.decodedBudget
        for id in data.keys.sorted().prefix(PictureReader.most) {
            guard !Task.isCancelled, left >= 3 else { break }
            guard let data = data[id], let picture = PictureReader.expand(data, id: id, remainingBytes: left) else { continue }
            left -= picture.rgb.count
            pictures.append(picture)
        }
        return pictures
    }

    @discardableResult
    static func save(_ page: any LivePage, to memory: Recall, requireArticle: Bool = false) async throws -> SnapshotID {
        let visit = page.visit, navigation = page.navigationID
        return try await memory.saveSnapshot(from: page.url, pinned: true) { @MainActor in
            guard page.visit == visit, page.navigationID == navigation else { throw CancellationError() }
            let capture = try await page.capture()
            guard !capture.sensitive else { throw sensitivePage }
            if requireArticle && !capture.readable {
                throw Message("Reader couldn’t find an article here. Your link is still in Shared links. You can save the page manually from More actions.")
            }
            guard capture.document.hasPassages else { throw Message("There is no readable text to save on this page.") }
            guard page.visit == visit, page.navigationID == navigation else { throw CancellationError() }
            let pictures = await PictureReader.read(capture.pictures)
            let stored = try await compress(pictures)
            guard page.visit == visit, page.navigationID == navigation else { throw CancellationError() }
            return (capture.document, stored)
        }
    }

    @discardableResult
    func save(to memory: Recall) async throws -> SnapshotID {
        guard !sensitive else { throw Self.sensitivePage }
        guard let source = URL(string: document.source) else { throw SnapshotRefused.address }
        return try await memory.saveSnapshot(from: source, pinned: true) { [document, pictures] in
            (document, try await Self.compress(pictures))
        }
    }

    private static var sensitivePage: Message {
        Message("This page asks for a password or card, so Ichor won’t save a copy.")
    }

    private nonisolated static func compress(_ pictures: [DocumentRenderer.Picture]) async throws -> [Int: Data] {
        var stored: [Int: Data] = [:]
        for picture in pictures {
            try Task.checkCancellation()
            stored[picture.id] = PictureReader.compress(picture)
        }
        try Task.checkCancellation()
        return stored
    }
}
