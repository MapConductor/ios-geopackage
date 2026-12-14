import Foundation
import MapConductorPMTiles

/// An area in a content's own spatial reference system.
public struct GeoPackageBounds: Equatable, Sendable {
    public let minX: Double
    public let minY: Double
    public let maxX: Double
    public let maxY: Double
}

/// A row of `gpkg_contents`: one table of tiles or features.
public struct GeoPackageContent: Equatable, Sendable {
    public let tableName: String
    /// `"tiles"`, `"features"`, `"attributes"`, or an extension's own word such as `"vector-tiles"`.
    public let dataType: String
    public let identifier: String?
    public let description: String?
    /// In the content's own spatial reference system; nil when not given.
    public let bounds: GeoPackageBounds?
    public let srsId: Int64?
}

/// A row of `gpkg_spatial_ref_sys`.
public struct GeoPackageSpatialRefSys: Equatable, Sendable {
    public let srsId: Int64
    public let name: String
    public let organization: String
    public let organizationCoordsysId: Int64
    /// WKT, or `"undefined"`.
    public let definition: String
}

/// The GeoPackage asked for something it does not have, or cannot show.
public struct GeoPackageError: Error, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

/**
 An OGC GeoPackage, read-only, through ``SqliteDatabase``: a file on the
 device, or a remote one read a page at a time with HTTP Range requests.

 js-sdk-core's `GeoPackage` and android-geopackage's `GeoPackage` are the
 same class.
 */
public final class GeoPackage: @unchecked Sendable {
    /// The database underneath, for tables this class does not cover.
    public let database: SqliteDatabase
    private let contentRows: [GeoPackageContent]
    private let srs: [Int64: GeoPackageSpatialRefSys]
    private let geometryColumnRows: [GeoPackageGeometryColumn]

    private init(database: SqliteDatabase) throws {
        guard database.table("gpkg_contents") != nil, database.table("gpkg_spatial_ref_sys") != nil else {
            throw SqliteFormatError("not a GeoPackage: it has no gpkg_contents or gpkg_spatial_ref_sys table")
        }
        self.database = database
        contentRows = try database.rows("gpkg_contents").map { row in
            let minX = row["min_x"].double
            let minY = row["min_y"].double
            let maxX = row["max_x"].double
            let maxY = row["max_y"].double
            var bounds: GeoPackageBounds?
            if let minX, let minY, let maxX, let maxY {
                bounds = GeoPackageBounds(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
            }
            return GeoPackageContent(
                tableName: row["table_name"].string ?? "",
                dataType: row["data_type"].string ?? "",
                identifier: row["identifier"].string,
                description: row["description"].string,
                bounds: bounds,
                srsId: row["srs_id"].int64
            )
        }
        var srs: [Int64: GeoPackageSpatialRefSys] = [:]
        for row in try database.rows("gpkg_spatial_ref_sys") {
            guard let srsId = row["srs_id"].int64 else { continue }
            srs[srsId] = GeoPackageSpatialRefSys(
                srsId: srsId,
                name: row["srs_name"].string ?? "",
                organization: row["organization"].string ?? "",
                organizationCoordsysId: row["organization_coordsys_id"].int64 ?? -1,
                definition: row["definition"].string ?? "undefined"
            )
        }
        self.srs = srs
        if database.table("gpkg_geometry_columns") != nil {
            geometryColumnRows = try database.rows("gpkg_geometry_columns").map { row in
                GeoPackageGeometryColumn(
                    tableName: row["table_name"].string ?? "",
                    columnName: row["column_name"].string ?? "",
                    geometryTypeName: row["geometry_type_name"].string ?? "GEOMETRY",
                    srsId: row["srs_id"].int64 ?? 0
                )
            }
        } else {
            geometryColumnRows = []
        }
    }

    /**
     Opens the GeoPackage at `location`: an `http(s)://` URL, a `file://` URL
     or a path on the device.

     - Parameter headers: sent with every HTTP request, for auth tokens
     - Throws: ``SqliteFormatError`` when the file is not SQLite, or has no
       `gpkg_contents` table
     */
    public static func open(_ location: String, headers: [String: String] = [:]) throws -> GeoPackage {
        let database = try SqliteDatabase.open(location, headers: headers)
        do {
            return try GeoPackage(database: database)
        } catch {
            database.close()
            throw error
        }
    }

    /// Opens the GeoPackage read through `source`.
    public static func open(
        source: PMTilesByteSource,
        readAheadBytes: Int = SqliteDatabase.defaultReadAheadBytes,
        cacheBytes: Int = SqliteDatabase.defaultCacheBytes
    ) throws -> GeoPackage {
        let database = try SqliteDatabase.open(source: source, readAheadBytes: readAheadBytes, cacheBytes: cacheBytes)
        do {
            return try GeoPackage(database: database)
        } catch {
            database.close()
            throw error
        }
    }

    /// What the GeoPackage holds, one entry per table.
    public func contents() -> [GeoPackageContent] { contentRows }

    /// The spatial reference system `srsId` names, or nil.
    public func spatialRefSys(_ srsId: Int64) -> GeoPackageSpatialRefSys? { srs[srsId] }

    /**
     The tile tables: every content with a tile matrix set, raster or vector.
     The kind of tile is told from the tiles themselves, not `data_type`,
     which the vector tile extensions spell in more than one way.
     */
    public func tileTables() -> [GeoPackageContent] {
        guard database.table("gpkg_tile_matrix_set") != nil else { return [] }
        return contentRows.filter { $0.dataType.lowercased().contains("tile") }
    }

    /**
     The tile pyramid in `tableName`, or the first tile table when it is nil.

     - Throws: ``GeoPackageError`` when there is no such table, or its tiles
       are not in a projection the map can show as they are (Web Mercator
       only, for now)
     */
    public func tilePyramid(_ tableName: String? = nil) throws -> GeoPackageTilePyramid {
        let tables = tileTables()
        let found = tableName.map { name in tables.first { $0.tableName.lowercased() == name.lowercased() } }
            ?? tables.first
        guard let content = found else {
            throw GeoPackageError(tableName.map { "no tile table named \($0)" } ?? "the GeoPackage has no tile table")
        }
        let name = content.tableName.lowercased()
        let set: SqliteRow
        if let row = (try? database.lookup("gpkg_tile_matrix_set", where: ["table_name": .text(content.tableName)]))?.first {
            set = row
        } else if let row = try database.rows("gpkg_tile_matrix_set").first(where: { $0["table_name"].string?.lowercased() == name }) {
            // Some writers drop the primary key's index; the table is tiny.
            set = row
        } else {
            throw GeoPackageError("\(content.tableName) has no row in gpkg_tile_matrix_set")
        }
        let srsId = set["srs_id"].int64 ?? -1
        let matrices = try database.rows("gpkg_tile_matrix")
            .filter { $0["table_name"].string?.lowercased() == name }
            .map { row in
                GeoPackageTileMatrix(
                    zoomLevel: Int(row["zoom_level"].int64 ?? 0),
                    matrixWidth: row["matrix_width"].int64 ?? 0,
                    matrixHeight: row["matrix_height"].int64 ?? 0,
                    tileWidth: Int(row["tile_width"].int64 ?? 0),
                    tileHeight: Int(row["tile_height"].int64 ?? 0),
                    pixelXSize: row["pixel_x_size"].double ?? 0,
                    pixelYSize: row["pixel_y_size"].double ?? 0
                )
            }
        let bounds = GeoPackageBounds(
            minX: set["min_x"].double ?? 0,
            minY: set["min_y"].double ?? 0,
            maxX: set["max_x"].double ?? 0,
            maxY: set["max_y"].double ?? 0
        )
        return try GeoPackageTilePyramid(
            database: database,
            content: content,
            srs: srs[srsId],
            set: bounds,
            matrices: matrices
        )
    }

    /// The feature tables: every content with a geometry column.
    public func featureTables() -> [GeoPackageContent] {
        contentRows.filter { geometryColumn($0.tableName) != nil }
    }

    /// The row of `gpkg_geometry_columns` for `tableName`, or nil.
    public func geometryColumn(_ tableName: String) -> GeoPackageGeometryColumn? {
        geometryColumnRows.first { $0.tableName.lowercased() == tableName.lowercased() }
    }

    /**
     The feature table `tableName`, or the first feature table when it is nil.
     Reads the root of its spatial index: call it off the main thread.

     - Throws: ``GeoPackageError`` when there is no such table, or its
       features are in a system the map cannot show as it is
     */
    public func featureTable(_ tableName: String? = nil) throws -> GeoPackageFeatureTable {
        let tables = featureTables()
        let found = tableName.map { name in tables.first { $0.tableName.lowercased() == name.lowercased() } }
            ?? tables.first
        guard let content = found, let column = geometryColumn(content.tableName) else {
            throw GeoPackageError(tableName.map { "no feature table named \($0)" } ?? "the GeoPackage has no feature table")
        }
        return try GeoPackageFeatureTable.create(
            database: database,
            content: content,
            geometryColumn: column,
            srs: srs[column.srsId]
        )
    }

    public func close() {
        database.close()
    }
}
