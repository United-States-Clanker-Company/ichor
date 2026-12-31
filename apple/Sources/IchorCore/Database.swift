import Foundation
import SQLite3

enum SQLValue: Sendable, Equatable {
    case null, integer(Int64), real(Double), text(String), blob(Data)

    static func int(_ value: Int) -> SQLValue { .integer(Int64(value)) }
    static func bool(_ value: Bool) -> SQLValue { .integer(value ? 1 : 0) }
    static func date(_ value: Date) -> SQLValue { .real(value.timeIntervalSince1970) }
    static func id(_ value: UUID) -> SQLValue { .text(value.uuidString) }
    static func optional<T>(_ value: T?, _ make: (T) -> SQLValue) -> SQLValue { value.map(make) ?? .null }
}

public struct DatabaseError: LocalizedError, Sendable {
    public let code: Int32
    public let errorDescription: String?

    // The file's own contents are unusable. Other errors, such as a full disk, must never discard it.
    var isDamage: Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff) }
}

public struct NewerSchema: LocalizedError, Sendable {
    public let found: Int, supported: Int
    public var errorDescription: String? {
        "This data was saved by a newer version of Ichor. Update Ichor to use it."
    }
}

public enum DatabaseRecovery: Sendable, Equatable {
    case restoredBackup(damaged: URL), startedEmpty(damaged: URL)
}

/// One SQLite connection, confined to the actor that owns it.
///
/// Every write is a transaction in a write-ahead log, so a killed process loses at most
/// the transaction it had not committed. `user_version` counts the migrations applied.
final class Database {
    struct Row {
        fileprivate let statement: OpaquePointer

        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        func bool(_ column: Int32) -> Bool { int(column) != 0 }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func date(_ column: Int32) -> Date { Date(timeIntervalSince1970: double(column)) }
        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        func data(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
        func id(_ column: Int32) throws -> UUID {
            guard let id = UUID(uuidString: text(column)) else {
                throw DatabaseError(code: SQLITE_MISMATCH, errorDescription: "Invalid identifier in saved data.")
            }
            return id
        }
        func optional<T>(_ column: Int32, _ read: (Int32) throws -> T) rethrows -> T? {
            isNull(column) ? nil : try read(column)
        }
    }

    enum Location {
        case file(URL), readOnly(URL), memory
    }

    private let handle: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]
    private var depth = 0

    init(_ location: Location, migrations: [String]) throws {
        let path = switch location {
        case .file(let url), .readOnly(let url): url.path
        case .memory: ":memory:"
        }
        var opened: OpaquePointer?
        let flags: Int32
        if case .readOnly = location { flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX }
        else { flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX }
        let code = sqlite3_open_v2(path, &opened, flags, nil)
        guard code == SQLITE_OK, let opened else {
            sqlite3_close_v2(opened)
            throw DatabaseError(code: code, errorDescription: "Couldn’t open saved data.")
        }
        handle = opened
        sqlite3_extended_result_codes(handle, 1)
        sqlite3_busy_timeout(handle, 3000)
        // Switching to WAL writes to the database header, even if no rows change.
        let version = try scalar("PRAGMA user_version")
        guard version >= 0 else { throw DatabaseError(code: SQLITE_CORRUPT, errorDescription: "Invalid database version.") }
        guard version <= migrations.count else { throw NewerSchema(found: version, supported: migrations.count) }
        if case .readOnly = location { return }
        // Deleted rows are overwritten. Full-text indexes need more than this. See docs/RECALL.md.
        try execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON; PRAGMA secure_delete = ON;")
        for index in version..<migrations.count {
            try transaction {
                try execute(migrations[index])
                try execute("PRAGMA user_version = \(index + 1)")
            }
        }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private func failure(_ code: Int32) -> DatabaseError {
        DatabaseError(code: code, errorDescription: String(cString: sqlite3_errmsg(handle)))
    }

    /// Runs trusted SQL text that takes no values.
    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    private func prepared(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
        } else {
            var made: OpaquePointer?
            let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &made, nil)
            guard code == SQLITE_OK, let made else { throw failure(code) }
            statements[sql] = made
            statement = made
        }
        precondition(Int(sqlite3_bind_parameter_count(statement)) == values.count, "Wrong value count for \(sql)")
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let at = Int32(index + 1)
            let code = switch value {
            case .null: sqlite3_bind_null(statement, at)
            case .integer(let number): sqlite3_bind_int64(statement, at, number)
            case .real(let number): sqlite3_bind_double(statement, at, number)
            case .text(let text): sqlite3_bind_text(statement, at, text, -1, copy)
            case .blob(let data): data.isEmpty
                ? sqlite3_bind_zeroblob(statement, at, 0)
                : data.withUnsafeBytes { sqlite3_bind_blob64(statement, at, $0.baseAddress, UInt64(data.count), copy) }
            }
            guard code == SQLITE_OK else { throw failure(code) }
        }
        return statement
    }

    func query<T>(_ sql: String, _ values: [SQLValue] = [], _ read: (Row) throws -> T) throws -> [T] {
        let statement = try prepared(sql, values)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure(code) }
            rows.append(try read(Row(statement: statement)))
        }
    }

    @discardableResult
    func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        _ = try query(sql, values) { _ in }
        return Int(sqlite3_changes(handle))
    }

    func scalar(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        try query(sql, values) { $0.int(0) }.first ?? 0
    }

    var lastInsertedID: Int64 { sqlite3_last_insert_rowid(handle) }

    /// Commits everything in `body` or nothing. Nested calls join the outer transaction.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        if depth > 0 { return try body() }
        try execute("BEGIN IMMEDIATE")
        depth += 1
        defer { depth -= 1 }
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Writes a consistent copy next to `url`, then swaps it in.
    func backUp(to url: URL) throws {
        let partial = url.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partial)
        try run("VACUUM INTO ?", [.text(partial.path)])
        _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
    }

    /// Opens a file, and if its contents are damaged sets them aside and falls back to `backup`, then to empty.
    /// Damaged files are kept, never deleted. A full disk, denied access or newer schema is thrown instead.
    static func recovering(_ url: URL, backup: URL?, migrations: [String]) throws -> (Database, DatabaseRecovery?) {
        func open() throws -> Database {
            let database = try Database(.file(url), migrations: migrations)
            let problems = try database.query("PRAGMA quick_check(1)") { $0.text(0) }
            guard problems == ["ok"] else {
                throw DatabaseError(code: SQLITE_CORRUPT, errorDescription: problems.first)
            }
            return database
        }
        do {
            return (try open(), nil)
        } catch let error as DatabaseError where error.isDamage {
            let files = FileManager.default
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let damaged = url.deletingPathExtension().appendingPathExtension("damaged-\(stamp).sqlite")
            for suffix in ["", "-wal", "-shm"] where files.fileExists(atPath: url.path + suffix) {
                try files.moveItem(atPath: url.path + suffix, toPath: damaged.path + suffix)
            }
            if let backup, files.fileExists(atPath: backup.path) {
                try files.copyItem(at: backup, to: url)
                if let restored = try? open() { return (restored, .restoredBackup(damaged: damaged)) }
                for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: url.path + suffix) }
            }
            return (try open(), .startedEmpty(damaged: damaged))
        }
    }
}
