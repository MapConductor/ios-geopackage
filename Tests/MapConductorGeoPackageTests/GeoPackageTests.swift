import Foundation
import XCTest
import zlib
@testable import MapConductorGeoPackage

/**
 GeoPackage tile pyramids seen through the XYZ grid.

 The fixtures are written with SQLite to the table definitions of the
 GeoPackage standard (and the column spellings GDAL uses).

 js-sdk-core の `GeoPackage.test.mjs`、android-geopackage の `GeoPackageTest`
 と 1 対 1 で対応する。
 */
final class GeoPackageTests: XCTestCase {
    private let half = 20_037_508.342789244
    private var world: Double { 2 * half }

    private let schema = [
        """
        CREATE TABLE gpkg_spatial_ref_sys (srs_name TEXT NOT NULL, srs_id INTEGER NOT NULL PRIMARY KEY,
          organization TEXT NOT NULL, organization_coordsys_id INTEGER NOT NULL, definition TEXT NOT NULL, description TEXT)
        """,
        """
        INSERT INTO gpkg_spatial_ref_sys VALUES
          ('WGS 84 / Pseudo-Mercator', 3857, 'EPSG', 3857, 'PROJCS["WGS 84 / Pseudo-Mercator"]', NULL),
          ('WGS 84 geodetic', 4326, 'EPSG', 4326, 'GEOGCS["WGS 84"]', NULL),
          ('a custom id for web mercator', 99, 'NONE', 99,
           'PROJCS["Popular Visualisation CRS / Mercator",GEOGCS["WGS 84"]]', NULL)
        """,
        """
        CREATE TABLE gpkg_contents (table_name TEXT NOT NULL PRIMARY KEY, data_type TEXT NOT NULL,
          identifier TEXT UNIQUE, description TEXT DEFAULT '', last_change DATETIME NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
          min_x DOUBLE, min_y DOUBLE, max_x DOUBLE, max_y DOUBLE, srs_id INTEGER,
          CONSTRAINT fk_gc_r_srs_id FOREIGN KEY (srs_id) REFERENCES gpkg_spatial_ref_sys(srs_id))
        """,
        """
        CREATE TABLE gpkg_tile_matrix_set (table_name TEXT NOT NULL PRIMARY KEY, srs_id INTEGER NOT NULL,
          min_x DOUBLE NOT NULL, min_y DOUBLE NOT NULL, max_x DOUBLE NOT NULL, max_y DOUBLE NOT NULL)
        """,
        """
        CREATE TABLE gpkg_tile_matrix (table_name TEXT NOT NULL, zoom_level INTEGER NOT NULL,
          matrix_width INTEGER NOT NULL, matrix_height INTEGER NOT NULL, tile_width INTEGER NOT NULL,
          tile_height INTEGER NOT NULL, pixel_x_size DOUBLE NOT NULL, pixel_y_size DOUBLE NOT NULL,
          CONSTRAINT pk_ttm PRIMARY KEY (table_name, zoom_level))
        """,
    ]

    private func tileTable(_ fixture: SqliteFixture, _ name: String) throws {
        try fixture.exec("""
            CREATE TABLE "\(name)" (id INTEGER PRIMARY KEY AUTOINCREMENT, zoom_level INTEGER NOT NULL,
              tile_column INTEGER NOT NULL, tile_row INTEGER NOT NULL, tile_data BLOB NOT NULL,
              UNIQUE (zoom_level, tile_column, tile_row))
            """)
    }

    private func tiles(_ fixture: SqliteFixture, _ table: String, _ rows: [(Int, Int, Int, Data)]) throws {
        try fixture.insert(
            "INSERT INTO \"\(table)\" (zoom_level, tile_column, tile_row, tile_data) VALUES (?, ?, ?, ?)",
            rows.map { [.integer(Int64($0.0)), .integer(Int64($0.1)), .integer(Int64($0.2)), .blob($0.3)] }
        )
    }

    private func matrix(_ fixture: SqliteFixture, _ table: String, _ z: Int, _ width: Int64, _ tile: Int, _ pixel: Double) throws {
        try fixture.insert("INSERT INTO gpkg_tile_matrix VALUES (?, ?, ?, ?, ?, ?, ?, ?)", [[
            .text(table), .integer(Int64(z)), .integer(width), .integer(width),
            .integer(Int64(tile)), .integer(Int64(tile)), .real(pixel), .real(pixel),
        ]])
    }

    private func build(_ fill: (SqliteFixture) throws -> Void) throws -> GeoPackage {
        let fixture = try SqliteFixture(pageSize: 4096)
        defer { fixture.remove() }
        try fixture.exec("PRAGMA application_id = 1196444487")
        for statement in schema { try fixture.exec(statement) }
        try fill(fixture)
        return try GeoPackage.open(source: MemorySource(try fixture.bytes))
    }

    private func png(_ label: String) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(label.utf8)
    }

    private func text(_ data: Data?) -> String? {
        data.map { String(decoding: $0.dropFirst(8), as: UTF8.self) }
    }

    func testGoogleMapsCompatiblePyramidZoomColumnAndRowAreXyz() throws {
        let gp = try build { f in
            try f.exec("""
                INSERT INTO gpkg_contents (table_name, data_type, identifier, min_x, min_y, max_x, max_y, srs_id)
                VALUES ('world', 'tiles', 'world', 15540000, 4250000, 15600000, 4300000, 3857)
                """)
            try f.exec("INSERT INTO gpkg_tile_matrix_set VALUES ('world', 3857, \(-half), \(-half), \(half), \(half))")
            try tileTable(f, "world")
            var rows: [(Int, Int, Int, Data)] = []
            for z in 0 ... 3 {
                try matrix(f, "world", z, Int64(1 << z), 256, world / 256 / Double(1 << z))
                for x in 0 ..< (1 << z) {
                    for y in 0 ..< (1 << z) where (x + y) % 2 == 0 { rows.append((z, x, y, png("\(z)/\(x)/\(y)"))) }
                }
            }
            try tiles(f, "world", rows)
        }
        XCTAssertEqual(gp.tileTables().map(\.tableName), ["world"])
        let pyramid = try gp.tilePyramid("WORLD")
        XCTAssertEqual(pyramid.zooms, [0, 1, 2, 3])
        XCTAssertEqual(pyramid.format, .png)
        XCTAssertEqual(pyramid.tileSize, 256)
        // The data's extent from gpkg_contents, not the whole-world matrix set.
        XCTAssertTrue(pyramid.bounds.west > 139 && pyramid.bounds.east < 141, "\(pyramid.bounds)")
        for z in 0 ... 3 {
            for x in 0 ..< (1 << z) {
                for y in 0 ..< (1 << z) {
                    let tile = try pyramid.getTile(z: z, x: x, y: y)
                    if (x + y) % 2 == 0 { XCTAssertEqual(text(tile), "\(z)/\(x)/\(y)") } else { XCTAssertNil(tile) }
                }
            }
        }
        XCTAssertNil(try pyramid.getTile(z: 4, x: 0, y: 0))
        XCTAssertNil(try pyramid.getTile(z: 2, x: 9, y: 0))
    }

    func testPyramidFittedToItsDataOnlyTheLevelsOnTheXyzGridAtTheirOffset() throws {
        let gp = try build { f in
            // The set starts at XYZ column 5, row 3 of zoom 3 (span WORLD/8);
            // at zoom 1 that corner is not on a tile edge, so level 1 is left out.
            let span = world / 8
            let minX = -half + 5 * span
            let maxY = half - 3 * span
            try f.exec("INSERT INTO gpkg_contents (table_name, data_type, identifier, srs_id) VALUES ('fit', 'tiles', 'fit', 99)")
            try f.exec("INSERT INTO gpkg_tile_matrix_set VALUES ('fit', 99, \(minX), \(maxY - 2 * span), \(minX + 2 * span), \(maxY))")
            try tileTable(f, "fit")
            // GeoPackage zooms 0..2 are XYZ 2..4 here: the numbering is the file's own.
            try matrix(f, "fit", 0, 1, 512, 2 * span / 512)
            try matrix(f, "fit", 1, 2, 512, span / 512)
            try matrix(f, "fit", 2, 4, 512, span / 2 / 512)
            try tiles(f, "fit", [(0, 0, 0, png("g0")), (1, 1, 0, png("g1 1 0")), (2, 3, 2, png("g2 3 2"))])
        }
        let pyramid = try gp.tilePyramid()
        XCTAssertEqual(pyramid.zooms, [3, 4])
        XCTAssertEqual(pyramid.tileSize, 512)
        XCTAssertNil(try pyramid.getTile(z: 2, x: 2, y: 1))
        XCTAssertEqual(text(try pyramid.getTile(z: 3, x: 6, y: 3)), "g1 1 0")
        XCTAssertEqual(text(try pyramid.getTile(z: 4, x: 13, y: 8)), "g2 3 2")
        XCTAssertNil(try pyramid.getTile(z: 3, x: 4, y: 3))
    }

    func testVectorTilesComeBackAsPlainMvtGzipOrNot() throws {
        let mvt = Data([0x1A, 0x03, 0x78, 0x02, 0x01])
        let gp = try build { f in
            try f.exec("INSERT INTO gpkg_contents (table_name, data_type, identifier, srs_id) VALUES ('vt', 'vector-tiles', 'vt', 3857)")
            try f.exec("INSERT INTO gpkg_tile_matrix_set VALUES ('vt', 3857, \(-half), \(-half), \(half), \(half))")
            try tileTable(f, "vt")
            try matrix(f, "vt", 0, 1, 4096, world / 4096)
            try matrix(f, "vt", 1, 2, 4096, world / 8192)
            try tiles(f, "vt", [(0, 0, 0, try gzip(mvt)), (1, 1, 1, mvt)])
        }
        let pyramid = try gp.tilePyramid()
        XCTAssertEqual(pyramid.format, .mvt)
        XCTAssertEqual(try pyramid.getTile(z: 0, x: 0, y: 0), mvt)
        XCTAssertEqual(try pyramid.getTile(z: 1, x: 1, y: 1), mvt)
        XCTAssertThrowsError(try GeoPackageTileProvider(pyramid: pyramid))
    }

    func testTilesInAnotherProjectionAreRefusedByName() throws {
        let gp = try build { f in
            try f.exec("INSERT INTO gpkg_contents (table_name, data_type, identifier, srs_id) VALUES ('geo', 'tiles', 'geo', 4326)")
            try f.exec("INSERT INTO gpkg_tile_matrix_set VALUES ('geo', 4326, -180, -90, 180, 90)")
            try tileTable(f, "geo")
        }
        XCTAssertThrowsError(try gp.tilePyramid()) { error in
            XCTAssertTrue("\(error)".contains("EPSG:4326") && "\(error)".contains("only Web Mercator"), "\(error)")
        }
        XCTAssertThrowsError(try gp.tilePyramid("nope"))
    }

    func testSqliteFileWithoutTheGeoPackageTablesIsRefused() throws {
        let fixture = try SqliteFixture(pageSize: 4096)
        defer { fixture.remove() }
        try fixture.exec("CREATE TABLE t (a)")
        XCTAssertThrowsError(try GeoPackage.open(source: MemorySource(try fixture.bytes))) { error in
            XCTAssertTrue("\(error)".contains("not a GeoPackage"))
        }
    }

    /**
     Real GeoPackages written by GDAL, when given:
     `TEST_RUNNER_GEOPACKAGE_FIXTURE=<dir of .gpkg files> xcodebuild test …`.
     Every tile the pyramid serves must be the blob SQLite has at that spot.
     */
    func testRealGeoPackagesMatchSqliteAtEveryTile() throws {
        guard let dir = ProcessInfo.processInfo.environment["GEOPACKAGE_FIXTURE"], !dir.isEmpty else {
            throw XCTSkip("set GEOPACKAGE_FIXTURE to run")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".gpkg") }.sorted()
        XCTAssertFalse(files.isEmpty)
        for name in files {
            let path = (dir as NSString).appendingPathComponent(name)
            let gp = try GeoPackage.open(path)
            defer { gp.close() }
            let pyramid: GeoPackageTilePyramid
            do {
                pyramid = try gp.tilePyramid()
            } catch {
                print("\(name): \(error)")
                continue
            }
            let check = try SqliteFixture(existing: URL(fileURLWithPath: path))
            var served = 0
            for z in pyramid.zooms {
                let rows = try check.query(
                    "SELECT tile_column, tile_row, tile_data FROM \"\(pyramid.content.tableName)\" WHERE zoom_level = ?",
                    [.integer(Int64(z))]
                )
                for row in rows {
                    guard case .integer(let x)? = row["tile_column"], case .integer(let y)? = row["tile_row"] else { continue }
                    XCTAssertEqual(try pyramid.getTile(z: z, x: Int(x), y: Int(y)), row["tile_data"]?.data, "\(name) \(z)/\(x)/\(y)")
                    served += 1
                }
            }
            print("\(name): \(pyramid.format), zooms \(pyramid.zooms), \(served) tiles match")
        }
    }

    private func gzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { throw GeoPackageError("deflateInit2 failed") }
        defer { deflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 1024)
        var source = [UInt8](input)
        let count = source.withUnsafeMutableBufferPointer { inBuffer -> Int in
            output.withUnsafeMutableBufferPointer { outBuffer -> Int in
                stream.next_in = inBuffer.baseAddress
                stream.avail_in = uInt(inBuffer.count)
                stream.next_out = outBuffer.baseAddress
                stream.avail_out = uInt(outBuffer.count)
                deflate(&stream, Z_FINISH)
                return outBuffer.count - Int(stream.avail_out)
            }
        }
        return Data(output.prefix(count))
    }
}
