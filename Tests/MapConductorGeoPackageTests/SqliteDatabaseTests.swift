import Foundation
import XCTest
@testable import MapConductorGeoPackage

/**
 The reader must return exactly what SQLite itself returns.

 Each case builds a database with the platform's SQLite and compares every
 row and every lookup against a SELECT on the same file. Small pages force
 deep trees and long overflow chains, which a default 4 KiB page and a
 handful of rows would never reach.

 js-sdk-core の `SqliteDatabase.test.mjs`、android-geopackage の
 `SqliteDatabaseTest` と 1 対 1 で対応する。
 */
final class SqliteDatabaseTests: XCTestCase {
    func testTileTableEveryRowAndEveryTileByItsUniqueKey() throws {
        let next = seeded(42)
        let fixture = try SqliteFixture(pageSize: 512)
        defer { fixture.remove() }
        try fixture.exec("""
            CREATE TABLE tiles (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              zoom_level INTEGER NOT NULL,
              tile_column INTEGER NOT NULL,
              tile_row INTEGER NOT NULL,
              tile_data BLOB NOT NULL,
              UNIQUE (zoom_level, tile_column, tile_row))
            """)
        var rows: [[SqliteValue]] = []
        for z in 0 ... 5 {
            for x in 0 ..< (1 << z) {
                for y in 0 ..< (1 << z) {
                    if next() < 0.3 { continue }
                    // From empty to many overflow pages.
                    let size = Int(pow(next(), 3) * 5000)
                    let data = Data((0 ..< size).map { _ in UInt8(next() * 256) })
                    rows.append([.integer(Int64(z)), .integer(Int64(x)), .integer(Int64(y)), .blob(data)])
                }
            }
        }
        try fixture.insert("INSERT INTO tiles (zoom_level, tile_column, tile_row, tile_data) VALUES (?, ?, ?, ?)", rows)

        let source = MemorySource(try fixture.bytes)
        let db = try SqliteDatabase.open(source: source, readAheadBytes: 512, cacheBytes: 0)
        XCTAssertEqual(
            db.table("TILES")?.indexes.map { $0.columns.map(\.name) },
            [["zoom_level", "tile_column", "tile_row"]]
        )
        XCTAssertEqual(db.table("tiles")?.rowidColumn, "id")
        XCTAssertEqual(try db.rows("tiles").map(\.values), try fixture.query("SELECT * FROM tiles ORDER BY rowid"))

        for z in 0 ... 5 {
            for x in 0 ..< (1 << z) {
                for y in 0 ..< (1 << z) {
                    source.reads = 0
                    let got = try db.lookup("tiles", where: [
                        "tile_row": .integer(Int64(y)), "zoom_level": .integer(Int64(z)), "tile_column": .integer(Int64(x)),
                    ])
                    let want = try fixture.query(
                        "SELECT * FROM tiles WHERE zoom_level = ? AND tile_column = ? AND tile_row = ?",
                        [.integer(Int64(z)), .integer(Int64(x)), .integer(Int64(y))]
                    )
                    XCTAssertEqual(got.map(\.values), want, "\(z)/\(x)/\(y)")
                    // An index walk plus a table walk plus the blob, not a scan.
                    XCTAssertLessThan(source.reads, 40, "\(z)/\(x)/\(y)")
                }
            }
        }
        // A prefix of the key: a whole zoom level.
        for z in 0 ... 5 {
            XCTAssertEqual(
                try db.lookup("tiles", where: ["zoom_level": .integer(Int64(z))]).map { SqliteValue.integer($0.rowid) },
                try fixture.query(
                    "SELECT id FROM tiles WHERE zoom_level = ? ORDER BY tile_column, tile_row",
                    [.integer(Int64(z))]
                ).map { $0["id"]! }
            )
        }
    }

    func testEverySerialTypeNegativeAnd64BitRowidsDefaultsOfAddedColumns() throws {
        let fixture = try SqliteFixture(pageSize: 1024)
        defer { fixture.remove() }
        try fixture.exec("CREATE TABLE \"odd \"\"name\"\"\" (k INTEGER PRIMARY KEY, v, w TEXT, [x y] REAL)")
        let values: [SqliteValue] = [
            .null, .integer(0), .integer(1), .integer(-1), .integer(127), .integer(-128), .integer(128),
            .integer(32767), .integer(-32768), .integer(32768), .integer(8_388_607), .integer(-8_388_608),
            .integer(8_388_608), .integer(2_147_483_647), .integer(-2_147_483_648), .integer(2_147_483_648),
            .integer(140_737_488_355_327), .integer(-140_737_488_355_328), .integer(140_737_488_355_328),
            .integer(.max), .integer(.min), .real(0.5), .real(-1e300), .text("text"), .text("テキスト"), .text(""),
            .text(String(repeating: "x", count: 3000)), .blob(Data([0, 1, 2])), .blob(Data()),
        ]
        var k: Int64 = -5
        var rows: [[SqliteValue]] = []
        for value in values {
            rows.append([.integer(k == 0 ? Int64.min + 1 : k * 1000), value, .text("\(value)"), .real(1.25)])
            k += 1
        }
        rows.append([.integer(.max), .text("max rowid"), .null, .null])
        try fixture.insert("INSERT INTO \"odd \"\"name\"\"\" VALUES (?, ?, ?, ?)", rows)
        try fixture.exec("ALTER TABLE \"odd \"\"name\"\"\" ADD COLUMN added INTEGER DEFAULT -7")
        try fixture.exec("ALTER TABLE \"odd \"\"name\"\"\" ADD COLUMN said TEXT DEFAULT 'it''s'")
        try fixture.exec("INSERT INTO \"odd \"\"name\"\"\" VALUES (1, 'after', NULL, NULL, 3, 'z')")

        let db = try SqliteDatabase.open(source: MemorySource(try fixture.bytes))
        XCTAssertEqual(
            try db.rows("odd \"name\"").map(\.values),
            try fixture.query("SELECT * FROM \"odd \"\"name\"\"\" ORDER BY rowid")
        )
        for row in try fixture.query("SELECT k FROM \"odd \"\"name\"\"\"") {
            guard case .integer(let k)? = row["k"] else { return XCTFail("k") }
            XCTAssertEqual(try db.row("odd \"name\"", rowid: k)?.rowid, k)
        }
        XCTAssertNil(try db.row("odd \"name\"", rowid: 424_242))
    }

    func testExplicitDescendingAndMultiColumnIndexesPartialIndexIsNotUsed() throws {
        let next = seeded(7)
        let fixture = try SqliteFixture(pageSize: 512)
        defer { fixture.remove() }
        try fixture.exec("CREATE TABLE features (fid INTEGER PRIMARY KEY, name TEXT, kind TEXT, score REAL, code TEXT UNIQUE)")
        try fixture.exec("CREATE INDEX by_kind ON features (kind DESC, score)")
        try fixture.exec("CREATE INDEX \"by name\" ON features (\"name\" COLLATE BINARY)")
        try fixture.exec("CREATE INDEX only_some ON features (score) WHERE score > 0.5")
        let kinds: [SqliteValue] = [.text("road"), .text("river"), .text("rail"), .null, .text("ええ")]
        let rows: [[SqliteValue]] = (0 ..< 3000).map { i in
            let kind = kinds[Int(next() * 5)]
            let name = SqliteValue.text("name \(Int(next() * 300)) \(String(repeating: "p", count: Int(next() * 200)))")
            return [name, kind, .real(next()), .text("c\(i)")]
        }
        try fixture.insert("INSERT INTO features (name, kind, score, code) VALUES (?, ?, ?, ?)", rows)

        let db = try SqliteDatabase.open(source: MemorySource(try fixture.bytes))
        XCTAssertEqual(
            db.table("features")?.indexes.map(\.name).sorted(),
            ["by name", "by_kind", "sqlite_autoindex_features_1"]
        )
        for kind in ["road", "river", "rail", "ええ", "none"] {
            XCTAssertEqual(
                try db.lookup("features", where: ["kind": .text(kind)]).map { SqliteValue.integer($0.rowid) },
                try fixture.query(
                    "SELECT fid FROM features INDEXED BY by_kind WHERE kind = ? ORDER BY kind DESC, score",
                    [.text(kind)]
                ).map { $0["fid"]! },
                kind
            )
        }
        for row in try fixture.query("SELECT DISTINCT name FROM features LIMIT 50") {
            let name = row["name"]!
            XCTAssertEqual(
                try db.lookup("features", where: ["name": name]).map(\.rowid).sorted().map { SqliteValue.integer($0) },
                try fixture.query("SELECT fid FROM features WHERE name = ? ORDER BY fid", [name]).map { $0["fid"]! }
            )
        }
        XCTAssertEqual(try db.lookup("features", where: ["code": .text("c1234")]).map { $0["code"] }, [.text("c1234")])
        XCTAssertEqual(try db.lookup("features", where: ["fid": .integer(17)]).map(\.rowid), [17])
        XCTAssertThrowsError(try db.lookup("features", where: ["score": .real(0.7)]))
    }

    func testWalDatabaseIsReadAsOfItsLastCheckpoint() throws {
        let fixture = try SqliteFixture(pageSize: 4096)
        defer { fixture.remove() }
        _ = try fixture.query("PRAGMA journal_mode = WAL")
        try fixture.exec("CREATE TABLE t (a)")
        try fixture.exec("INSERT INTO t VALUES (1), (2)")
        try fixture.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let db = try SqliteDatabase.open(source: MemorySource(try fixture.bytes))
        XCTAssertTrue(db.header.wal)
        XCTAssertEqual(try db.rows("t").map { $0["a"] }, [.integer(1), .integer(2)])
    }

    func testChangeCounterGoesUpWithEveryWriteSoItCanKeyCaches() throws {
        var counters: [Int64] = []
        for writes in [1, 2, 5] {
            let fixture = try SqliteFixture(pageSize: 4096)
            defer { fixture.remove() }
            try fixture.exec("CREATE TABLE t (a)")
            for i in 1 ..< writes { try fixture.exec("INSERT INTO t VALUES (\(i))") }
            counters.append(try SqliteDatabase.open(source: MemorySource(try fixture.bytes)).header.changeCounter)
        }
        XCTAssertTrue(counters[0] > 0 && counters[0] < counters[1] && counters[1] < counters[2], "\(counters)")
    }

    func testFileThatIsNotSqliteIsRefused() {
        var bytes = Data("PMTiles".utf8)
        bytes.append(Data(count: 200))
        XCTAssertThrowsError(try SqliteDatabase.open(source: MemorySource(bytes))) { error in
            XCTAssertTrue("\(error)".contains("not a SQLite database"))
        }
    }

    func testFailedReadIsNotKeptAndTheNextReadTriesAgain() throws {
        let fixture = try SqliteFixture(pageSize: 512)
        defer { fixture.remove() }
        try fixture.exec("CREATE TABLE t (a)")
        let padding = String(repeating: "x", count: 100)
        try fixture.insert("INSERT INTO t VALUES (?)", (0 ..< 2000).map { [.text("row \($0) \(padding)")] })
        let source = MemorySource(try fixture.bytes)
        let db = try SqliteDatabase.open(source: source, readAheadBytes: 512, cacheBytes: 0)
        source.failing = true
        XCTAssertThrowsError(try db.row("t", rowid: 1500))
        source.failing = false
        XCTAssertEqual(try db.row("t", rowid: 1500)?["a"], .text("row 1499 \(padding)"))
    }
}
