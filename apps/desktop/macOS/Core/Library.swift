import Foundation

struct Profile: Identifiable, Hashable, Codable, Sendable {
    var id = UUID()
    var name: String
}

struct TabGroup: Identifiable, Hashable, Codable, Sendable {
    var id = UUID()
    var name: String
    var collapsed = false
}

struct WorkspaceRecord: Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var profile: UUID
    var groups: [TabGroup]
    var layout: Layout?
}

/// Everything about a tab that stays in memory while it is archived.
struct TabRecord: Identifiable, Equatable, Sendable {
    var id: UUID
    var workspace: UUID
    var title: String
    var history: [URL?]
    var cursor: Int
    var pinned = false
    var group: UUID?
    var zoom = 100
    var keptAwake = false
    var lastActive: Date

    var url: URL? { history.indices.contains(cursor) ? history[cursor] : nil }
}

struct ClosedTab: Identifiable, Sendable {
    var tab: TabRecord
    var closed: Date
    var id: UUID { tab.id }
}

struct DownloadRecord: Identifiable, Equatable, Codable, Sendable {
    enum State: String, Codable, Sendable { case running, finished, cancelled, failed, interrupted }
    var id = UUID()
    var profile: UUID
    var source: URL?
    var file: URL
    var state: State
    var received: Int64 = 0
    var expected: Int64 = 0
    var problem: String?
    var resume: Data?
    var started = Date()
    /// Until the server answers, `file` is only a guess and may be another download's file.
    var hasFile: Bool?
}

struct ActivityRecord: Identifiable, Equatable, Sendable {
    var id = UUID()
    var run: UUID
    var at: Date
    var kind: String
    var target: String
    var outcome: String
}

enum SiteAnswer: String, Codable, Sendable { case allow, deny }

enum SitePermission: String, CaseIterable, Codable, Sendable {
    case camera, microphone, location, popups

    var title: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .location: "Location"
        case .popups: "Automatic pop-ups"
        }
    }
}

struct SiteDecision: Equatable, Hashable, Sendable {
    var profile: UUID
    var origin: String
    var permission: SitePermission
    var answer: SiteAnswer
}

/// The only writer to `Library.sqlite`. The main actor hands it values and never waits on disk.
actor Library {
    struct Session: Sendable {
        var profiles: [Profile]
        var workspaces: [WorkspaceRecord]
        var tabs: [TabRecord]
        var current: UUID?
        var settings: Settings
        var closed: [ClosedTab]
        var downloads: [DownloadRecord]
        var decisions: [SiteDecision]
        var recovery: Database.Recovery?
    }

    enum SavedState: Sendable {
        case unchanged, replaced(Data?)
    }

    struct Changes: Sendable {
        var workspaces: [(record: WorkspaceRecord, position: Int)] = []
        var removedWorkspaces: [UUID] = []
        var tabs: [(record: TabRecord, position: Int, state: SavedState)] = []
        /// Closed tabs stay reopenable. Reopened tabs must also appear in `tabs`.
        var closedTabs: [UUID] = []
        var reopenedTabs: [UUID] = []
        var removedTabs: [UUID] = []
        var current: UUID?
        var isEmpty: Bool {
            workspaces.isEmpty && removedWorkspaces.isEmpty && tabs.isEmpty && closedTabs.isEmpty && reopenedTabs.isEmpty
                && removedTabs.isEmpty && current == nil
        }
    }

    static let migrations = ["""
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
        """]
    static let closedLimit = 100

    nonisolated let folder: URL
    private let database: Database

    static var defaultFolder: URL {
        if let path = ProcessInfo.processInfo.environment["ICHOR_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appending(path: "Ichor", directoryHint: .isDirectory)
    }

    nonisolated func folder(for profile: UUID) -> URL {
        folder.appending(path: "Profiles/\(profile.uuidString)", directoryHint: .isDirectory)
    }

    /// Opens the library and reads the last session in one step, before the first window appears.
    static func open(_ folder: URL) throws -> (Library, Session) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let (database, recovery) = try Database.recovering(folder.appending(path: "Library.sqlite"),
                                                           backup: folder.appending(path: "Library.backup.sqlite"),
                                                           migrations: migrations)
        var session = try read(database)
        session.recovery = recovery
        return (Library(folder: folder, database: database), session)
    }

    private init(folder: URL, database: sending Database) {
        self.folder = folder
        self.database = database
    }

    private static func json<T: Encodable>(_ value: T) throws -> SQLValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return .text(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(text.utf8))
    }

    // A row that cannot be understood is skipped rather than losing the rest of the session.
    private static func read(_ database: Database) throws -> Session {
        let tabColumns = "id, workspace, title, history, cursor, pinned, tab_group, zoom, kept_awake, last_active"
        let tabs = try database.query("SELECT \(tabColumns) FROM tabs ORDER BY workspace, position") { row -> TabRecord? in
            guard let id = try? row.id(0), let workspace = try? row.id(1),
                  let history = decode([URL?].self, row.text(3)), history.indices.contains(row.int(4)) else { return nil }
            return TabRecord(id: id, workspace: workspace, title: row.text(2), history: history, cursor: row.int(4),
                             pinned: row.bool(5), group: UUID(uuidString: row.text(6)), zoom: min(300, max(50, row.int(7))),
                             keptAwake: row.bool(8), lastActive: row.date(9))
        }.compactMap { $0 }
        let closed = try database.query("SELECT id, closed, workspace, title, history, cursor, zoom, last_active FROM closed_tabs ORDER BY closed DESC") { row -> ClosedTab? in
            guard let id = try? row.id(0), let workspace = try? row.id(2), let history = decode([URL?].self, row.text(4)),
                  history.indices.contains(row.int(5)) else { return nil }
            return ClosedTab(tab: TabRecord(id: id, workspace: workspace, title: row.text(3), history: history,
                                                                 cursor: row.int(5), zoom: row.int(6), lastActive: row.date(7)), closed: row.date(1))
        }.compactMap { $0 }
        let workspaces = try database.query("SELECT id, name, profile, groups, layout FROM workspaces ORDER BY position") { row -> WorkspaceRecord? in
            guard let id = try? row.id(0), let profile = try? row.id(2) else { return nil }
            return WorkspaceRecord(id: id, name: row.text(1), profile: profile,
                                   groups: decode([TabGroup].self, row.text(3)) ?? [], layout: decode(Layout.self, row.text(4)))
        }.compactMap { $0 }
        // Anything still marked running belonged to a process that is gone.
        let downloads = try database.query("SELECT record FROM downloads ORDER BY started DESC") { decode(DownloadRecord.self, $0.text(0)) }
            .compactMap { $0 }.map { saved in
                var record = saved
                if record.state == .running { record.state = .interrupted }
                return record
            }
        let value = { (key: String) in
            try database.query("SELECT value FROM settings WHERE key = ?", [.text(key)]) { $0.text(0) }.first
        }
        return Session(
            profiles: try database.query("SELECT id, name FROM profiles ORDER BY position") { row in (try? row.id(0)).map { Profile(id: $0, name: row.text(1)) } }.compactMap { $0 },
            workspaces: workspaces, tabs: tabs, current: try value("workspace").flatMap(UUID.init(uuidString:)),
            settings: try value("settings").flatMap { decode(Settings.self, $0) } ?? Settings(), closed: closed, downloads: downloads,
            decisions: try database.query("SELECT profile, origin, permission, answer FROM decisions") { row -> SiteDecision? in
                guard let profile = try? row.id(0), let permission = SitePermission(rawValue: row.text(2)), let answer = SiteAnswer(rawValue: row.text(3)) else { return nil }
                return SiteDecision(profile: profile, origin: row.text(1), permission: permission, answer: answer)
            }.compactMap { $0 })
    }

    private func set(_ key: String, _ value: SQLValue) throws {
        try database.run("INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), value])
    }

    func save(_ settings: Settings) throws { try set("settings", try Self.json(settings)) }

    func save(_ profile: Profile, position: Int) throws {
        try database.run("INSERT INTO profiles(id, name, position) VALUES(?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, position = excluded.position",
                         [.id(profile.id), .text(profile.name), .int(position)])
    }

    /// Removes the profile, its workspaces and its folder, and notes that its WebKit store must go too.
    func delete(profile: UUID) throws {
        try database.transaction {
            try database.run("DELETE FROM profiles WHERE id = ?", [.id(profile)])
            try set("removing " + profile.uuidString, .text(""))
        }
        try? FileManager.default.removeItem(at: folder(for: profile))
        try forgetDeleted()
    }

    func storesToRemove() throws -> [UUID] {
        try database.query("SELECT key FROM settings WHERE key LIKE 'removing %'") { UUID(uuidString: String($0.text(0).dropFirst(9))) }.compactMap { $0 }
    }

    func finishedRemoving(store: UUID) throws { try database.run("DELETE FROM settings WHERE key = ?", [.text("removing " + store.uuidString)]) }

    /// One user action is one transaction, so a crash never leaves a tab in two workspaces.
    func apply(_ changes: Changes) throws {
        guard !changes.isEmpty else { return }
        try database.transaction {
            for (record, position) in changes.workspaces {
                try database.run("""
                    INSERT INTO workspaces(id, name, profile, position, groups, layout) VALUES(?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, profile = excluded.profile, position = excluded.position,
                        groups = excluded.groups, layout = excluded.layout
                    """, [.id(record.id), .text(record.name), .id(record.profile), .int(position), try Self.json(record.groups),
                          try record.layout.map(Self.json) ?? .null])
            }
            for (tab, position, state) in changes.tabs {
                try database.run("""
                    INSERT INTO tabs(id, workspace, position, title, history, cursor, pinned, tab_group, zoom, kept_awake, last_active)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET workspace = excluded.workspace, position = excluded.position, title = excluded.title,
                        history = excluded.history, cursor = excluded.cursor, pinned = excluded.pinned, tab_group = excluded.tab_group,
                        zoom = excluded.zoom, kept_awake = excluded.kept_awake, last_active = excluded.last_active
                    """, [.id(tab.id), .id(tab.workspace), .int(position), .text(tab.title), try Self.json(tab.history), .int(tab.cursor),
                          .bool(tab.pinned), .optional(tab.group, SQLValue.id), .int(tab.zoom), .bool(tab.keptAwake), .date(tab.lastActive)])
                if case .replaced(let data) = state {
                    try database.run("UPDATE tabs SET state = ? WHERE id = ?", [.optional(data, SQLValue.blob), .id(tab.id)])
                }
            }
            for id in changes.reopenedTabs {
                try database.run("UPDATE tabs SET state = (SELECT state FROM closed_tabs WHERE id = tabs.id) WHERE id = ? AND state IS NULL", [.id(id)])
                try database.run("DELETE FROM closed_tabs WHERE id = ?", [.id(id)])
            }
            for id in changes.closedTabs {
                try database.run("""
                    INSERT OR REPLACE INTO closed_tabs(id, closed, workspace, title, history, cursor, zoom, last_active, state)
                    SELECT id, ?, workspace, title, history, cursor, zoom, last_active, state FROM tabs WHERE id = ?
                    """, [.date(.now), .id(id)])
                try database.run("DELETE FROM tabs WHERE id = ?", [.id(id)])
            }
            if !changes.closedTabs.isEmpty {
                try database.run("DELETE FROM closed_tabs WHERE id NOT IN (SELECT id FROM closed_tabs ORDER BY closed DESC LIMIT ?)", [.int(Self.closedLimit)])
            }
            for id in changes.removedTabs { try database.run("DELETE FROM tabs WHERE id = ?", [.id(id)]) }
            for id in changes.removedWorkspaces { try database.run("DELETE FROM workspaces WHERE id = ?", [.id(id)]) }
            if let current = changes.current { try set("workspace", .id(current)) }
        }
    }

    func state(of tab: UUID) throws -> Data? {
        try database.query("SELECT state FROM tabs WHERE id = ?", [.id(tab)]) { row in row.optional(0) { row.data($0) } }.first ?? nil
    }

    /// Deletes the given rows, and anything else in the profile whose addresses or saved page state mention `needles`.
    /// Returns every closed tab removed.
    func forget(_ needles: [String], closedTabs: [UUID], downloads: [UUID], profile: UUID) throws -> [UUID] {
        let removed = try database.transaction { () -> [UUID] in
            var gone = Set(closedTabs)
            for needle in needles {
                let mention = "(instr(history, ?1) > 0 OR instr(replace(history, '\\/', '/'), ?1) > 0 OR instr(state, CAST(?1 AS BLOB)) > 0) AND workspace IN (SELECT id FROM workspaces WHERE profile = ?2)"
                gone.formUnion(try database.query("SELECT id FROM closed_tabs WHERE \(mention)", [.text(needle), .id(profile)]) { try $0.id(0) })
                try database.run("UPDATE tabs SET state = NULL WHERE instr(state, CAST(?1 AS BLOB)) > 0 AND workspace IN (SELECT id FROM workspaces WHERE profile = ?2)", [.text(needle), .id(profile)])
            }
            for id in gone { try database.run("DELETE FROM closed_tabs WHERE id = ?", [.id(id)]) }
            for id in downloads { try database.run("DELETE FROM downloads WHERE id = ?", [.id(id)]) }
            return Array(gone)
        }
        try forgetDeleted()
        return removed
    }

    func save(_ download: DownloadRecord) throws {
        try database.run("INSERT INTO downloads(id, profile, started, record) VALUES(?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET record = excluded.record",
                         [.id(download.id), .id(download.profile), .date(download.started), try Self.json(download)])
    }

    func remove(downloads: [UUID]) throws {
        try database.transaction { for id in downloads { try database.run("DELETE FROM downloads WHERE id = ?", [.id(id)]) } }
        try forgetDeleted()
    }

    func save(_ decision: SiteDecision) throws {
        try database.run("INSERT INTO decisions(profile, origin, permission, answer) VALUES(?, ?, ?, ?) ON CONFLICT DO UPDATE SET answer = excluded.answer",
                         [.id(decision.profile), .text(decision.origin), .text(decision.permission.rawValue), .text(decision.answer.rawValue)])
    }

    func remove(_ decision: SiteDecision) throws {
        try database.run("DELETE FROM decisions WHERE profile = ? AND origin = ? AND permission = ?",
                         [.id(decision.profile), .text(decision.origin), .text(decision.permission.rawValue)])
    }

    func record(_ activity: ActivityRecord) throws {
        try database.run("INSERT INTO activity(id, run, at, kind, target, outcome) VALUES(?, ?, ?, ?, ?, ?)",
                         [.id(activity.id), .id(activity.run), .date(activity.at), .text(activity.kind), .text(activity.target), .text(activity.outcome)])
    }

    func activity(limit: Int = 500) throws -> [ActivityRecord] {
        try database.query("SELECT id, run, at, kind, target, outcome FROM activity ORDER BY at DESC LIMIT ?", [.int(limit)]) {
            ActivityRecord(id: try $0.id(0), run: try $0.id(1), at: $0.date(2), kind: $0.text(3), target: $0.text(4), outcome: $0.text(5))
        }
    }

    func clearActivity() throws {
        try database.run("DELETE FROM activity")
        try forgetDeleted()
    }

    /// The backup and set-aside damaged files would otherwise bring deleted rows back.
    private func forgetDeleted() throws {
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.hasPrefix("Library.damaged-") {
            try? FileManager.default.removeItem(at: file)
        }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try backUp()
    }

    func backUp() throws { try database.backUp(to: folder.appending(path: "Library.backup.sqlite")) }
}
