import Foundation
import CSQLite

/// Used only while RecorderStore's recursive lock is held.
final class Database {
    private var handle: OpaquePointer?
    init(url: URL) throws {
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK else { sqlite3_close(handle); handle = nil; throw RecorderError.database("Could not open local database (\(status))") }
        sqlite3_busy_timeout(handle, 5_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA foreign_keys=ON")
        let version = try rows("PRAGMA user_version").first?.first ?? "0"
        guard version == "0" || version == "1" else { throw RecorderError.database("Unsupported schema version \(version)") }
        try transaction {
            try execute("CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS chunks (id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES sessions(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS segments (id TEXT NOT NULL, session_id TEXT NOT NULL REFERENCES sessions(id), revision INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(session_id,id))")
            try execute("CREATE TABLE IF NOT EXISTS revisions (session_id TEXT NOT NULL REFERENCES sessions(id), segment_id TEXT NOT NULL, revision INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(session_id,segment_id,revision))")
            try execute("CREATE TABLE IF NOT EXISTS gaps (id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES sessions(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS events (session_id TEXT NOT NULL REFERENCES sessions(id), seq INTEGER NOT NULL, event_id TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, PRIMARY KEY(session_id,seq))")
            try execute("CREATE TABLE IF NOT EXISTS outbox (event_id TEXT PRIMARY KEY REFERENCES events(event_id), state TEXT NOT NULL DEFAULT 'pending')")
            try execute("PRAGMA user_version=1")
        }
    }
    deinit { sqlite3_close(handle) }
    private func prepare(_ sql: String, _ values: [String]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw RecorderError.database(String(cString: sqlite3_errmsg(handle)))
        }
        for (index, value) in values.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                sqlite3_finalize(statement); throw RecorderError.database("Could not bind value")
            }
        }
        return statement
    }
    func execute(_ sql: String, _ values: [String] = []) throws {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW { status = sqlite3_step(statement) }
        guard status == SQLITE_DONE else { throw RecorderError.database(String(cString: sqlite3_errmsg(handle))) }
    }
    func rows(_ sql: String, _ values: [String] = []) throws -> [[String]] {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw RecorderError.database(String(cString: sqlite3_errmsg(handle))) }
            result.append((0..<sqlite3_column_count(statement)).map { index in
                guard let text = sqlite3_column_text(statement, index) else { return "" }
                return String(cString: text)
            })
        }
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let result = try body(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); throw error }
    }
}
