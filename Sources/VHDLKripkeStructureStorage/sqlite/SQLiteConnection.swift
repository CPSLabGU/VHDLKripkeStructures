import CSQLite
import Foundation

/// A SQLite failure, including the database's extended result code.
public struct SQLiteStoreError: Error, Sendable {
    /// The SQLite result code.
    public let code: Int32
    /// The diagnostic supplied by SQLite.
    public let message: String
}

/// A bound SQLite value.
@usableFromInline
enum SQLiteValue {
    /// A signed integer.
    case integer(Int64)
    /// UTF-8 text.
    case text(String)
    /// Binary encoded model data.
    case blob(Data)
}

/// A connection used exclusively by its owning store actor.
final class SQLiteConnection {
    /// The open database handle.
    private let handle: OpaquePointer
    /// Reusable statements for the store's fixed set of queries.
    private var statements: [String: OpaquePointer] = [:]

    /// Open a database with a bounded page cache and foreign-key enforcement.
    init(path: String, cacheSize: Int = 256 * 1024 * 1024) throws {
        guard cacheSize > 0 else {
            throw StorageError.invalidInput(message: "The SQLite cache size must be positive.")
        }
        var database: OpaquePointer?
        let result = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let database else {
            let message =
                database.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open SQLite."
            if let database { sqlite3_close(database) }
            throw SQLiteStoreError(code: result, message: message)
        }
        self.handle = database
        sqlite3_extended_result_codes(database, 1)
        sqlite3_busy_timeout(database, 5000)
        try self.execute("PRAGMA foreign_keys = ON")
        try self.execute("PRAGMA journal_mode = WAL")
        // WAL with NORMAL keeps the database consistent; only the latest commits can be lost
        // on power failure.
        try self.execute("PRAGMA synchronous = NORMAL")
        try self.execute("PRAGMA cache_size = -\(max(1, cacheSize / 1024))")
        try self.execute("PRAGMA temp_store = FILE")
    }

    /// Prepare, bind, and synchronously use a reusable statement.
    func statement<Result>(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        body: (OpaquePointer) throws -> Result
    ) throws -> Result {
        let statement: OpaquePointer
        if let cached = self.statements[sql] {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            try self.check(sqlite3_prepare_v2(self.handle, sql, -1, &prepared, nil))
            guard let prepared else {
                throw StorageError.corruptedStore(message: "SQLite did not prepare a statement.")
            }
            statement = prepared
            self.statements[sql] = prepared
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            try self.bind(value, at: Int32(offset + 1), to: statement)
        }
        return try body(statement)
    }

    /// Execute a statement that does not return rows.
    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        try self.statement(sql, values) { statement in
            while try self.next(statement) {}
        }
    }

    /// Advance to the next row, propagating database errors.
    func next(_ statement: OpaquePointer) throws -> Bool {
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        try self.check(result)
        return false
    }

    /// Read a required blob column without retaining SQLite-owned memory.
    @inlinable
    func data(_ statement: OpaquePointer, column: Int32) throws -> Data {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB else {
            throw StorageError.corruptedStore(message: "Expected binary model data.")
        }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    /// Read a required UUID column.
    @inlinable
    func uuid(_ statement: OpaquePointer, column: Int32) throws -> UUID {
        guard let value = UUID(uuidString: try self.text(statement, column: column)) else {
            throw StorageError.corruptedStore(message: "Invalid stored UUID.")
        }
        return value
    }

    /// Read a required text column.
    @inlinable
    func text(_ statement: OpaquePointer, column: Int32) throws -> String {
        guard let text = sqlite3_column_text(statement, column) else {
            throw StorageError.corruptedStore(message: "Expected stored text.")
        }
        return String(cString: text)
    }

    /// Run an atomic operation without suspending the owning actor.
    func transaction<Result>(
        profile: ((TimeInterval, TimeInterval) -> Void)? = nil,
        _ body: () throws -> Result
    ) throws -> Result {
        let beginStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
        try self.execute("BEGIN IMMEDIATE")
        let beginSeconds = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime - beginStart
        do {
            let result = try body()
            let commitStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
            try self.execute("COMMIT")
            if let profile {
                profile(beginSeconds, ProcessInfo.processInfo.systemUptime - commitStart)
            }
            return result
        } catch {
            if sqlite3_get_autocommit(self.handle) == 0 {
                try self.execute("ROLLBACK")
            }
            throw error
        }
    }

    /// Bind values using SQLite-owned copies of temporary Swift buffers.
    private func bind(_ value: SQLiteValue, at index: Int32, to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .integer(let value):
            try self.check(sqlite3_bind_int64(statement, index, value))
        case .text(let value):
            try self.check(sqlite3_bind_text(statement, index, value, -1, transient))
        case .blob(let value):
            try value.withUnsafeBytes { bytes in
                try self.check(
                    sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient)
                )
            }
        }
    }

    /// Convert SQLite result codes to useful errors.
    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else {
            throw SQLiteStoreError(
                code: sqlite3_extended_errcode(self.handle),
                message: String(cString: sqlite3_errmsg(self.handle))
            )
        }
    }

    deinit {
        for statement in self.statements.values { sqlite3_finalize(statement) }
        sqlite3_close(self.handle)
    }
}
