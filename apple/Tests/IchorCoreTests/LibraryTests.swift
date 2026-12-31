import Foundation
import IchorCore
import SQLite3
import Testing

/// The schema and encoded rows come from a synthetic profile written by the Mac browser at c75d08d.
/// A round trip through today's encoder alone would allow an incompatible format change to pass.
private func installMacFixture(at folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(folder.appending(path: "Library.sqlite").path, &db) == SQLITE_OK)
    let sql = #"""
    PRAGMA user_version = 1;
    CREATE TABLE profiles(id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL);
    CREATE TABLE workspaces(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, profile TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
        position INTEGER NOT NULL, groups TEXT NOT NULL, layout TEXT);
    CREATE TABLE tabs(
        id TEXT PRIMARY KEY, workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        position INTEGER NOT NULL, title TEXT NOT NULL, history TEXT NOT NULL, cursor INTEGER NOT NULL,
        pinned INTEGER NOT NULL, tab_group TEXT, zoom INTEGER NOT NULL, kept_awake INTEGER NOT NULL,
        last_active REAL NOT NULL, state BLOB);
    CREATE INDEX tabs_by_workspace ON tabs(workspace, position);
    CREATE TABLE closed_tabs(id TEXT PRIMARY KEY, closed REAL NOT NULL, workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        title TEXT NOT NULL, history TEXT NOT NULL, cursor INTEGER NOT NULL, zoom INTEGER NOT NULL, last_active REAL NOT NULL, state BLOB);
    CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    CREATE TABLE downloads(id TEXT PRIMARY KEY, profile TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE, started REAL NOT NULL, record TEXT NOT NULL);
    CREATE TABLE decisions(profile TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE, origin TEXT NOT NULL,
        permission TEXT NOT NULL, answer TEXT NOT NULL, PRIMARY KEY(profile, origin, permission));
    CREATE TABLE activity(id TEXT PRIMARY KEY, run TEXT NOT NULL, at REAL NOT NULL, kind TEXT NOT NULL, target TEXT NOT NULL, outcome TEXT NOT NULL);
    CREATE INDEX activity_by_time ON activity(at);
    INSERT INTO profiles VALUES('A0000000-0000-4000-8000-000000000001','Personal',0);
    INSERT INTO workspaces VALUES('D0000000-0000-4000-8000-000000000004','Home','A0000000-0000-4000-8000-000000000001',0,
        '[{"collapsed":true,"id":"B0000000-0000-4000-8000-000000000002","name":"Reading"}]',
        '{"focus":"C0000000-0000-4000-8000-000000000003","root":{"tab":{"_0":"C0000000-0000-4000-8000-000000000003"}}}');
    INSERT INTO tabs VALUES('C0000000-0000-4000-8000-000000000003','D0000000-0000-4000-8000-000000000004',0,'Old article',
        '[null,"https:\/\/archive.example\/database"]',1,0,'B0000000-0000-4000-8000-000000000002',120,1,1773230400.0,
        CAST('{"back":[],"current":{"url":"https://archive.example/database","title":"Old article","scrollY":343.25},"forward":[]}' AS BLOB));
    INSERT INTO settings VALUES('workspace','D0000000-0000-4000-8000-000000000004');
    INSERT INTO settings VALUES('settings',
        '{"askWhereToSave":false,"reopensTabs":true,"searchEngine":"brave","shortcuts":{"pane.right":{"custom":{"_0":{"key":"r","modifiers":3}}}},"sidebarCollapsed":false,"sidebarWidth":253.5,"suspendsIdleTabs":true}');
    INSERT INTO downloads VALUES('E0000000-0000-4000-8000-000000000005','A0000000-0000-4000-8000-000000000001',1773230400.0,
        '{"expected":31,"file":"file:\/\/\/tmp\/synthetic.html","hasFile":true,"id":"E0000000-0000-4000-8000-000000000005","profile":"A0000000-0000-4000-8000-000000000001","received":31,"source":"https:\/\/archive.example\/database","started":794923200,"state":"finished"}');
    INSERT INTO decisions VALUES('A0000000-0000-4000-8000-000000000001','https://archive.example','camera','deny');
    """#
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func macLibraryPreservesIdentitySettingsAndOpaquePageState() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try installMacFixture(at: folder)
    let (library, session) = try Library.open(folder)
    #expect(session.recovery == nil)
    let profile = try #require(session.profiles.first)
    let space = try #require(session.workspaces.first)
    let tab = try #require(session.tabs.first)
    #expect(profile.name == "Personal")
    #expect(space.id == session.current && space.profile == profile.id)
    #expect(tab.workspace == space.id && tab.id == space.layout?.focus)
    #expect(tab.group == space.groups.first?.id && space.groups.first?.collapsed == true)
    #expect(tab.history == [nil, URL(string: "https://archive.example/database")])
    #expect(tab.cursor == 1 && tab.zoom == 120 && tab.keptAwake)
    #expect(session.settings.searchEngine == .brave && session.settings.sidebarWidth == 253.5)
    #expect(session.settings.shortcuts["pane.right"] == .custom(Shortcut("r", [.control, .option])))
    #expect(session.downloads.first?.state == .finished && session.downloads.first?.received == 31)
    #expect(session.decisions == [.init(profile: profile.id, origin: "https://archive.example", permission: .camera, answer: .deny)])
    let state = try await library.state(of: tab.id)
    #expect(state == Data(#"{"back":[],"current":{"url":"https://archive.example/database","title":"Old article","scrollY":343.25},"forward":[]}"#.utf8))

    var close = Library.Changes()
    close.closedTabs = [tab.id]
    try await library.apply(close)
    var reopen = Library.Changes()
    reopen.tabs = [(tab, 0, .unchanged)]
    reopen.reopenedTabs = [tab.id]
    try await library.apply(reopen)
    try await library.backUp()
    let (restored, saved) = try Library.open(folder)
    #expect(saved.tabs == [tab])
    #expect(try await restored.state(of: tab.id) == state)
}

@MainActor @Test func interruptedCopyDeletionCannotReturnFromAnOlderMacBackup() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try installMacFixture(at: folder)
    let saved: Library.Session
    let marker: Data
    let opaque: Data?
    let mixedID = UUID()
    do {
        let (library, session) = try Library.open(folder)
        saved = session
        let original = try #require(saved.tabs.first)
        opaque = try await library.state(of: original.id)
        let profile = try #require(session.profiles.first)
        let memory = try await Recall.open(library.folder(for: profile.id))
        let document = PageDocument(title: "Saved document", source: "https://magazine.example/story", captured: 0,
                                    omitted: [], blocks: [.init(id: "p", kind: .paragraph, spans: [.init(t: "Past edition")])])
        let id = try await memory.saveSnapshot(document)
        let route = try #require(URL(string: "ichor://saved/\(id.value)"))
        marker = Data(String(id.value).utf8)
        var changes = Library.Changes()
        for (index, key) in [UUID(), UUID(), mixedID].enumerated() {
            var record = original
            record.id = key
            record.history = key == mixedID ? [nil, route, original.url, route] : [nil, route]
            record.cursor = key == mixedID ? 2 : 1
            changes.tabs.append((record, index + 1, .replaced(key == mixedID ? opaque : nil)))
        }
        changes.closedTabs = [changes.tabs[1].record.id]
        try await library.apply(changes)
        try await library.backUp()
        // Simulate interruption between committing Memory.sqlite and cleaning the tab database.
        try await memory.deleteSnapshot(id)
    }
    let backup = folder.appending(path: "Library.backup.sqlite")
    try #require(try Data(contentsOf: backup).range(of: marker) != nil)
    let main = folder.appending(path: "Library.sqlite")
    for attempt in 0..<3 {
        if attempt != 1 { try Data("simulated damage".utf8).write(to: main) }
        let (library, repaired) = try Library.open(folder)
        if attempt != 1 {
            guard case .restoredBackup? = repaired.recovery else { Issue.record("Expected backup recovery"); return }
        }
        #expect(repaired.closed.isEmpty && repaired.tabs.count == 2)
        #expect(repaired.tabs.first == saved.tabs.first)
        let mixed = try #require(repaired.tabs.first { $0.id == mixedID })
        #expect(mixed.history == saved.tabs.first?.history && mixed.cursor == 1)
        #expect(try await library.state(of: mixed.id) == opaque)
        #expect(repaired.settings == saved.settings && repaired.workspaces == saved.workspaces)
        #expect(repaired.decisions == saved.decisions && repaired.downloads == saved.downloads)
        for file in [main, backup] {
            #expect(try Data(contentsOf: file).range(of: marker) == nil)
        }
    }
}

@Test func deletingHistoryCannotConsumeAnotherProfilesClosedTabsOrDownloads() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (library, _) = try Library.open(folder)
    let profiles = [Profile(name: "Home"), Profile(name: "Lab")]
    let source = try #require(URL(string: "https://same.example/story"))
    var changes = Library.Changes()
    var files: [DownloadRecord] = []
    for (index, profile) in profiles.enumerated() {
        try await library.save(profile, position: index)
        let space = WorkspaceRecord(id: UUID(), name: "Reading", profile: profile.id, groups: [])
        let tab = TabRecord(id: UUID(), workspace: space.id, title: "Story", history: [source], cursor: 0, lastActive: .now)
        changes.workspaces.append((space, 0))
        changes.tabs.append((tab, 0, .replaced(Data(source.absoluteString.utf8))))
        changes.closedTabs.append(tab.id)
        let record = DownloadRecord(profile: profile.id, source: source, file: folder.appending(path: "\(index).pdf"), state: .finished)
        files.append(record)
        try await library.save(record)
    }
    try await library.apply(changes)
    let removed = try await library.forget(.page(source), closedTabs: changes.closedTabs, downloads: files.map(\.id), profile: profiles[0].id, sessionURLs: { TestPage.sessionURLs($0) })
    let saved = try Library.open(folder).1
    #expect(removed == [changes.closedTabs[0]])
    #expect(saved.closed.map(\.id) == [changes.closedTabs[1]])
    #expect(saved.downloads == [files[1]])
}

@Test func futureMacLibraryIsRejectedWithoutChangingTheFile() throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try installMacFixture(at: folder)
    let file = folder.appending(path: "Library.sqlite")
    var db: OpaquePointer?
    try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
    let code = sqlite3_exec(db, "PRAGMA user_version = 1000", nil, nil, nil)
    sqlite3_close(db)
    try #require(code == SQLITE_OK)
    let before = try Data(contentsOf: file)
    #expect(throws: NewerSchema.self) { try Library.open(folder) }
    #expect(try Data(contentsOf: file) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Library.sqlite"])
}

@Test func interruptedTransferCleanupIsLimitedToTheOwningProfile() throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    let (library, _) = try Library.open(root)
    let profile = Profile(name: "Owner"), other = Profile(name: "Second")
    let owner = library.folder(for: profile.id)
    let partial = owner.appending(path: "IncomingDownloads/\(UUID().uuidString)/payload")
    let saved = owner.appending(path: "Downloads/completed.txt")
    let unrelated = root.appending(path: "\(UUID().uuidString)/payload")
    let sibling = library.folder(for: other.id).appending(path: "IncomingDownloads/\(UUID().uuidString)/payload")
    let contents = Data("owned bytes".utf8)
    for url in [partial, saved, unrelated, sibling] {
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
    }
    #expect(DownloadStaging(in: nil) == nil)
    DownloadStaging(in: nil)?.discardInterrupted()
    #expect(try Data(contentsOf: partial) == contents)
    let inbox = try #require(DownloadStaging(in: owner))
    inbox.discardInterrupted()
    inbox.discardInterrupted()
    #expect(!files.fileExists(atPath: partial.path))
    let staging = owner.appending(component: "IncomingDownloads")
    try files.createSymbolicLink(at: staging, withDestinationURL: unrelated.deletingLastPathComponent())
    inbox.discardInterrupted()
    #expect(!files.fileExists(atPath: staging.path))
    for url in [saved, unrelated, sibling] { #expect(try Data(contentsOf: url) == contents) }
}
