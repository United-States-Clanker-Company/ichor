#if os(macOS)
import BloodletterWeb
import IchorCore
import IchorReader
import XCTest

@MainActor final class OfflineSaveTests: XCTestCase {
    func testForgettingWhileOfflinePicturesLoadCannotRecreateAnArticle() async throws {
        if !FileManager.default.isExecutableFile(atPath: ReaderPage.helperURL.path) {
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            ReaderPage.overrideBundleURL = root.appending(path: ".build/Ichor.app")
        }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (library, _) = try Library.open(folder)
        let profile = Profile(name: "Offline fixture")
        try await library.save(profile, position: 0)
        let context = WebContext(profile: profile, library: library)
        let memory = try await Recall.open(library.folder(for: profile.id))
        let site = try await Loopback()
        defer { site.close() }
        let source = site.url("/illustrated")
        let page = context.makePage(.address(source))
        defer { page.close() }
        page.start()
        try await page.settle()
        XCTAssertEqual(page.title, "Blue cliffs")
        XCTAssertEqual(site.hits("/figure.jpg").count, 1)

        let saving = Task { try await ReaderPage.save(page, to: memory) }
        defer { saving.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !site.waitingForFigure {
            guard ContinuousClock.now < deadline else { throw Message("The saved picture was never requested.") }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await memory.forget(.page(source))
        site.releaseFigure()
        do {
            _ = try await saving.value
            XCTFail("The delayed save survived Forget.")
        } catch is CancellationError {}
        let forgotten = try await memory.storage()
        XCTAssertEqual(forgotten.pages, 0)

        let id = try await ReaderPage.save(page, to: memory)
        let stored = try await memory.pictures(in: id)
        XCTAssertEqual(stored.count, 1)
        let offline = try await ReaderPage.saved(id, in: memory)
        defer { offline.close() }
        XCTAssertEqual(offline.document.title, "Blue cliffs")
        XCTAssertEqual(offline.pictures.first?.width, 80)
        try await memory.forget(.everything)
        let fresh = try await offline.save(to: memory)
        XCTAssertNotEqual(fresh, id)
        let copies = try await memory.snapshots()
        XCTAssertEqual(copies.map(\.id), [fresh])
        XCTAssertEqual(site.hits("/figure.jpg").count, 3)
    }
}
#endif
