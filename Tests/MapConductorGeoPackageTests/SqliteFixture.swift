import Foundation
import MapConductorPMTiles
import SQLite3
@testable import MapConductorGeoPackage

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/**
 A database written with the platform's SQLite, so the reader is held to the
 file layout rather than to what the test's author expected, and asked back
 through the same SQLite for what the reader should have found.
 */
final class SqliteFixture {
    let url: URL
    private var db: OpaquePointer?

    init(pageSize: Int) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("test.db")
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw SqliteFormatError("could not create \(url.path)") }
        try exec("PRAGMA page_size = \(pageSize)")
    }

    /// Opens an existing file to ask SQLite about it.
    init(existing: URL) throws {
        url = existing
        guard sqlite3_open_v2(existing.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw SqliteFormatError("could not open \(existing.path)")
        }
    }

    deinit {
        sqlite3_close(db)
    }

    var bytes: Data {
        get throws { try Data(contentsOf: url) }
    }

    func remove() {
        sqlite3_close(db)
        db = nil
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func exec(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "?"
            sqlite3_free(message)
            throw SqliteFormatError("\(sql): \(text)")
        }
    }

    /// Runs `sql` once per row of `rows`, binding each row's values in order.
    func insert(_ sql: String, _ rows: [[SqliteValue]]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SqliteFormatError("\(sql): \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        try exec("BEGIN")
        for row in rows {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            for (i, value) in row.enumerated() {
                let index = Int32(i + 1)
                switch value {
                case .null: sqlite3_bind_null(statement, index)
                case .integer(let v): sqlite3_bind_int64(statement, index, v)
                case .real(let v): sqlite3_bind_double(statement, index, v)
                case .text(let v): sqlite3_bind_text(statement, index, v, -1, transient)
                case .blob(let v):
                    _ = v.withUnsafeBytes { raw in
                        sqlite3_bind_blob(statement, index, raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(v.count), transient)
                    }
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw SqliteFormatError("\(sql): \(String(cString: sqlite3_errmsg(db)))")
            }
        }
        try exec("COMMIT")
    }

    /// The rows SQLite returns, by column name.
    func query(_ sql: String, _ params: [SqliteValue] = []) throws -> [[String: SqliteValue]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SqliteFormatError("\(sql): \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        for (i, value) in params.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case .integer(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, transient)
            default: sqlite3_bind_null(statement, index)
            }
        }
        var rows: [[String: SqliteValue]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String: SqliteValue] = [:]
            for column in 0 ..< sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, column)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    let pointer = sqlite3_column_blob(statement, column)
                    row[name] = .blob(pointer.map { Data(bytes: $0, count: count) } ?? Data())
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }
}

/// Reads an archive held in memory, counting the reads.
final class MemorySource: PMTilesByteSource, @unchecked Sendable {
    let key = "memory"
    private let bytes: Data
    var reads = 0
    var failing = false

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    func read(offset: Int64, length: Int) throws -> Data {
        if failing { throw PMTilesError("network down") }
        reads += 1
        let start = Int(min(offset, Int64(bytes.count)))
        let end = Int(min(Int64(bytes.count), offset + Int64(length)))
        return bytes.subdata(in: start ..< end)
    }
}

/// A deterministic spread, so a failure is reproducible.
func seeded(_ seed: Int64) -> () -> Double {
    var state = seed
    return {
        state = (state &* 1_103_515_245 &+ 12345) % 2_147_483_648
        return Double(state) / 2_147_483_648
    }
}
