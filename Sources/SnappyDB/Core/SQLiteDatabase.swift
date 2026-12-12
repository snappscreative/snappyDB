import Foundation
import SQLite3

// MARK: - SQLiteDatabase

// One connection to the system SQLite; not locked itself, its owner calls it one operation at a time
package final class SQLiteDatabase {

    // MARK: Private Properties
    private var handle: OpaquePointer?
    fileprivate static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: init
    // Creates the file when missing; WAL keeps reads from waiting on a write, and a busy file is retried for 5 seconds
    package init(path: String, readOnly: Bool = false) throws {
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            let error = failure(code)
            sqlite3_close_v2(handle)
            throw error
        }
        sqlite3_busy_timeout(handle, 5000)
        if !readOnly { try execute("PRAGMA journal_mode = WAL") }
    }

    deinit {
        if handle != nil { sqlite3_close_v2(handle) }
    }

    // Moves every page from the WAL into the main file and closes, so the file alone holds the data
    package func close() throws {
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try check(sqlite3_close(handle))
        handle = nil
    }

    // MARK: Statements

    // Statements without values or results
    package func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    // Prepared once, then run many times, for writes in a loop
    package func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        return Statement(database: self, statement: statement)
    }

    // Runs a statement once, calling row for each result
    package func run(_ sql: String, _ values: [Scalar] = [], row: ((Row) throws -> Void)? = nil) throws {
        try prepare(sql).run(values, row: row)
    }

    // Commits only when the body succeeds
    package func transaction<R>(_ body: () throws -> R) throws -> R {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // SQLite's own check of the file's structure
    package func quickCheck() throws {
        var results: [String] = []
        try run("PRAGMA quick_check") { results.append($0.text(0)) }
        guard results == ["ok"] else { throw SnappyError.corrupted }
    }

    // MARK: Statement

    package final class Statement {
        private let database: SQLiteDatabase
        private let statement: OpaquePointer?

        fileprivate init(database: SQLiteDatabase, statement: OpaquePointer?) {
            self.database = database
            self.statement = statement
        }

        deinit {
            sqlite3_finalize(statement)
        }

        // Binds the values, steps through every row, and resets for the next run
        package func run(_ values: [Scalar] = [], row: ((Row) throws -> Void)? = nil) throws {
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            for (index, value) in values.enumerated() {
                try database.check(bind(value, at: Int32(index + 1)))
            }
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return }
                guard code == SQLITE_ROW else { throw database.failure(code) }
                try row?(Row(statement: statement))
            }
        }

        private func bind(_ value: Scalar, at index: Int32) -> Int32 {
            switch value {
            case .null: return sqlite3_bind_null(statement, index)
            case .integer(let value): return sqlite3_bind_int64(statement, index, value)
            case .real(let value): return sqlite3_bind_double(statement, index, value)
            case .text(let value): return sqlite3_bind_text(statement, index, value, -1, SQLiteDatabase.transient)
            }
        }
    }

    // MARK: Row

    package struct Row {
        let statement: OpaquePointer?

        package func text(_ column: Int32) -> String {
            String(decoding: data(column), as: UTF8.self)
        }

        package func data(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }

        package func integer(_ column: Int32) -> Int64 {
            sqlite3_column_int64(statement, column)
        }

        package func isNull(_ column: Int32) -> Bool {
            sqlite3_column_type(statement, column) == SQLITE_NULL
        }
    }

    // MARK: Private

    fileprivate func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw failure(code) }
    }

    // A file that isn't a database is corrupted; a protected file before first unlock is deviceLocked
    fileprivate func failure(_ code: Int32) -> Error {
        let primary = code & 0xff
        if primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT { return SnappyError.corrupted }
        if SnappyError.hasDataProtection, [SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_PERM, SQLITE_AUTH].contains(primary), sqlite3_system_errno(handle) == EPERM {
            return SnappyError.deviceLocked
        }
        let message = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(code))
        return SnappyError.database(primary, message: message)
    }
}
