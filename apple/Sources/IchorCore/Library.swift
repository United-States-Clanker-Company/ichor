import Foundation

public struct Profile: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

public struct TabGroup: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var collapsed: Bool

    public init(id: UUID = UUID(), name: String, collapsed: Bool = false) {
        self.id = id
        self.name = name
        self.collapsed = collapsed
    }
}

public struct WorkspaceRecord: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var profile: UUID
    public var groups: [TabGroup]
    public var layout: Layout?

    public init(id: UUID, name: String, profile: UUID, groups: [TabGroup], layout: Layout? = nil) {
        self.id = id
        self.name = name
        self.profile = profile
        self.groups = groups
        self.layout = layout
    }
}

/// Everything about a tab that stays in memory while it is archived.
public struct TabRecord: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var workspace: UUID
    public var title: String
    public var history: [URL?]
    public var cursor: Int
    public var pinned: Bool
    public var group: UUID?
    public var zoom: Int
    public var keptAwake: Bool
    public var lastActive: Date
    public var isPassage: Bool

    public var url: URL? { history.indices.contains(cursor) ? history[cursor] : nil }

    public init(id: UUID, workspace: UUID, title: String, history: [URL?], cursor: Int, pinned: Bool = false, group: UUID? = nil,
                zoom: Int = 100, keptAwake: Bool = false, lastActive: Date, isPassage: Bool = false) {
        self.id = id
        self.workspace = workspace
        self.title = title
        self.history = history
        self.cursor = cursor
        self.pinned = pinned
        self.group = group
        self.zoom = zoom
        self.keptAwake = keptAwake
        self.lastActive = lastActive
        self.isPassage = isPassage
    }
}

public struct ClosedTab: Identifiable, Sendable {
    public var tab: TabRecord
    public var closed: Date
    public var id: UUID { tab.id }

    public init(tab: TabRecord, closed: Date) {
        self.tab = tab
        self.closed = closed
    }
}

public struct DownloadRecord: Identifiable, Equatable, Codable, Sendable {
    public enum State: String, Codable, Sendable { case running, finished, cancelled, failed, interrupted }
    public var id: UUID
    public var profile: UUID
    public var source: URL?
    public var file: URL
    public var state: State
    public var received: Int64
    public var expected: Int64
    public var problem: String?
    public var resume: Data?
    public var started: Date
    /// Until the server answers, `file` is only a guess and may be another download's file.
    public var hasFile: Bool?

    public init(id: UUID = UUID(), profile: UUID, source: URL? = nil, file: URL, state: State, received: Int64 = 0, expected: Int64 = 0,
                problem: String? = nil, resume: Data? = nil, started: Date = Date(), hasFile: Bool? = nil) {
        self.id = id
        self.profile = profile
        self.source = source
        self.file = file
        self.state = state
        self.received = received
        self.expected = expected
        self.problem = problem
        self.resume = resume
        self.started = started
        self.hasFile = hasFile
    }
}

public struct ActivityRecord: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var run: UUID
    public var at: Date
    public var kind: String
    public var target: String
    public var outcome: String

    public init(id: UUID = UUID(), run: UUID, at: Date, kind: String, target: String, outcome: String) {
        self.id = id
        self.run = run
        self.at = at
        self.kind = kind
        self.target = target
        self.outcome = outcome
    }
}

public enum SiteAnswer: String, Codable, Sendable { case allow, deny }

public enum SitePermission: String, CaseIterable, Codable, Sendable {
    case camera, microphone, location, popups

    public var title: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .location: "Location"
        case .popups: "Automatic pop-ups"
        }
    }
}

public struct SiteDecision: Equatable, Hashable, Sendable {
    public var profile: UUID
    public var origin: String
    public var permission: SitePermission
    public var answer: SiteAnswer

    public init(profile: UUID, origin: String, permission: SitePermission, answer: SiteAnswer) {
        self.profile = profile
        self.origin = origin
        self.permission = permission
        self.answer = answer
    }
}

/// The only writer to `Library.sqlite`. The main actor hands it values and never waits on disk.
public actor Library {
    public struct Session: Sendable {
        public var profiles: [Profile]
        public var workspaces: [WorkspaceRecord]
        public var tabs: [TabRecord]
        public var current: UUID?
        public var settings: Settings
        public var closed: [ClosedTab]
        public var downloads: [DownloadRecord]
        public var decisions: [SiteDecision]
        public var recovery: DatabaseRecovery?
        var exclusions: [UUID: Set<String>] = [:]
        var archiveChecks: [UUID: Set<String>] = [:]
        var pendingRemovals: [UUID] = []
    }

    public enum SavedState: Sendable {
        case unchanged, replaced(Data?)
    }

    public struct Changes: Sendable {
        public var workspaces: [(record: WorkspaceRecord, position: Int)] = []
        public var removedWorkspaces: [UUID] = []
        public var tabs: [(record: TabRecord, position: Int, state: SavedState)] = []
        /// Closed tabs stay reopenable. Reopened tabs must also appear in `tabs`.
        public var closedTabs: [UUID] = []
        public var reopenedTabs: [UUID] = []
        public var removedTabs: [UUID] = []
        public var current: UUID?

        public init() {}

        public var isEmpty: Bool {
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
    public static let closedLimit = 100

    public nonisolated let folder: URL
    private let database: Database

    public static var defaultFolder: URL {
        if let path = ProcessInfo.processInfo.environment["ICHOR_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appending(path: "Ichor", directoryHint: .isDirectory)
    }

    public nonisolated func folder(for profile: UUID) -> URL {
        Self.profileFolder(profile, in: folder)
    }

    private static func profileFolder(_ profile: UUID, in folder: URL) -> URL {
        folder.appending(path: "Profiles/\(profile.uuidString)", directoryHint: .isDirectory)
    }

    /// Opens the library and reads the last session in one step, before the first window appears.
    public static func open(_ folder: URL) throws -> (Library, Session) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let (database, recovery) = try Database.recovering(folder.appending(path: "Library.sqlite"),
                                                           backup: folder.appending(path: "Library.backup.sqlite"),
                                                           migrations: migrations)
        var session = try read(database)
        let owners = Dictionary(session.workspaces.map { ($0.id, $0.profile) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary(grouping: session.tabs + session.closed.map(\.tab)) { owners[$0.workspace] }
        var exclusions: [UUID: Set<String>] = [:]
        var repaired = Set<UUID>()
        for profile in session.profiles {
            let directory = profileFolder(profile.id, in: folder)
            let tabs = records[profile.id] ?? []
            let copies = Set(tabs.flatMap { $0.history.compactMap { $0?.snapshotID } })
            guard let rules = try? Recall.sessionRules(in: directory, copies: copies) else { continue }
            guard !rules.missing.isEmpty || !rules.excluded.isEmpty else { continue }
            if !rules.excluded.isEmpty { exclusions[profile.id] = rules.excluded }
            // The app can stop between the Memory.sqlite and Library.sqlite
            // commits. An older backup can also predate a copy's removal or
            // a site exclusion. Opaque state is checked by the engine on wake.
            let deletion = HistoryDeletion(scope: nil, snapshots: rules.missing, excluded: rules.excluded)
            let files = session.downloads.filter { $0.profile == profile.id && deletion.contains($0) }.map(\.id)
            guard !files.isEmpty || !rules.missing.isEmpty || tabs.contains(where: { tab in
                tab.history.contains { deletion.contains($0, at: tab.lastActive) }
            }) else { continue }
            _ = try scrub(deletion, in: database, profile: profile.id, closedTabs: [], downloads: files)
            repaired.insert(profile.id)
        }
        if !repaired.isEmpty { session = try read(database) }
        session.pendingRemovals = try storesToRemove(in: database)
        // The process can stop after the profile and its marker commit, before
        // the old backup is replaced. A store may still be busy on this launch.
        if !repaired.isEmpty || !session.pendingRemovals.isEmpty {
            try refreshBackup(database, in: folder)
        }
        // Keep an active transfer's identity through a policy repair. Its
        // owner is gone, so on restoration it can only be interrupted.
        for index in session.downloads.indices where session.downloads[index].state == .running {
            session.downloads[index].state = .interrupted
        }
        session.exclusions = exclusions
        session.recovery = recovery
        session.archiveChecks = recovery == nil ? exclusions.filter { repaired.contains($0.key) } : exclusions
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
        // Identify passages before a host chooses a tab to resume, without
        // pulling the archived engine blobs into memory at launch.
        let passages = Set(try database.query("SELECT substr(key, 9) FROM settings WHERE key GLOB 'passage *'") {
            UUID(uuidString: $0.text(0))
        }.compactMap { $0 })
        let tabColumns = "id, workspace, title, history, cursor, pinned, tab_group, zoom, kept_awake, last_active"
        let tabs = try database.query("SELECT \(tabColumns) FROM tabs ORDER BY workspace, position") { row -> TabRecord? in
            guard let id = try? row.id(0), let workspace = try? row.id(1),
                  let history = decode([URL?].self, row.text(3)), history.indices.contains(row.int(4)) else { return nil }
            return TabRecord(id: id, workspace: workspace, title: row.text(2), history: history, cursor: row.int(4),
                             pinned: row.bool(5), group: UUID(uuidString: row.text(6)), zoom: min(300, max(50, row.int(7))),
                             keptAwake: row.bool(8), lastActive: row.date(9), isPassage: passages.contains(id))
        }.compactMap { $0 }
        let closed = try database.query("SELECT id, closed, workspace, title, history, cursor, zoom, last_active FROM closed_tabs ORDER BY closed DESC") { row -> ClosedTab? in
            guard let id = try? row.id(0), let workspace = try? row.id(2), let history = decode([URL?].self, row.text(4)),
                  history.indices.contains(row.int(5)) else { return nil }
            return ClosedTab(tab: TabRecord(id: id, workspace: workspace, title: row.text(3), history: history,
                                            cursor: row.int(5), zoom: row.int(6), lastActive: row.date(7),
                                            isPassage: passages.contains(id)), closed: row.date(1))
        }.compactMap { $0 }
        let workspaces = try database.query("SELECT id, name, profile, groups, layout FROM workspaces ORDER BY position") { row -> WorkspaceRecord? in
            guard let id = try? row.id(0), let profile = try? row.id(2) else { return nil }
            return WorkspaceRecord(id: id, name: row.text(1), profile: profile,
                                   groups: decode([TabGroup].self, row.text(3)) ?? [], layout: decode(Layout.self, row.text(4)))
        }.compactMap { $0 }
        let downloads = try database.query("SELECT record FROM downloads ORDER BY started DESC") { decode(DownloadRecord.self, $0.text(0)) }
            .compactMap { $0 }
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

    // The same marker follows an entry between tabs and recently closed.
    // Run inside the transaction that retires entries, including cascades.
    private static func prunePassages(_ database: Database) throws {
        try database.run("""
            DELETE FROM settings WHERE key GLOB 'passage *'
              AND NOT EXISTS (SELECT 1 FROM tabs WHERE id = substr(settings.key, 9))
              AND NOT EXISTS (SELECT 1 FROM closed_tabs WHERE id = substr(settings.key, 9))
            """)
    }

    public func save(_ settings: Settings) throws { try set("settings", try Self.json(settings)) }

    public func save(_ profile: Profile, position: Int) throws {
        try database.run("INSERT INTO profiles(id, name, position) VALUES(?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, position = excluded.position",
                         [.id(profile.id), .text(profile.name), .int(position)])
    }

    /// Commit the removal before touching external resources. The marker is
    /// durable until both the engine store and the profile folder are gone.
    public func delete(profile: UUID) throws {
        try database.transaction {
            try database.run("DELETE FROM profiles WHERE id = ?", [.id(profile)])
            try Self.prunePassages(database)
            try set("removing " + profile.uuidString, .text(""))
        }
        try forgetDeleted()
        try removeRetiredFolder(profile)
    }

    @discardableResult
    func removeRetiredFolder(_ id: UUID) throws -> Bool {
        guard try storesToRemove().contains(id) else { return false }
        do { try FileManager.default.removeItem(at: folder(for: id)) }
        catch CocoaError.fileNoSuchFile {}
        return true
    }

    private static func storesToRemove(in database: Database) throws -> [UUID] {
        try database.query("""
            SELECT substr(key, 10) FROM settings WHERE key LIKE 'removing %'
            AND NOT EXISTS (SELECT 1 FROM profiles WHERE id = substr(key, 10) COLLATE NOCASE)
            """) { UUID(uuidString: $0.text(0)) }.compactMap { $0 }
    }

    public func storesToRemove() throws -> [UUID] { try Self.storesToRemove(in: database) }

    /// The host has removed the engine store. A crash may have left the folder
    /// untouched, or a pending write may have recreated it during host cleanup.
    public func finishedRemoving(store: UUID) throws {
        guard try removeRetiredFolder(store) else { return }
        try database.run("DELETE FROM settings WHERE key = ? COLLATE NOCASE", [.text("removing " + store.uuidString)])
        try forgetDeleted()
    }

    /// One user action is one transaction, so a crash never leaves a tab in two workspaces.
    public func apply(_ changes: Changes) throws {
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
                let marker = "passage " + tab.id.uuidString
                if tab.isPassage, tab.url != nil { try set(marker, .text("")) }
                else { try database.run("DELETE FROM settings WHERE key = ?", [.text(marker)]) }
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
            if !changes.removedTabs.isEmpty || !changes.removedWorkspaces.isEmpty || !changes.closedTabs.isEmpty {
                try Self.prunePassages(database)
            }
            if let current = changes.current { try set("workspace", .id(current)) }
        }
    }

    public func state(of tab: UUID) throws -> Data? {
        try database.query("SELECT state FROM tabs WHERE id = ?", [.id(tab)]) { row in row.optional(0) { row.data($0) } }.first ?? nil
    }

    /// Scrub stale rows as well as the current window's records. A forgotten
    /// page may remain open, but must not return after the next launch.
    public func forget(_ scope: RecallScope?, closedTabs: [UUID], downloads: [UUID], profile: UUID,
                       snapshots: Set<SnapshotID> = [], sessionURLs: @escaping @Sendable (Data) -> [URL]?,
                       scroll: @escaping @Sendable (Data, URL, UUID) -> Double? = { _, _, _ in nil }) throws -> [UUID] {
        guard scope != nil || !snapshots.isEmpty else { return [] }
        let deletion = HistoryDeletion(scope: scope, snapshots: snapshots)
        let removed = try Self.scrub(deletion, in: database, profile: profile, closedTabs: closedTabs,
                                     downloads: downloads, sessionURLs: sessionURLs, scroll: scroll)
        try forgetDeleted()
        return removed
    }

    /// Recheck unopened back lists after recovery once we know how the chosen
    /// engine decodes them. Keep the damaged file set aside for the user.
    func repairArchives(_ exclusions: [UUID: Set<String>], sessionURLs: @escaping @Sendable (Data) -> [URL]?,
                        scroll: @escaping @Sendable (Data, URL, UUID) -> Double?) throws -> Set<UUID> {
        var gone = Set<UUID>()
        for (profile, sites) in exclusions {
            let policy = HistoryDeletion(scope: nil, excluded: sites)
            gone.formUnion(try Self.scrub(policy, in: database, profile: profile, closedTabs: [], downloads: [],
                                          sessionURLs: sessionURLs, scroll: scroll))
        }
        try Self.refreshBackup(database, in: folder)
        return gone
    }

    private static func scrub(_ deletion: HistoryDeletion, in database: Database, profile: UUID,
                              closedTabs: [UUID], downloads: [UUID], sessionURLs: ((Data) -> [URL]?)? = nil,
                              scroll: (Data, URL, UUID) -> Double? = { _, _, _ in nil }) throws -> [UUID] {
        let owner = "workspace IN (SELECT id FROM workspaces WHERE profile = ?)"
        let inspect = deletion.checksLivePages && sessionURLs != nil
        let state = inspect ? "state" : "NULL"
        let urls = sessionURLs ?? { _ in nil }
        return try database.transaction {
            var gone = Set(closedTabs)
            let extra = try database.query("""
                SELECT id, closed, history, last_active, \(state) FROM closed_tabs WHERE \(owner)
                """, [.id(profile)]) { row -> UUID? in
                let active = row.date(3)
                guard let history = Self.decode([URL?].self, row.text(2)) else {
                    return deletion.scope == nil ? nil : try row.id(0)
                }
                if deletion.contains(nil, at: row.date(1))
                    || history.contains(where: { deletion.contains($0, at: active) })
                    || !row.isNull(4) && deletion.contains(row.data(4), at: active, using: urls) {
                    return try row.id(0)
                }
                return nil
            }
            gone.formUnion(extra.compactMap { $0 })
            var deleted: [UUID] = []
            for id in gone {
                if try database.run("DELETE FROM closed_tabs WHERE id = ? AND \(owner)", [.id(id), .id(profile)]) > 0 {
                    deleted.append(id)
                }
            }

            let open = try database.query("""
                SELECT id, history, cursor, last_active, \(state) FROM tabs WHERE \(owner)
                """, [.id(profile)]) { row -> (id: UUID, history: [URL?], cursor: Int, hidden: Bool, removedCopy: Bool, state: SavedState)? in
                let active = row.date(3), cursor = row.int(2)
                guard let history = Self.decode([URL?].self, row.text(1)), history.indices.contains(cursor) else {
                    if deletion.scope == nil { return nil }
                    return (try row.id(0), [nil], 0, true, false, .replaced(nil))
                }
                var before = history.prefix(cursor).filter { !deletion.contains($0, at: active) }
                let after = history.dropFirst(cursor + 1).filter { !deletion.contains($0, at: active) }
                let changed = before.count + after.count + 1 != history.count
                let hidden = deletion.contains(history[cursor], at: active)
                let replacement: SavedState
                if hidden {
                    replacement = .replaced(nil)
                } else if let data = row.optional(4, row.data), deletion.contains(data, at: active, using: urls) {
                    replacement = .replaced(TabRestore.withoutEngine(data, at: history[cursor], in: profile, scroll: scroll))
                } else if changed {
                    replacement = .unchanged
                } else { return nil }
                let removedCopy = history[cursor]?.snapshotID.map { deletion.snapshots.contains($0) } ?? false
                if hidden && before.last == .some(nil) { before.removeLast() }
                return (try row.id(0), before + [hidden ? nil : history[cursor]] + after, before.count, hidden, removedCopy, replacement)
            }
            for item in open.compactMap({ $0 }) {
                if item.hidden { try database.run("DELETE FROM settings WHERE key = ?", [.text("passage " + item.id.uuidString)]) }
                if item.removedCopy {
                    try database.run("DELETE FROM tabs WHERE id = ?", [.id(item.id)])
                    continue
                }
                try database.run("""
                    UPDATE tabs SET history = ?, cursor = ?,
                        title = CASE WHEN ? THEN 'Start Page' ELSE title END
                    WHERE id = ?
                    """, [try Self.json(item.history), .int(item.cursor), .bool(item.hidden), .id(item.id)])
                if case .replaced(let data) = item.state {
                    try database.run("UPDATE tabs SET state = ? WHERE id = ?", [.optional(data, SQLValue.blob), .id(item.id)])
                }
            }

            if !deleted.isEmpty { try prunePassages(database) }
            for id in downloads {
                try database.run("DELETE FROM downloads WHERE id = ? AND profile = ?", [.id(id), .id(profile)])
            }
            return deleted
        }
    }

    public func save(_ download: DownloadRecord) throws {
        try database.run("INSERT INTO downloads(id, profile, started, record) VALUES(?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET record = excluded.record",
                         [.id(download.id), .id(download.profile), .date(download.started), try Self.json(download)])
    }

    public func remove(downloads: [UUID]) throws {
        try database.transaction { for id in downloads { try database.run("DELETE FROM downloads WHERE id = ?", [.id(id)]) } }
        try forgetDeleted()
    }

    public func save(_ decision: SiteDecision) throws {
        try database.run("INSERT INTO decisions(profile, origin, permission, answer) VALUES(?, ?, ?, ?) ON CONFLICT DO UPDATE SET answer = excluded.answer",
                         [.id(decision.profile), .text(decision.origin), .text(decision.permission.rawValue), .text(decision.answer.rawValue)])
    }

    public func remove(_ decision: SiteDecision) throws {
        try database.run("DELETE FROM decisions WHERE profile = ? AND origin = ? AND permission = ?",
                         [.id(decision.profile), .text(decision.origin), .text(decision.permission.rawValue)])
    }

    public func record(_ activity: ActivityRecord) throws {
        try database.run("INSERT INTO activity(id, run, at, kind, target, outcome) VALUES(?, ?, ?, ?, ?, ?)",
                         [.id(activity.id), .id(activity.run), .date(activity.at), .text(activity.kind), .text(activity.target), .text(activity.outcome)])
    }

    public func activity(limit: Int = 500) throws -> [ActivityRecord] {
        try database.query("SELECT id, run, at, kind, target, outcome FROM activity ORDER BY at DESC LIMIT ?", [.int(limit)]) {
            ActivityRecord(id: try $0.id(0), run: try $0.id(1), at: $0.date(2), kind: $0.text(3), target: $0.text(4), outcome: $0.text(5))
        }
    }

    public func clearActivity() throws {
        try database.run("DELETE FROM activity")
        try forgetDeleted()
    }

    /// The backup and set-aside damaged files would otherwise bring deleted rows back.
    private func forgetDeleted() throws {
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.hasPrefix("Library.damaged-") {
            try? FileManager.default.removeItem(at: file)
        }
        try Self.refreshBackup(database, in: folder)
    }

    private static func refreshBackup(_ database: Database, in folder: URL) throws {
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try database.backUp(to: folder.appending(path: "Library.backup.sqlite"))
    }

    public func backUp() throws { try database.backUp(to: folder.appending(path: "Library.backup.sqlite")) }
}
