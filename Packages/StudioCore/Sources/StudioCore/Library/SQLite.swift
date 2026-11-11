import Foundation
import SQLite3

/// Minimal thread-safe SQLite wrapper.
public final class SQLiteDB: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    public enum Value { case int(Int), double(Double), text(String), null }

    public init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw NSError(domain: "SQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot open database at \(path)"])
        }
        try exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
    }
    deinit { sqlite3_close(db) }

    public func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw NSError(domain: "SQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(_ stmt: OpaquePointer?, _ params: [Any?]) {
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case nil: sqlite3_bind_null(stmt, idx)
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Bool: sqlite3_bind_int64(stmt, idx, v ? 1 : 0)
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as Float: sqlite3_bind_double(stmt, idx, Double(v))
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, SQLiteDB.transient)
            case let v as Date: sqlite3_bind_double(stmt, idx, v.timeIntervalSince1970)
            case let v as Data: _ = v.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(v.count), SQLiteDB.transient) }
            default: sqlite3_bind_text(stmt, idx, String(describing: p!), -1, SQLiteDB.transient)
            }
        }
    }

    @discardableResult
    public func run(_ sql: String, _ params: Any?...) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw lastError() }
        return Int(sqlite3_changes(db))
    }

    public struct Row {
        let values: [String: Any]
        public subscript(_ k: String) -> Any? { values[k] }
        public func string(_ k: String) -> String? { values[k] as? String }
        public func int(_ k: String) -> Int? { (values[k] as? Int64).map(Int.init) ?? (values[k] as? Double).map { Int($0) } }
        public func double(_ k: String) -> Double? { (values[k] as? Double) ?? (values[k] as? Int64).map(Double.init) }
        public func date(_ k: String) -> Date? { double(k).map { Date(timeIntervalSince1970: $0) } }
        public func bool(_ k: String) -> Bool { (int(k) ?? 0) != 0 }
    }

    public func query(_ sql: String, _ params: Any?...) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        var rows = [Row]()
        while sqlite3_step(stmt) == SQLITE_ROW {
            var d = [String: Any]()
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: d[name] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: d[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: d[name] = String(cString: sqlite3_column_text(stmt, i))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, i))
                    d[name] = n > 0 ? Data(bytes: sqlite3_column_blob(stmt, i), count: n) : Data()
                default: break
                }
            }
            rows.append(Row(values: d))
        }
        return rows
    }

    public func transaction(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }

    private func lastError() -> Error {
        NSError(domain: "SQLite", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}
