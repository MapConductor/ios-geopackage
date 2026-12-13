import Foundation
import MapConductorPMTiles

/// A row, by column name as the table declares it.
public struct SqliteRow: Sendable {
    public let rowid: Int64
    public let values: [String: SqliteValue]

    /// The value of `column`, `.null` when the table has no such column.
    public subscript(_ column: String) -> SqliteValue {
        values[column] ?? .null
    }
}

/// An index the reader can look rows up through.
public struct SqliteIndexInfo: Equatable, Sendable {
    public let name: String
    public let columns: [SqliteIndexColumn]
}

/// A table as its schema declares it.
public struct SqliteTableInfo: Sendable {
    public let name: String
    public let columns: [SqliteColumn]
    /// The INTEGER PRIMARY KEY column, the rowid under another name; nil when there is none.
    public let rowidColumn: String?
    public let indexes: [SqliteIndexInfo]

    let rootPage: Int64
    let indexRoots: [String: Int64]
}

/**
 A SQLite database, read-only, read a page at a time: not the platform's
 SQLite, which can only open a file on the device. This one reads through a
 `PMTilesByteSource`, so a remote file is read with HTTP Range requests and a
 lookup in a multi-gigabyte file costs a handful of small reads.

 It does what a GeoPackage needs and no more: list the tables, scan one,
 fetch a row by rowid, and look rows up by equality through an index.

 What it does not read: a file whose latest changes are still in its `-wal`
 (the main file is read as of the last checkpoint), WITHOUT ROWID tables, and
 indexes on expressions. Text is compared by its UTF-8 bytes, which is
 SQLite's BINARY collation for a UTF-8 database.

 Safe to use from several threads. js-sdk-core's `SqliteDatabase` and
 android-geopackage's `SqliteDatabase` are the same class.
 */
public final class SqliteDatabase: @unchecked Sendable {
    private struct State {
        let pager: SqlitePager
        let tree: SqliteBTree
        let tables: [String: SqliteTableInfo]
    }

    public static let defaultReadAheadBytes = 64 * 1024
    public static let defaultCacheBytes = 16 * 1024 * 1024

    private let lock = NSLock()
    private var source: PMTilesByteSource
    /// Makes a fresh source after the file changed on the server; nil when the caller gave the source.
    private let reopen: (() -> PMTilesByteSource)?
    private let readAheadBytes: Int
    private let cacheBytes: Int
    private var state: State

    private var current: State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    private init(
        source: PMTilesByteSource,
        reopen: (() -> PMTilesByteSource)?,
        readAheadBytes: Int,
        cacheBytes: Int
    ) throws {
        self.source = source
        self.reopen = reopen
        self.readAheadBytes = readAheadBytes
        self.cacheBytes = cacheBytes
        state = try Self.load(source, readAheadBytes, cacheBytes)
    }

    /**
     Opens the database at `location` -- an `http(s)://` URL, a `file://` URL
     or a path on the device -- and reads its schema.

     - Parameter headers: sent with every HTTP request, for auth tokens
     */
    public static func open(
        _ location: String,
        headers: [String: String] = [:],
        readAheadBytes: Int = defaultReadAheadBytes,
        cacheBytes: Int = defaultCacheBytes
    ) throws -> SqliteDatabase {
        let reopen = { PMTilesByteSources.of(location, headers: headers) }
        let source = reopen()
        do {
            return try SqliteDatabase(source: source, reopen: reopen, readAheadBytes: readAheadBytes, cacheBytes: cacheBytes)
        } catch {
            source.close()
            throw error
        }
    }

    /// Opens the database read through `source`.
    public static func open(
        source: PMTilesByteSource,
        readAheadBytes: Int = defaultReadAheadBytes,
        cacheBytes: Int = defaultCacheBytes
    ) throws -> SqliteDatabase {
        try SqliteDatabase(source: source, reopen: nil, readAheadBytes: readAheadBytes, cacheBytes: cacheBytes)
    }

    /// What the file header says.
    public var header: SqliteFileHeader { current.pager.header }

    /// The names of the tables, as the schema spells them.
    public func tableNames() -> [String] { current.tables.values.map(\.name).sorted() }

    /// The table called `name` (case-insensitive, as in SQL), or nil.
    public func table(_ name: String) -> SqliteTableInfo? { current.tables[name.lowercased()] }

    /// Every row of `table`, in rowid order.
    public func rows(_ table: String) throws -> [SqliteRow] {
        var rows: [SqliteRow] = []
        try forEachRow(table) { rows.append($0); return true }
        return rows
    }

    /// Every row of `table`, in rowid order, handed to `visit` one at a time; `visit` returns false to stop.
    public func forEachRow(_ table: String, _ visit: (SqliteRow) throws -> Bool) throws {
        let state = current
        let info = try Self.requireTable(state, table)
        try state.tree.scanTable(root: info.rootPage) { stored in
            try visit(try Self.toRow(info, stored, state.pager.header.textEncoding))
        }
    }

    /// The row of `table` with this rowid, or nil.
    public func row(_ table: String, rowid: Int64) throws -> SqliteRow? {
        try retryingOnChange { state in
            let info = try Self.requireTable(state, table)
            return try state.tree.findRow(root: info.rootPage, rowid: rowid)
                .map { try Self.toRow(info, $0, state.pager.header.textEncoding) }
        }
    }

    /**
     The rows of `table` whose columns equal `where`, in index order.

     The lookup goes through an index whose leading columns are exactly the
     columns of `where`, in any order; when `where` names only the rowid
     column it is a rowid lookup.

     - Throws: when no index serves `where`. A remote table is not scanned
       instead: that would quietly read the whole file.
     */
    public func lookup(_ table: String, where conditions: [String: SqliteValue]) throws -> [SqliteRow] {
        try retryingOnChange { state in
            let info = try Self.requireTable(state, table)
            let encoding = state.pager.header.textEncoding
            var byName: [String: SqliteValue] = [:]
            for (name, value) in conditions { byName[name.lowercased()] = value }
            if byName.count == 1, let rowidColumn = info.rowidColumn, let value = byName[rowidColumn.lowercased()] {
                guard let rowid = value.int64 else { return [] }
                return try state.tree.findRow(root: info.rootPage, rowid: rowid)
                    .map { [try Self.toRow(info, $0, encoding)] } ?? []
            }
            guard let index = info.indexes.first(where: { candidate in
                candidate.columns.count >= byName.count &&
                    candidate.columns.prefix(byName.count).allSatisfy { byName[$0.name.lowercased()] != nil }
            }) else {
                throw SqliteFormatError(
                    "no index on \(info.name) starts with \(conditions.keys.sorted().joined(separator: ", "))"
                )
            }
            let keyColumns = Array(index.columns.prefix(byName.count))
            let entries = try state.tree.findInIndex(
                root: info.indexRoots[index.name] ?? 0,
                key: keyColumns.map { byName[$0.name.lowercased()] ?? .null },
                descending: keyColumns.map(\.descending),
                encoding: encoding
            )
            return try entries.compactMap { entry in
                guard case .integer(let rowid)? = entry.last else { return nil }
                return try state.tree.findRow(root: info.rootPage, rowid: rowid).map { try Self.toRow(info, $0, encoding) }
            }
        }
    }

    public func close() {
        lock.lock()
        let source = self.source
        lock.unlock()
        source.close()
    }

    /// Runs `read`, and once more against a fresh schema when the file turned out to have been replaced on the server.
    private func retryingOnChange<T>(_ read: (State) throws -> T) throws -> T {
        do {
            return try read(current)
        } catch is PMTilesChangedError {
            guard let reopen else { throw PMTilesChangedError("the database changed while it was being read") }
            lock.lock()
            state.pager.clear()
            source.close()
            source = reopen()
            let fresh = source
            lock.unlock()
            let loaded = try Self.load(fresh, readAheadBytes, cacheBytes)
            lock.lock()
            state = loaded
            lock.unlock()
            return try read(loaded)
        }
    }

    private static func load(_ source: PMTilesByteSource, _ readAheadBytes: Int, _ cacheBytes: Int) throws -> State {
        let first = Array(try source.read(offset: 0, length: max(readAheadBytes, 100)))
        let header = try parseSqliteHeader(first)
        let pager = SqlitePager(
            source: source,
            header: header,
            readAheadBytes: readAheadBytes,
            cacheBytes: cacheBytes,
            firstBlock: first
        )
        let tree = SqliteBTree(pager: pager)

        struct Entry {
            let type: String
            let name: String
            let tableName: String
            let rootPage: Int64
            let sql: String?
        }
        var entries: [Entry] = []
        try tree.scanTable(root: 1) { stored in
            let values = try decodeRecord(stored.payload, header.textEncoding)
            func value(_ i: Int) -> SqliteValue { i < values.count ? values[i] : .null }
            entries.append(Entry(
                type: value(0).string ?? "",
                name: value(1).string ?? "",
                tableName: value(2).string ?? "",
                rootPage: value(3).int64 ?? 0,
                sql: value(4).string
            ))
            return true
        }

        var tables: [String: SqliteTableInfo] = [:]
        for entry in entries {
            // A virtual table (rootpage 0) keeps its rows in shadow tables,
            // which are listed as tables of their own.
            guard entry.type == "table", entry.rootPage != 0, let sql = entry.sql,
                  let parsed = try? parseCreateTable(sql), !parsed.withoutRowid
            else { continue }

            var indexes: [SqliteIndexInfo] = []
            var indexRoots: [String: Int64] = [:]
            let autoPrefix = "sqlite_autoindex_\(entry.name)_".lowercased()
            for index in entries where index.type == "index" && index.tableName.lowercased() == entry.name.lowercased() {
                var columns: [SqliteIndexColumn]?
                if let indexSql = index.sql {
                    if let parsedIndex = try? parseCreateIndex(indexSql), !parsedIndex.partial {
                        columns = parsedIndex.columns
                    }
                } else if index.name.lowercased().hasPrefix(autoPrefix),
                          let number = Int(index.name.dropFirst(autoPrefix.count)),
                          number >= 1, number <= parsed.autoIndexes.count
                {
                    columns = parsed.autoIndexes[number - 1]
                }
                guard let columns else { continue }
                indexes.append(SqliteIndexInfo(name: index.name, columns: columns))
                indexRoots[index.name] = index.rootPage
            }
            tables[entry.name.lowercased()] = SqliteTableInfo(
                name: entry.name,
                columns: parsed.columns,
                rowidColumn: parsed.rowidColumn,
                indexes: indexes,
                rootPage: entry.rootPage,
                indexRoots: indexRoots
            )
        }
        return State(pager: pager, tree: tree, tables: tables)
    }

    private static func requireTable(_ state: State, _ name: String) throws -> SqliteTableInfo {
        guard let table = state.tables[name.lowercased()] else { throw SqliteFormatError("no table named \(name)") }
        return table
    }

    private static func toRow(
        _ table: SqliteTableInfo,
        _ stored: SqliteBTree.StoredRow,
        _ encoding: SqliteTextEncoding
    ) throws -> SqliteRow {
        let record = try decodeRecord(stored.payload, encoding)
        var values: [String: SqliteValue] = [:]
        for (i, column) in table.columns.enumerated() {
            if column.name == table.rowidColumn {
                values[column.name] = .integer(stored.rowid)
            } else {
                values[column.name] = i < record.count ? record[i] : column.defaultValue
            }
        }
        return SqliteRow(rowid: stored.rowid, values: values)
    }
}
