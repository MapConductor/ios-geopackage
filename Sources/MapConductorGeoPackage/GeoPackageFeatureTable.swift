import Foundation

/**
 An attribute as handed out: whole numbers too big for a double to hold
 exactly come out as text, as on the web.
 */
public enum GeoPackagePropertyValue: Equatable, Hashable, Sendable {
    case null
    case text(String)
    case integer(Int64)
    case real(Double)
    case boolean(Bool)
}

/// A row of a feature table, with its geometry in longitude and latitude.
public struct GeoPackageFeature: Equatable, Sendable {
    /// The row's id (its rowid).
    public let id: Int64
    /// In degrees, x longitude and y latitude; nil when the row has none.
    public let geometry: GeoPackageGeometry?
    /// The attributes in column order; blobs are left out.
    public let properties: [(name: String, value: GeoPackagePropertyValue)]

    /// The attribute `name`, or nil.
    public subscript(_ name: String) -> GeoPackagePropertyValue? {
        properties.first { $0.name == name }?.value
    }

    public static func == (a: GeoPackageFeature, b: GeoPackageFeature) -> Bool {
        a.id == b.id && a.geometry == b.geometry && a.properties.map(\.name) == b.properties.map(\.name)
            && a.properties.map(\.value) == b.properties.map(\.value)
    }
}

/// An area in degrees.
public struct GeoPackageLonLatBounds: Equatable, Sendable {
    public let west: Double
    public let south: Double
    public let east: Double
    public let north: Double

    public init(west: Double, south: Double, east: Double, north: Double) {
        self.west = west
        self.south = south
        self.east = east
        self.north = north
    }
}

/// A row of `gpkg_geometry_columns`.
public struct GeoPackageGeometryColumn: Equatable, Sendable {
    public let tableName: String
    public let columnName: String
    /// `"GEOMETRY"`, `"POINT"`, `"MULTIPOLYGON"`, … as written.
    public let geometryTypeName: String
    public let srsId: Int64
}

/// How a table's coordinates become degrees.
enum GeoPackageProjection {
    case lonLat
    case mercator
}

/**
 A feature table: rows with a geometry column, read by area through the
 table's spatial index.

 Geometry comes out in longitude and latitude whatever the table is stored in,
 as long as the map can show it as it is: WGS 84 and the national frames that
 match it to a metre or two (JGD2011, ETRS89, NAD83, …), and Web Mercator.
 Anything else -- a national grid, a UTM zone -- is refused by name, for now,
 rather than drawn in the wrong place.

 Reads block: call it off the main thread. js-sdk-core's and
 android-geopackage's `GeoPackageFeatureTable` are the same class.
 */
public final class GeoPackageFeatureTable: @unchecked Sendable {
    private let database: SqliteDatabase
    /// The `gpkg_contents` row of the table.
    public let content: GeoPackageContent
    /// The table's row in `gpkg_geometry_columns`.
    public let geometryColumn: GeoPackageGeometryColumn
    /// The columns other than the id and the geometry: what goes in `properties`.
    public let attributeColumns: [SqliteColumn]
    /// The table's spatial index; nil when it has none, and is read whole on first use.
    public let spatialIndex: GeoPackageRTree?
    private let projection: GeoPackageProjection
    /// The geometry column's name as the table spells it.
    private let geometryKey: String
    /// What the table covers, in degrees; nil when nobody wrote it down.
    public let bounds: GeoPackageLonLatBounds?
    /// How many features, when the file says (GDAL's `gpkg_ogr_contents`) or the index can guess.
    public let estimatedCount: Int64?

    private let lock = NSLock()
    /// Rowids and boxes of a table without an index, read once.
    private var everything: [(rowid: Int64, box: GeoPackageEnvelope)]?

    public var tableName: String { content.tableName }

    /// The radius of the spherical Mercator, in metres.
    static let radius = 6_378_137.0
    /// How far north and south Web Mercator reaches, in degrees.
    static let maxLatitude = 85.0511287798066
    /// The largest whole number a double -- a JavaScript number -- holds exactly.
    static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    /**
     Geographic systems whose longitude and latitude are WGS 84's to within a
     metre or two -- national realisations of the same frame -- so they are
     drawn as they are. A datum that differs by more (Tokyo, NAD27, ED50) is
     refused.
     */
    private static let wgs84Like: Set<Int64> = [
        4326, // WGS 84
        4258, // ETRS89
        4269, // NAD83
        4283, // GDA94
        7844, // GDA2020
        4612, // JGD2000
        6668, // JGD2011
        4167, // NZGD2000
        4490, // CGCS2000
    ]

    private init(
        database: SqliteDatabase,
        content: GeoPackageContent,
        geometryColumn: GeoPackageGeometryColumn,
        attributeColumns: [SqliteColumn],
        spatialIndex: GeoPackageRTree?,
        projection: GeoPackageProjection,
        geometryKey: String,
        bounds: GeoPackageLonLatBounds?,
        estimatedCount: Int64?
    ) {
        self.database = database
        self.content = content
        self.geometryColumn = geometryColumn
        self.attributeColumns = attributeColumns
        self.spatialIndex = spatialIndex
        self.projection = projection
        self.geometryKey = geometryKey
        self.bounds = bounds
        self.estimatedCount = estimatedCount
    }

    /// The projection the map can turn `srs` into, or nil when it cannot.
    static func projection(srsId: Int64, srs: GeoPackageSpatialRefSys?) -> GeoPackageProjection? {
        // 0 is the standard's "undefined geographic" system: degrees, frame unsaid.
        if srsId == 0 { return .lonLat }
        guard let srs else { return nil }
        if GeoPackageTilePyramid.isWebMercator(srs) { return .mercator }
        let organization = srs.organization.uppercased()
        if organization == "EPSG", wgs84Like.contains(srs.organizationCoordsysId) { return .lonLat }
        if organization == "OGC",
           srs.organizationCoordsysId == 84 || srs.name.range(of: "CRS84", options: .caseInsensitive) != nil {
            return .lonLat
        }
        return nil
    }

    static func mercatorToLonLat(_ p: GeoPackagePosition) -> GeoPackagePosition {
        // fdlibm's, not the platform's: the same tiles as the web and Android.
        GeoPackagePosition(p.x / radius * (180 / Double.pi), Fdlibm.atan(Fdlibm.sinh(p.y / radius)) * 180 / Double.pi)
    }

    private static func boxInTable(_ projection: GeoPackageProjection, _ area: GeoPackageLonLatBounds) -> GeoPackageEnvelope {
        if projection == .lonLat {
            return GeoPackageEnvelope(minX: area.west, maxX: area.east, minY: area.south, maxY: area.north)
        }
        func y(_ latitude: Double) -> Double {
            let clamped = max(-maxLatitude, min(maxLatitude, latitude))
            return radius * Fdlibm.log(Fdlibm.tan(Double.pi / 4 + clamped * Double.pi / 360))
        }
        // A box reaching a pole reaches the edge of the Mercator world, and
        // beyond: geometry written past ±85° is still found.
        let north = area.north >= maxLatitude ? Double.infinity : y(area.north)
        let south = area.south <= -maxLatitude ? -Double.infinity : y(area.south)
        return GeoPackageEnvelope(
            minX: area.west * Double.pi * radius / 180,
            maxX: area.east * Double.pi * radius / 180,
            minY: south,
            maxY: north
        )
    }

    /// Built by ``GeoPackage/featureTable(_:)``.
    static func create(
        database: SqliteDatabase,
        content: GeoPackageContent,
        geometryColumn: GeoPackageGeometryColumn,
        srs: GeoPackageSpatialRefSys?
    ) throws -> GeoPackageFeatureTable {
        guard let projection = projection(srsId: geometryColumn.srsId, srs: srs) else {
            let name = srs.map { "\($0.name) (\($0.organization):\($0.organizationCoordsysId))" } ?? "srs \(geometryColumn.srsId)"
            throw GeoPackageError(
                "the features of \(content.tableName) are in \(name); only longitude/latitude (WGS 84 and frames like it) and Web Mercator can be shown"
            )
        }
        guard let info = database.table(content.tableName) else {
            throw GeoPackageError("no table named \(content.tableName)")
        }
        guard let geometryKey = info.columns.first(where: { $0.name.lowercased() == geometryColumn.columnName.lowercased() })?.name else {
            throw GeoPackageError("\(content.tableName) has no column \(geometryColumn.columnName)")
        }
        let attributeColumns = info.columns.filter { $0.name != info.rowidColumn && $0.name != geometryKey }
        let index = try GeoPackageRTree.open(database: database, table: content.tableName, column: geometryColumn.columnName)

        var bounds: GeoPackageLonLatBounds?
        if let written = content.bounds, content.srsId == nil || content.srsId == geometryColumn.srsId {
            let convert: (GeoPackagePosition) -> GeoPackagePosition = projection == .mercator ? mercatorToLonLat : { $0 }
            let sw = convert(GeoPackagePosition(written.minX, written.minY))
            let ne = convert(GeoPackagePosition(written.maxX, written.maxY))
            if [sw.x, sw.y, ne.x, ne.y].allSatisfy(\.isFinite), sw.x <= ne.x, sw.y <= ne.y {
                bounds = GeoPackageLonLatBounds(west: sw.x, south: sw.y, east: ne.x, north: ne.y)
            }
        }

        var estimatedCount: Int64?
        if database.table("gpkg_ogr_contents") != nil,
           let row = (try? database.lookup("gpkg_ogr_contents", where: ["table_name": .text(content.tableName)]))?.first {
            estimatedCount = row["feature_count"].int64
        }
        if estimatedCount == nil, let index {
            // JavaScript's Math.round: halves go up.
            estimatedCount = Int64((index.estimateCount() + 0.5).rounded(.down))
        }

        return GeoPackageFeatureTable(
            database: database,
            content: content,
            geometryColumn: geometryColumn,
            attributeColumns: attributeColumns,
            spatialIndex: index,
            projection: projection,
            geometryKey: geometryKey,
            bounds: bounds,
            estimatedCount: estimatedCount
        )
    }

    /**
     The features whose extent meets `area` (in degrees), or every feature when
     it is nil, in rowid order.

     With a spatial index this reads the index nodes along the way and the
     rows found, nothing else. A table without one is read whole the first
     time, and its rows' extents kept for the searches after.

     - Throws: when the file cannot be read now
     */
    public func features(in area: GeoPackageLonLatBounds? = nil) throws -> [GeoPackageFeature] {
        let box = area.map { Self.boxInTable(projection, $0) }
        var rowids: [Int64]
        if let spatialIndex, let box {
            rowids = try spatialIndex.search(box)
        } else {
            rowids = try withoutIndex().filter { box == nil || $0.box.meets(box!) }.map(\.rowid)
        }
        rowids.sort()
        let rows = try GeoPackageReads.all(rowids) { [database, tableName] rowid in
            try database.row(tableName, rowid: rowid)
        }
        return try rows.compactMap { row in try row.flatMap { try toFeature($0, box) } }
    }

    /**
     The features a click at a point hits, at the camera's `zoom`: inside a
     polygon, or within `tolerancePx` of a line, a point or an outline (see
     ``geoPackageGeometryHit(_:longitude:latitude:zoom:tolerancePx:)``). Reads
     only the index nodes and rows near the point. In the table's row order:
     the last is drawn on top.

     - Throws: when the file cannot be read now
     */
    public func featuresAt(longitude: Double, latitude: Double, zoom: Double, tolerancePx: Double) throws -> [GeoPackageFeature] {
        let near = try features(in: geoPackageClickBox(longitude: longitude, latitude: latitude, zoom: zoom, tolerancePx: tolerancePx))
        return near.filter { feature in
            guard let geometry = feature.geometry else { return false }
            return geoPackageGeometryHit(geometry, longitude: longitude, latitude: latitude, zoom: zoom, tolerancePx: tolerancePx)
        }
    }

    /**
     A row as a feature; nil when a box is given and the geometry's own extent
     misses it (the index's boxes are a little generous).
     */
    private func toFeature(_ row: SqliteRow, _ box: GeoPackageEnvelope?) throws -> GeoPackageFeature? {
        var geometry: GeoPackageGeometry?
        if let blob = row[geometryKey].data, !blob.isEmpty {
            let decoded = try GeoPackageGeometry.decode(blob)
            if let box, let envelope = decoded.envelope, !envelope.meets(box) { return nil }
            geometry = projection == .mercator ? decoded.geometry?.mapPositions(Self.mercatorToLonLat) : decoded.geometry
        }
        var properties: [(name: String, value: GeoPackagePropertyValue)] = []
        for column in attributeColumns {
            let value: GeoPackagePropertyValue
            switch row[column.name] {
            case .blob: continue
            case .null: value = .null
            case .text(let text): value = .text(text)
            case .integer(let n):
                if column.type.uppercased().hasPrefix("BOOL") {
                    value = .boolean(n != 0)
                } else {
                    value = abs(n) <= Self.maxSafeInteger ? .integer(n) : .text(String(n))
                }
            case .real(let d):
                value = column.type.uppercased().hasPrefix("BOOL") ? .boolean(d != 0) : .real(d)
            }
            properties.append((column.name, value))
        }
        return GeoPackageFeature(id: row.rowid, geometry: geometry, properties: properties)
    }

    private func withoutIndex() throws -> [(rowid: Int64, box: GeoPackageEnvelope)] {
        lock.lock()
        defer { lock.unlock() }
        if let everything { return everything }
        // A read that fails is not kept: the next search tries again.
        var all: [(rowid: Int64, box: GeoPackageEnvelope)] = []
        try database.forEachRow(tableName) { row in
            if let blob = row[geometryKey].data, !blob.isEmpty, let envelope = try GeoPackageGeometry.decode(blob).envelope {
                all.append((row.rowid, envelope))
            }
            return true
        }
        everything = all
        return all
    }
}
