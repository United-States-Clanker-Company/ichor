import Foundation
import IchorCore
import Testing

@MainActor private final class RemovalSession: TestSession {
    var unavailable: UUID?
    var attempts: [UUID] = []

    override func removeData(for profile: Profile) async throws {
        attempts.append(profile.id)
        if profile.id == unavailable { throw Message("The website store is still in use.") }
    }
}

@MainActor final class ProfileRemovalTests {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let retained = Profile(name: "Personal")
    private let retired = Profile(name: "Temporary")
    private let files = FileManager.default

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func launch(unavailable: UUID? = nil) throws -> RemovalSession {
        let (library, state) = try Library.open(folder)
        let session = RemovalSession(library: library, session: state,
                                     policy: .init(maximumBytes: 256 << 20, maximumTabs: 2, idleLimit: 600),
                                     makeContext: TestContext.init)
        session.unavailable = unavailable
        session.startSession()
        return session
    }

    private func prepare() async throws -> Library {
        let (library, _) = try Library.open(folder)
        try await library.save(retained, position: 0)
        try await library.save(retired, position: 1)
        return library
    }

    private func waitForCleanup(_ session: RemovalSession) async throws {
        // Use the restoring session's own actor. A different connection can
        // see the marker transaction before its backup has been replaced.
        let library = try #require(session.library)
        try await waitFor { try await library.storesToRemove().isEmpty }
    }

    @Test func failedEngineCleanupRetriesOnRelaunchEvenAfterFolderRemoval() async throws {
        let library = try await prepare()
        let directory = library.folder(for: retired.id)
        let memory = try await Recall.open(directory)
        _ = try await memory.recordVisit(URL(string: "https://removed.example/")!, title: "Do not restore")
        let browser = try launch(unavailable: retired.id)
        await browser.delete(retired)
        #expect(browser.message != nil && browser.attempts == [retired.id])
        #expect(!files.fileExists(atPath: directory.path))
        #expect(try await library.storesToRemove() == [retired.id])

        let restored = try launch()
        try await waitForCleanup(restored)
        #expect(restored.profiles == [retained] && restored.attempts == [retired.id])
        #expect(restored.message == nil)
        let backup = folder.appending(path: "Library.backup.sqlite")
        #expect(try Data(contentsOf: backup).range(of: Data(retired.id.uuidString.utf8)) == nil)
    }

    @Test func anInterruptedDeletionIsReplayedWithoutTouchingAnActiveProfile() async throws {
        let library = try await prepare()
        // One stale marker names a still-active profile, another has lost its owner.
        try await library.delete(profile: retained.id)
        try await library.save(retained, position: 0)
        try await library.delete(profile: retired.id)
        let active = library.folder(for: retained.id)
        let stale = library.folder(for: retired.id)
        for url in [active, stale] {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url.appending(path: "Cookies.json"))
        }
        let restored = try launch()
        try await waitForCleanup(restored)
        #expect(restored.attempts == [retired.id])
        #expect(!files.fileExists(atPath: stale.path))
        try await library.finishedRemoving(store: retained.id)
        #expect(try Data(contentsOf: active.appending(path: "Cookies.json")) == Data("fixture".utf8))
    }

    @Test func retryingAnUnavailableStoreFirstReplacesAPreDeletionBackup() async throws {
        let library = try await prepare()
        try await library.backUp()
        let backup = folder.appending(path: "Library.backup.sqlite")
        let original = try Data(contentsOf: backup)
        try #require(original.range(of: Data(retired.name.utf8)) != nil)
        try await library.delete(profile: retired.id)
        // Simulate termination between the SQLite commit and backup replacement.
        try original.write(to: backup, options: .atomic)
        let orphan = library.folder(for: retired.id)
        try files.createDirectory(at: orphan, withIntermediateDirectories: true)
        let restored = try launch(unavailable: retired.id)
        try await waitFor { restored.message != nil }
        #expect(try await library.storesToRemove() == [retired.id])
        #expect(!files.fileExists(atPath: orphan.path))
        #expect(try Data(contentsOf: backup).range(of: Data(retired.name.utf8)) == nil)
    }

    @Test func deletingAProfileVoidsAnOutstandingOfflineCapture() async throws {
        let library = try await prepare()
        let browser = try launch()
        let context = browser.context(for: retired)
        let stored = await browser.memory(of: context)
        let memory = try #require(stored)
        let source = URL(string: "https://removed.example/story")!
        let capture = Pause()
        let operation = Task {
            try await memory.saveSnapshot(from: source, pinned: true) {
                await capture.wait()
                return (PageDocument(title: "Delayed", source: source.absoluteString, captured: 0, omitted: [], blocks: [
                    .init(id: "p1", kind: .paragraph, spans: [.init(t: "Delayed capture.")]),
                ]), [:])
            }
        }
        try await waitFor { capture.waiting }
        await browser.delete(retired)
        capture.resume()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(!files.fileExists(atPath: library.folder(for: retired.id).path))
        #expect(try await library.storesToRemove().isEmpty)
    }

    @Test func anUnavailableFolderKeepsItsMarkerUntilBothRemovalsSucceed() async throws {
        let library = try await prepare()
        let directory = library.folder(for: retired.id)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let parent = directory.deletingLastPathComponent().path
        do {
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent) }
            let interrupted = try launch()
            await interrupted.delete(retired)
            #expect(interrupted.message != nil)
            #expect(interrupted.attempts == [retired.id])
            #expect(files.fileExists(atPath: directory.path))
            #expect(try await library.storesToRemove() == [retired.id])
        }
        let restored = try launch()
        try await waitForCleanup(restored)
        #expect(restored.attempts == [retired.id])
        #expect(!files.fileExists(atPath: directory.path))
    }
}
