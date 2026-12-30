import Foundation
import XCTest
@testable import MapConductorGeoPackage

/**
 GeoPackage feature tables: geometry blobs, the R-tree, reading by area, and
 the vector tiles cut from them.

 The fixtures are written with the platform's SQLite, R-tree included
 (SQLite's own rtree module, as GDAL and every other writer use it), and what
 the reader finds is compared with what SQLite finds. The geometry blobs are
 written here to the standard's layout, both byte orders, every envelope kind.

 js-sdk-core の `GeoPackageFeatures.test.mjs`、android-geopackage の
 `GeoPackageFeaturesTest` と 1 対 1 で対応する。
 */
final class GeoPackageFeaturesTests: XCTestCase {
    private let radius = 6_378_137.0

    /// mulberry32, as the web test seeds its data: the same rows on every platform.
    private func mulberry32(_ seed: UInt32) -> () -> Double {
        var s = seed
        return {
            s = s &+ 0x6d2b_79f5
            var t = s
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }
    }

    private func p(_ x: Double, _ y: Double) -> GeoPackagePosition { GeoPackagePosition(x, y) }

    /// WKB for a geometry, with `extra` dimensions (Z, M) written as 0.
    private func wkb(_ geometry: GeoPackageGeometry, little: Bool = true, extra: Int = 0, ewkb: Bool = false) -> Data {
        var out = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: little ? v.littleEndian : v.bigEndian) { out.append(contentsOf: $0) } }
        func f64(_ v: Double) {
            let bits = v.bitPattern
            withUnsafeBytes(of: little ? bits.littleEndian : bits.bigEndian) { out.append(contentsOf: $0) }
        }
        func pos(_ position: GeoPackagePosition) {
            f64(position.x)
            f64(position.y)
            for _ in 0 ..< extra { f64(0) }
        }
        func write(_ g: GeoPackageGeometry) {
            out.append(little ? 1 : 0)
            var code: UInt32
            switch g {
            case .point: code = 1
            case .lineString: code = 2
            case .polygon: code = 3
            case .multiPoint: code = 4
            case .multiLineString: code = 5
            case .multiPolygon: code = 6
            case .geometryCollection: code = 7
            }
            if ewkb {
                code |= (extra >= 1 ? 0x8000_0000 : 0) | (extra >= 2 ? 0x4000_0000 : 0)
            } else {
                code += extra == 1 ? 1000 : extra == 2 ? 3000 : 0
            }
            u32(code)
            switch g {
            case .point(let c): pos(c)
            case .lineString(let cs):
                u32(UInt32(cs.count))
                cs.forEach(pos)
            case .polygon(let rings):
                u32(UInt32(rings.count))
                for ring in rings {
                    u32(UInt32(ring.count))
                    ring.forEach(pos)
                }
            case .multiPoint(let cs):
                u32(UInt32(cs.count))
                cs.forEach { write(.point($0)) }
            case .multiLineString(let ls):
                u32(UInt32(ls.count))
                ls.forEach { write(.lineString($0)) }
            case .multiPolygon(let ps):
                u32(UInt32(ps.count))
                ps.forEach { write(.polygon($0)) }
            case .geometryCollection(let parts):
                u32(UInt32(parts.count))
                parts.forEach(write)
            }
        }
        write(geometry)
        return out
    }

    /// A GeoPackage geometry blob: header, envelope of `envelopeKind`, WKB.
    private func gpb(
        _ geometry: GeoPackageGeometry?,
        srsId: Int32 = 4326,
        envelopeKind: Int = 1,
        littleHeader: Bool = true,
        empty: Bool = false,
        little: Bool = true,
        extra: Int = 0,
        ewkb: Bool = false
    ) -> Data {
        let doubles = [0, 4, 6, 6, 8][envelopeKind]
        var header = Data([0x47, 0x50, 0, UInt8((littleHeader ? 1 : 0) | (envelopeKind << 1) | (empty ? 0x10 : 0))])
        withUnsafeBytes(of: littleHeader ? srsId.littleEndian : srsId.bigEndian) { header.append(contentsOf: $0) }
        if envelopeKind > 0, let geometry, let e = geometry.envelope() {
            for v in [e.minX, e.maxX, e.minY, e.maxY, 0, 0, 0, 0].prefix(doubles) {
                withUnsafeBytes(of: littleHeader ? v.bitPattern.littleEndian : v.bitPattern.bigEndian) {
                    header.append(contentsOf: $0)
                }
            }
        }
        let body = empty
            ? wkb(.point(p(.nan, .nan)), little: little, extra: extra, ewkb: ewkb)
            : wkb(geometry!, little: little, extra: extra, ewkb: ewkb)
        return header + body
    }

    private let schema = [
        """
        CREATE TABLE gpkg_spatial_ref_sys (srs_name TEXT NOT NULL, srs_id INTEGER NOT NULL PRIMARY KEY,
          organization TEXT NOT NULL, organization_coordsys_id INTEGER NOT NULL, definition TEXT NOT NULL, description TEXT)
        """,
        """
        INSERT INTO gpkg_spatial_ref_sys VALUES
          ('WGS 84 / Pseudo-Mercator', 3857, 'EPSG', 3857, 'PROJCS["WGS 84 / Pseudo-Mercator"]', NULL),
          ('WGS 84 geodetic', 4326, 'EPSG', 4326, 'GEOGCS["WGS 84"]', NULL),
          ('JGD2011 / Japan Plane Rectangular CS IX', 6677, 'EPSG', 6677, 'PROJCS["JGD2011 / Japan Plane Rectangular CS IX"]', NULL),
          ('Undefined geographic SRS', 0, 'NONE', 0, 'undefined', NULL)
        """,
        """
        CREATE TABLE gpkg_contents (table_name TEXT NOT NULL PRIMARY KEY, data_type TEXT NOT NULL,
          identifier TEXT UNIQUE, description TEXT DEFAULT '', last_change DATETIME NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
          min_x DOUBLE, min_y DOUBLE, max_x DOUBLE, max_y DOUBLE, srs_id INTEGER)
        """,
        """
        CREATE TABLE gpkg_geometry_columns (table_name TEXT NOT NULL, column_name TEXT NOT NULL,
          geometry_type_name TEXT NOT NULL, srs_id INTEGER NOT NULL, z TINYINT NOT NULL, m TINYINT NOT NULL,
          CONSTRAINT pk_geom_cols PRIMARY KEY (table_name, column_name))
        """,
    ]

    private struct Row {
        var geometry: GeoPackageGeometry?
        var blob: Data?
        var name: String?
        var score: Double?
        var n: Int64?
        var big: Int64?
        var flag: Int64?
        var raw: Data?
    }

    /**
     A feature table as GDAL writes one: `fid`, a geometry column, attributes,
     and (with `index`) the R-tree with the triggers' contents written directly.
     */
    private func featureTable(
        _ db: SqliteFixture,
        _ name: String,
        _ rows: [Row],
        srsId: Int = 4326,
        column: String = "geom",
        type: String = "GEOMETRY",
        index: Bool = true,
        bounds: [Double]? = nil
    ) throws {
        try db.exec("""
        CREATE TABLE "\(name)" (fid INTEGER PRIMARY KEY AUTOINCREMENT, "\(column)" BLOB, name TEXT,
          score REAL, n INTEGER, big INTEGER, flag BOOLEAN, raw BLOB)
        """)
        func value<T>(_ v: T?, _ wrap: (T) -> SqliteValue) -> SqliteValue { v.map(wrap) ?? .null }
        try db.insert(
            "INSERT INTO \"\(name)\" (\"\(column)\", name, score, n, big, flag, raw) VALUES (?, ?, ?, ?, ?, ?, ?)",
            rows.map { row in
                [
                    value(row.blob, SqliteValue.blob), value(row.name, SqliteValue.text), value(row.score, SqliteValue.real),
                    value(row.n, SqliteValue.integer), value(row.big, SqliteValue.integer),
                    value(row.flag, SqliteValue.integer), value(row.raw, SqliteValue.blob),
                ]
            }
        )
        try db.insert(
            "INSERT INTO gpkg_contents (table_name, data_type, identifier, min_x, min_y, max_x, max_y, srs_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            [[.text(name), .text("features"), .text(name)] + (0 ..< 4).map { i in bounds.map { .real($0[i]) } ?? .null }
                + [.integer(Int64(srsId))]]
        )
        try db.exec("INSERT INTO gpkg_geometry_columns VALUES ('\(name)', '\(column)', '\(type)', \(srsId), 0, 0)")
        guard index else { return }
        try db.exec("CREATE VIRTUAL TABLE \"rtree_\(name)_\(column)\" USING rtree(id, minx, maxx, miny, maxy)")
        let boxes: [[SqliteValue]] = rows.enumerated().compactMap { i, row in
            guard let e = row.geometry?.envelope() else { return nil }
            return [.integer(Int64(i + 1)), .real(e.minX), .real(e.maxX), .real(e.minY), .real(e.maxY)]
        }
        try db.insert("INSERT INTO \"rtree_\(name)_\(column)\" VALUES (?, ?, ?, ?, ?)", boxes)
    }

    private func build(pageSize: Int = 4096, _ fill: (SqliteFixture) throws -> Void) throws -> SqliteFixture {
        let db = try SqliteFixture(pageSize: pageSize)
        try db.exec("PRAGMA application_id = 1196444487")
        for sql in schema { try db.exec(sql) }
        try fill(db)
        return db
    }

    private func open(_ fixture: SqliteFixture) throws -> GeoPackage {
        try GeoPackage.open(source: MemorySource(try fixture.bytes))
    }

    func testEveryGeometryTypeBothByteOrdersZAndMEveryEnvelopeKind() throws {
        let geometries: [GeoPackageGeometry] = [
            .point(p(139.7, 35.6)),
            .lineString([p(0, 0), p(1, 1), p(2, 0)]),
            .polygon([[p(0, 0), p(4, 0), p(4, 4), p(0, 4), p(0, 0)], [p(1, 1), p(1, 2), p(2, 2), p(1, 1)]]),
            .multiPoint([p(1, 2), p(3, 4)]),
            .multiLineString([[p(0, 0), p(1, 1)], [p(2, 2), p(3, 3), p(4, 2)]]),
            .multiPolygon([[[p(0, 0), p(1, 0), p(1, 1), p(0, 0)]], [[p(5, 5), p(6, 5), p(6, 6), p(5, 5)]]]),
            .geometryCollection([.point(p(9, 9)), .lineString([p(0, 0), p(-1, -1)])]),
        ]
        for geometry in geometries {
            for little in [true, false] {
                for extra in 0 ... 2 {
                    for ewkb in [false, true] {
                        for envelopeKind in 0 ... 4 {
                            let blob = gpb(
                                geometry, srsId: 3857, envelopeKind: envelopeKind, littleHeader: !little,
                                little: little, extra: extra, ewkb: ewkb
                            )
                            let decoded = try GeoPackageGeometry.decode(blob)
                            XCTAssertEqual(decoded.geometry, geometry, "\(geometry) \(little) \(extra) \(ewkb) \(envelopeKind)")
                            XCTAssertEqual(decoded.srsId, 3857)
                            XCTAssertEqual(decoded.envelope, geometry.envelope())
                        }
                    }
                }
            }
        }
        XCTAssertNil(try GeoPackageGeometry.decode(gpb(nil, envelopeKind: 0, empty: true)).geometry)
        // A curve, and something that is not a GeoPackage geometry at all.
        var curve = gpb(.point(p(0, 0)), envelopeKind: 0)
        curve.replaceSubrange(9 ..< 13, with: [8, 0, 0, 0])
        XCTAssertThrowsError(try GeoPackageGeometry.decode(curve)) { XCTAssertTrue("\($0)".contains("curve")) }
        XCTAssertThrowsError(try GeoPackageGeometry.decode(Data([1, 2, 3, 4, 5, 6, 7, 8, 9]))) {
            XCTAssertTrue("\($0)".contains("GP header"))
        }
    }

    func testTheRTreeFindsExactlyWhatSqliteFindsThroughADeepTree() throws {
        let next = mulberry32(11)
        var rows: [Row] = []
        for i in 0 ..< 4000 {
            let x = next() * 2 - 1
            let y = next() * 2 - 1
            let w = next() * 0.05
            let geometry: GeoPackageGeometry = next() < 0.5
                ? .point(p(x, y))
                : .lineString([p(x, y), p(x + w, y + w * next())])
            rows.append(Row(geometry: geometry, blob: gpb(geometry), name: "f\(i)"))
        }
        // 1 KiB pages: a node holds about 40 boxes, so the tree is three levels deep.
        let fixture = try build(pageSize: 1024) { try featureTable($0, "things", rows) }
        defer { fixture.remove() }
        let table = try open(fixture).featureTable("things")
        let index = try XCTUnwrap(table.spatialIndex)
        XCTAssertGreaterThanOrEqual(index.depth, 2)
        // The guess from the root is good to an order of magnitude.
        XCTAssertTrue((401 ... 39999).contains(table.estimatedCount!), "\(table.estimatedCount!)")
        for _ in 0 ..< 200 {
            let minX = next() * 2 - 1
            let minY = next() * 2 - 1
            let size = next() * next() * 0.5
            let box = GeoPackageEnvelope(minX: minX, maxX: minX + size, minY: minY, maxY: minY + size)
            let got = try index.search(box).sorted()
            let want = try fixture.query(
                "SELECT id FROM rtree_things_geom WHERE maxx >= ? AND minx <= ? AND maxy >= ? AND miny <= ? ORDER BY id",
                [.real(box.minX), .real(box.maxX), .real(box.minY), .real(box.maxY)]
            ).map { $0["id"]!.int64! }
            XCTAssertEqual(got, want, "\(box)")
        }
    }

    func testFeaturesByAreaWithAndWithoutAnIndexWebMercatorInDegreesAttributes() throws {
        let next = mulberry32(5)
        var rows4326: [Row] = []
        var rows3857: [Row] = []
        let big: Int64 = 1 << 60
        for i in 0 ..< 600 {
            let lon = 139 + next()
            let lat = 35 + next()
            let geometry = GeoPackageGeometry.point(p(lon, lat))
            var row = Row(name: "n\(i)", score: next(), n: -Int64(i), big: big + Int64(i), flag: Int64(i % 2), raw: Data([1]))
            row.geometry = geometry
            row.blob = gpb(geometry)
            rows4326.append(row)
            let mercator = GeoPackageGeometry.point(p(lon * .pi * radius / 180, radius * log(tan(.pi / 4 + lat * .pi / 360))))
            row.geometry = mercator
            row.blob = gpb(mercator, srsId: 3857)
            rows3857.append(row)
        }
        let fixture = try build { db in
            try featureTable(db, "indexed", rows4326, type: "POINT", bounds: [139, 35, 140, 36])
            try featureTable(db, "plain", rows4326, index: false)
            try featureTable(db, "mercator", rows3857, srsId: 3857)
            try featureTable(db, "grid", [], srsId: 6677)
            try featureTable(db, "undefined", Array(rows4326.prefix(3)), srsId: 0, index: false)
        }
        defer { fixture.remove() }
        let gp = try open(fixture)
        XCTAssertEqual(gp.featureTables().map(\.tableName), ["indexed", "plain", "mercator", "grid", "undefined"])
        let indexed = try gp.featureTable("INDEXED")
        let plain = try gp.featureTable("plain")
        let mercator = try gp.featureTable("mercator")
        XCTAssertNil(plain.spatialIndex)
        XCTAssertEqual(indexed.bounds, GeoPackageLonLatBounds(west: 139, south: 35, east: 140, north: 36))
        XCTAssertEqual(indexed.attributeColumns.map(\.name), ["name", "score", "n", "big", "flag", "raw"])
        XCTAssertThrowsError(try gp.featureTable("grid")) {
            XCTAssertTrue("\($0)".contains("Plane Rectangular CS IX (EPSG:6677)"))
        }
        XCTAssertEqual(try gp.featureTable("undefined").features().count, 3)

        for _ in 0 ..< 40 {
            let west = 139 + next() * 0.9
            let south = 35 + next() * 0.9
            let area = GeoPackageLonLatBounds(west: west, south: south, east: west + next() * 0.2, north: south + next() * 0.2)
            let want = rows4326.enumerated().compactMap { k, row -> Int64? in
                guard case .point(let c) = row.geometry else { return nil }
                return c.x >= area.west && c.x <= area.east && c.y >= area.south && c.y <= area.north ? Int64(k + 1) : nil
            }
            XCTAssertEqual(try indexed.features(in: area).map(\.id), want)
            XCTAssertEqual(try plain.features(in: area).map(\.id), want)
            let fromMercator = try mercator.features(in: area)
            // Rounding at the box's edge may move a point across it; nothing else may differ.
            XCTAssertLessThanOrEqual(abs(fromMercator.count - want.count), 1)
            for feature in fromMercator {
                guard case .point(let c) = rows4326[Int(feature.id - 1)].geometry,
                      case .point(let got) = feature.geometry else { return XCTFail("not a point") }
                XCTAssertLessThan(abs(got.x - c.x), 1e-9)
                XCTAssertLessThan(abs(got.y - c.y), 1e-9)
            }
        }
        let first = try XCTUnwrap(try indexed.features(in: GeoPackageLonLatBounds(west: 139, south: 35, east: 140, north: 36)).first)
        XCTAssertEqual(first.properties.map(\.name), ["name", "score", "n", "big", "flag"])
        XCTAssertEqual(first.properties.map(\.value), [
            .text("n0"), .real(rows4326[0].score!), .integer(0), .text(String(Int64(1) << 60)), .boolean(false),
        ])
    }

    /// A small MVT reader, enough to check what was written: layers, features, decoded commands.
    private struct MvtLayer {
        var name = ""
        var version: UInt64 = 0
        var extent: UInt64 = 4096
        var features: [MvtFeature] = []
    }

    private struct MvtFeature {
        var id: UInt64?
        var type: UInt64 = 0
        var properties: [String: String] = [:]
        var rings: [[[Int64]]] = []
    }

    private enum Field {
        case varint(UInt64)
        case fixed64(Double)
        case bytes([UInt8])
    }

    private func readMvt(_ data: Data) -> [String: MvtLayer] {
        func fields(_ bytes: [UInt8]) -> [(Int, Field)] {
            var at = 0
            func varint() -> UInt64 {
                var result: UInt64 = 0
                var shift: UInt64 = 0
                while true {
                    let b = UInt64(bytes[at])
                    at += 1
                    result |= (b & 0x7f) << shift
                    if b < 0x80 { return result }
                    shift += 7
                }
            }
            var out: [(Int, Field)] = []
            while at < bytes.count {
                let key = varint()
                let field = Int(key / 8)
                switch key % 8 {
                case 0: out.append((field, .varint(varint())))
                case 1:
                    var bits: UInt64 = 0
                    for i in 0 ..< 8 { bits |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }
                    at += 8
                    out.append((field, .fixed64(Double(bitPattern: bits))))
                case 2:
                    let n = Int(varint())
                    out.append((field, .bytes(Array(bytes[at ..< at + n]))))
                    at += n
                default: fatalError("wire \(key % 8)")
                }
            }
            return out
        }
        func packed(_ bytes: [UInt8]) -> [UInt64] {
            var at = 0
            var out: [UInt64] = []
            while at < bytes.count {
                var result: UInt64 = 0
                var shift: UInt64 = 0
                while true {
                    let b = UInt64(bytes[at])
                    at += 1
                    result |= (b & 0x7f) << shift
                    if b < 0x80 { break }
                    shift += 7
                }
                out.append(result)
            }
            return out
        }
        func unzig(_ n: UInt64) -> Int64 { n % 2 == 0 ? Int64(n / 2) : -Int64((n + 1) / 2) }
        var layers: [String: MvtLayer] = [:]
        for (field, value) in fields([UInt8](data)) {
            guard field == 3, case .bytes(let body) = value else { continue }
            var layer = MvtLayer()
            var keys: [String] = []
            var values: [String] = []
            var raws: [[UInt8]] = []
            for (f, v) in fields(body) {
                switch (f, v) {
                case (1, .bytes(let b)): layer.name = String(decoding: b, as: UTF8.self)
                case (2, .bytes(let b)): raws.append(b)
                case (3, .bytes(let b)): keys.append(String(decoding: b, as: UTF8.self))
                case (4, .bytes(let b)):
                    let (vf, vv) = fields(b)[0]
                    switch (vf, vv) {
                    case (1, .bytes(let s)): values.append(String(decoding: s, as: UTF8.self))
                    case (6, .varint(let n)): values.append(String(unzig(n)))
                    case (7, .varint(let n)): values.append(n == 1 ? "true" : "false")
                    case (_, .varint(let n)): values.append(String(n))
                    case (_, .fixed64(let d)): values.append(String(d))
                    default: values.append("?")
                    }
                case (5, .varint(let n)): layer.extent = n
                case (15, .varint(let n)): layer.version = n
                default: break
                }
            }
            for raw in raws {
                var feature = MvtFeature()
                var tags: [UInt64] = []
                var commands: [UInt64] = []
                for (f, v) in fields(raw) {
                    switch (f, v) {
                    case (1, .varint(let n)): feature.id = n
                    case (2, .bytes(let b)): tags = packed(b)
                    case (3, .varint(let n)): feature.type = n
                    case (4, .bytes(let b)): commands = packed(b)
                    default: break
                    }
                }
                for i in stride(from: 0, to: tags.count, by: 2) {
                    feature.properties[keys[Int(tags[i])]] = values[Int(tags[i + 1])]
                }
                var x: Int64 = 0
                var y: Int64 = 0
                var i = 0
                while i < commands.count {
                    let command = commands[i] & 7
                    let count = Int(commands[i] >> 3)
                    i += 1
                    if command == 7 { continue }
                    for _ in 0 ..< count {
                        x += unzig(commands[i])
                        y += unzig(commands[i + 1])
                        i += 2
                        if command == 1 { feature.rings.append([]) }
                        feature.rings[feature.rings.count - 1].append([x, y])
                    }
                }
                layer.features.append(feature)
            }
            layers[layer.name] = layer
        }
        return layers
    }

    private func ringArea(_ ring: [[Int64]]) -> Double {
        var sum = 0.0
        for i in ring.indices {
            let a = ring[i]
            let b = ring[(i + 1) % ring.count]
            sum += Double(a[0]) * Double(b[1]) - Double(b[0]) * Double(a[1])
        }
        return sum / 2
    }

    func testVectorTilesClippedWoundSimplifiedOneLayerPerTableOnlyTheLayersAskedFor() throws {
        // One z10 tile around Tokyo, and geometry made to cross its edges.
        let z = 10
        let x = 909
        let y = 403
        let n = pow(2.0, Double(z))
        func at(_ fx: Double, _ fy: Double) -> GeoPackagePosition {
            p((Double(x) + fx) / n * 360 - 180, atan(sinh(.pi * (1 - 2 * (Double(y) + fy) / n))) * 180 / .pi)
        }
        // The two windings: the tiler has to make shells positive and holes
        // negative in tile units whichever way the file wound them.
        func square(_ a: Double, _ b: Double) -> [GeoPackagePosition] { [at(a, a), at(a, b), at(b, b), at(b, a), at(a, a)] }
        func otherWay(_ a: Double, _ b: Double) -> [GeoPackagePosition] { [at(a, a), at(b, a), at(b, b), at(a, b), at(a, a)] }
        let lines: [GeoPackageGeometry] = [
            .lineString([at(-0.5, 0.5), at(1.5, 0.5)]),
            // In and out of the tile twice.
            .lineString([at(0.5, -0.5), at(0.5, 0.5), at(0.5, 1.5), at(0.6, 1.5), at(0.6, 0.5), at(0.6, -0.5)]),
            // Nowhere near.
            .lineString([at(3, 3), at(4, 4)]),
            // A dense line that simplifies to its ends.
            .lineString((0 ..< 200).map { at(0.1 + Double($0) * 0.004, 0.25) }),
        ]
        let polygons: [GeoPackageGeometry] = [
            // Bigger than the tile, with a hole wound the same way as its shell.
            .polygon([square(-1, 2), square(0.25, 0.75)]),
            // Wound the other way.
            .polygon([otherWay(0.1, 0.2)]),
            // Collapses to nothing at this zoom.
            .polygon([[at(0.5, 0.5), at(0.50001, 0.5), at(0.50001, 0.50001), at(0.5, 0.5)]]),
        ]
        let points: [GeoPackageGeometry] = [
            .point(at(0.5, 0.5)),
            .point(at(1.01, 0.5)), // in the buffer
            .point(at(1.5, 0.5)), // out
            .multiPoint([at(0.2, 0.2), at(5, 5)]),
        ]
        func rowsOf(_ gs: [GeoPackageGeometry]) -> [Row] {
            gs.enumerated().map { i, g in Row(geometry: g, blob: gpb(g), name: "g\(i)", score: 0.5, n: Int64(i), flag: 1) }
        }
        let fixture = try build { db in
            try featureTable(db, "lines", rowsOf(lines))
            try featureTable(db, "polygons", rowsOf(polygons))
            try featureTable(db, "points", rowsOf(points))
            try featureTable(db, "grid", [], srsId: 6677)
        }
        defer { fixture.remove() }
        let tiles = try GeoPackageVectorTiles.open(try open(fixture))
        XCTAssertEqual(tiles.layerNames, ["lines", "polygons", "points"])
        XCTAssertEqual(tiles.skipped.map(\.tableName), ["grid"])
        XCTAssertEqual(tiles.minZoom, 0)
        let layers = readMvt(try tiles.tile(z: z, x: x, y: y))
        XCTAssertEqual(layers.keys.sorted(), ["lines", "points", "polygons"])
        for layer in layers.values {
            XCTAssertEqual(layer.version, 2)
            XCTAssertEqual(layer.extent, 4096)
        }

        let lineFeatures = layers["lines"]!.features
        XCTAssertEqual(lineFeatures.map(\.id), [1, 2, 4])
        XCTAssertEqual(lineFeatures[0].rings, [[[-256, 2048], [4352, 2048]]])
        // Straight, so simplified to its ends.
        XCTAssertEqual(lineFeatures[1].rings, [[[2048, -256], [2048, 4352]], [[2458, 4352], [2458, -256]]])
        XCTAssertEqual(lineFeatures[2].rings, [[[410, 1024], [3670, 1024]]])
        XCTAssertEqual(lineFeatures[0].properties, ["name": "g0", "score": "0.5", "n": "0", "flag": "true"])

        let polygonFeatures = layers["polygons"]!.features
        XCTAssertEqual(polygonFeatures.count, 2)
        XCTAssertEqual(polygonFeatures[0].type, 3)
        // The shell cut to the buffer, positive; the hole negative.
        XCTAssertEqual(ringArea(polygonFeatures[0].rings[0]), pow(4096 + 512, 2))
        XCTAssertEqual(ringArea(polygonFeatures[0].rings[1]), -pow(2048, 2))
        XCTAssertGreaterThan(ringArea(polygonFeatures[1].rings[0]), 0)

        XCTAssertEqual(layers["points"]!.features.map(\.id), [1, 2, 4])
        XCTAssertEqual(layers["points"]!.features.map(\.rings), [[[[2048, 2048]]], [[[4137, 2048]]], [[[819, 819]]]])

        // Only the layers asked for; a tile with nothing is empty.
        XCTAssertEqual(Array(readMvt(try tiles.tile(z: z, x: x, y: y, layers: ["POINTS"])).keys), ["points"])
        XCTAssertEqual(try tiles.tile(z: z, x: x + 10, y: y).count, 0)
    }

    func testADenseTableIsLeftOutOfZoomsWhereATileWouldNeedTooManyOfItsRows() throws {
        let next = mulberry32(3)
        let rows = (0 ..< 20000).map { _ -> Row in
            let geometry = GeoPackageGeometry.point(p(139 + next() * 0.01, 35 + next() * 0.01))
            return Row(geometry: geometry, blob: gpb(geometry))
        }
        let fixture = try build { db in
            try featureTable(db, "dense", rows, bounds: [139, 35, 139.01, 35.01])
            try db.exec("CREATE TABLE gpkg_ogr_contents (table_name TEXT NOT NULL PRIMARY KEY, feature_count INTEGER DEFAULT NULL)")
            try db.exec("INSERT INTO gpkg_ogr_contents VALUES ('dense', 20000)")
        }
        defer { fixture.remove() }
        let tiles = try GeoPackageVectorTiles.open(try open(fixture))
        XCTAssertEqual(tiles.tables[0].estimatedCount, 20000)
        // 0.01° is about a z15 tile: 20000 points fit 16384 a tile once they span two.
        let min = try XCTUnwrap(tiles.minZoom(of: "dense"))
        XCTAssertTrue((14 ... 16).contains(min), "\(min)")
        func tileOf(_ zoom: Int) -> (Int, Int, Int) {
            let r = 35.005 * Double.pi / 180
            let n = pow(2.0, Double(zoom))
            return (zoom, Int(((139.005 + 180) / 360 * n).rounded(.down)), Int(((1 - log(tan(r) + 1 / cos(r)) / .pi) / 2 * n).rounded(.down)))
        }
        let below = tileOf(min - 1)
        let at = tileOf(min)
        XCTAssertEqual(try tiles.tile(z: below.0, x: below.1, y: below.2).count, 0)
        XCTAssertGreaterThan(try tiles.tile(z: at.0, x: at.1, y: at.2).count, 0)
    }

    func testAFailedReadIsThrownNotTakenForAnEmptyTile() throws {
        // Not on the web: android-geopackage has the same test.
        let geometry = GeoPackageGeometry.point(p(139.7671, 35.6812))
        // Rows elsewhere first, with bulk, so the one the tile needs is on a
        // page nothing before the tile has read.
        let far = GeoPackageGeometry.point(p(0, 0))
        let filler = (0 ..< 50).map { _ in Row(geometry: far, blob: gpb(far), raw: Data(count: 2048)) }
        let fixture = try build { try featureTable($0, "spots", filler + [Row(geometry: geometry, blob: gpb(geometry))]) }
        defer { fixture.remove() }
        let source = MemorySource(try fixture.bytes)
        let tiles = try GeoPackageVectorTiles.open(try GeoPackage.open(source: source, readAheadBytes: 1024, cacheBytes: 0))
        source.failing = true
        XCTAssertThrowsError(try tiles.tile(z: 16, x: 58211, y: 25806))
        source.failing = false
        XCTAssertGreaterThan(try tiles.tile(z: 16, x: 58211, y: 25806).count, 0)
    }

    func testAClickWhatItHitsOnScreenAndTheFeaturesAtAPoint() throws {
        // Zoom 16 near Tokyo: 1 px is about 0.0000215 degrees of longitude.
        let z = 16.0
        let px = 360 / (256 * pow(2, z))
        func square(_ x: Double, _ y: Double, _ d: Double) -> [GeoPackagePosition] {
            [p(x - d, y - d), p(x + d, y - d), p(x + d, y + d), p(x - d, y + d), p(x - d, y - d)]
        }
        func hit(_ g: GeoPackageGeometry, _ lon: Double, _ lat: Double, _ zoom: Double = z) -> Bool {
            geoPackageGeometryHit(g, longitude: lon, latitude: lat, zoom: zoom, tolerancePx: 8)
        }
        let polygon = GeoPackageGeometry.polygon([square(139.7, 35.68, 0.001), square(139.7, 35.68, 0.0003)])
        let line = GeoPackageGeometry.lineString([p(139.71, 35.68), p(139.712, 35.68)])
        let point = GeoPackageGeometry.point(p(139.72, 35.68))
        // Inside the polygon, not in its hole; near the outline counts, from outside too.
        XCTAssertTrue(hit(polygon, 139.7006, 35.68))
        XCTAssertFalse(hit(polygon, 139.7, 35.68))
        XCTAssertTrue(hit(polygon, 139.701 + 5 * px, 35.68))
        XCTAssertFalse(hit(polygon, 139.701 + 12 * px, 35.68))
        // Lines and points: within the tolerance, in screen pixels.
        XCTAssertTrue(hit(line, 139.711, 35.68 + 6 * px * 0.81))
        XCTAssertFalse(hit(line, 139.711, 35.68 + 12 * px))
        XCTAssertTrue(hit(point, 139.72 + 7 * px, 35.68))
        XCTAssertFalse(hit(point, 139.72 + 9 * px, 35.68))
        // The same distance in degrees is further on screen at a higher zoom.
        XCTAssertFalse(hit(point, 139.72 + 7 * px, 35.68, z + 1))
        XCTAssertTrue(hit(.geometryCollection([line, point]), 139.72, 35.68))
        let box = geoPackageClickBox(longitude: 139.72, latitude: 35.68, zoom: z, tolerancePx: 8)
        XCTAssertTrue(abs(box.east - box.west - 16 * px) < 1e-12 && box.north > 35.68 && box.south < 35.68, "\(box)")

        let rows = [polygon, line, point, .point(p(139.72 + 3 * px, 35.68))].enumerated().map { i, geometry in
            Row(geometry: geometry, blob: gpb(geometry), name: "f\(i + 1)")
        }
        let fixture = try build { db in
            try featureTable(db, "indexed", rows)
            try featureTable(db, "plain", rows, index: false)
        }
        defer { fixture.remove() }
        let gp = try open(fixture)
        for name in ["indexed", "plain"] {
            let table = try gp.featureTable(name)
            func at(_ lon: Double, _ lat: Double) throws -> [GeoPackageFeature] {
                try table.featuresAt(longitude: lon, latitude: lat, zoom: z, tolerancePx: 8)
            }
            XCTAssertEqual(try at(139.7006, 35.68).map { $0["name"] }, [.text("f1")], name)
            XCTAssertEqual(try at(139.7, 35.68).map(\.id), [], name)
            // Two points close together: both, in row order (the last is drawn on top).
            XCTAssertEqual(try at(139.72 + px, 35.68).map(\.id), [3, 4], name)
            XCTAssertEqual(try at(139.711, 35.68).map(\.id), [2], name)
        }
    }

    /// Real GeoPackages, when given: TEST_RUNNER_GEOPACKAGE_FIXTURE=<dir>
    func testRealGeoPackagesEveryRTreeSearchAgreesWithSqlite() throws {
        let dir = ProcessInfo.processInfo.environment["GEOPACKAGE_FIXTURE"] ?? ""
        try XCTSkipIf(dir.isEmpty, "set TEST_RUNNER_GEOPACKAGE_FIXTURE to a directory of .gpkg files")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".gpkg") }.sorted()
        for file in files {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(file)
            let db = try SqliteFixture(existing: url)
            let gp = try GeoPackage.open(url.path)
            for content in gp.featureTables() {
                guard let table = try? gp.featureTable(content.tableName), let index = table.spatialIndex else { continue }
                let name = "rtree_\(content.tableName)_\(table.geometryColumn.columnName)"
                let extent = try db.query("SELECT min(minx) a, max(maxx) b, min(miny) c, max(maxy) d FROM \"\(name)\"")[0]
                let (a, b, c, d) = (extent["a"]!.double!, extent["b"]!.double!, extent["c"]!.double!, extent["d"]!.double!)
                let next = mulberry32(UInt32(content.tableName.count))
                for _ in 0 ..< 50 {
                    let minX = a + (b - a) * next()
                    let minY = c + (d - c) * next()
                    let box = GeoPackageEnvelope(minX: minX, maxX: minX + (b - a) * next() * 0.2, minY: minY, maxY: minY + (d - c) * next() * 0.2)
                    let want = try db.query(
                        "SELECT id FROM \"\(name)\" WHERE maxx >= ? AND minx <= ? AND maxy >= ? AND miny <= ? ORDER BY id",
                        [.real(box.minX), .real(box.maxX), .real(box.minY), .real(box.maxY)]
                    ).map { $0["id"]!.int64! }
                    XCTAssertEqual(try index.search(box).sorted(), want, "\(file) \(content.tableName)")
                }
                XCTAssertFalse(try table.features(in: table.bounds).isEmpty, "\(file) \(content.tableName)")
            }
            gp.close()
        }
    }
}
