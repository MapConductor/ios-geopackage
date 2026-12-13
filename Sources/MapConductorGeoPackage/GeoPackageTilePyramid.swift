import Foundation
import zlib

/// A row of `gpkg_tile_matrix`: one zoom level of a pyramid.
public struct GeoPackageTileMatrix: Equatable, Sendable {
    public let zoomLevel: Int
    public let matrixWidth: Int64
    public let matrixHeight: Int64
    public let tileWidth: Int
    public let tileHeight: Int
    public let pixelXSize: Double
    public let pixelYSize: Double
}

/// What the tiles are, told from their first bytes.
public enum GeoPackageTileFormat: Sendable {
    case png
    case jpeg
    case webp
    case mvt
    case unknown
}

/// The area a pyramid covers, in degrees.
public struct GeoPackageLatLngBounds: Equatable, Sendable {
    public let west: Double
    public let south: Double
    public let east: Double
    public let north: Double
}

/**
 A tile table seen through the map's XYZ grid: ``getTile(z:x:y:)`` finds the
 GeoPackage tile that is that XYZ tile.

 A zoom level counts only where its tiles line up with XYZ tiles: Web
 Mercator, square tiles whose span is the world divided by a power of two,
 and a matrix origin on a tile corner. GDAL's GoogleMapsCompatible output is
 like that at every level; a pyramid fitted to its data's own bounds may be
 like that only at some, and the rest are left out rather than drawn in the
 wrong place.

 js-sdk-core's `GeoPackageTilePyramid` and android-geopackage's
 `GeoPackageTilePyramid` are the same class.
 */
public final class GeoPackageTilePyramid: @unchecked Sendable {
    /// Where a GeoPackage zoom level sits in the map's XYZ grid.
    private struct XyzLevel {
        let zoomLevel: Int
        let columnOffset: Int64
        let rowOffset: Int64
        let matrixWidth: Int64
        let matrixHeight: Int64
    }

    /// The width of the Web Mercator world in metres: 2πr, r = 6,378,137 m.
    private static let world = 2 * Double.pi * 6_378_137.0

    /// EPSG and ESRI codes that mean spherical Web Mercator.
    private static let webMercatorCodes: Set<Int64> = [3857, 900_913, 3785, 102_100, 102_113]

    private let database: SqliteDatabase
    /// The `gpkg_contents` row of the table.
    public let content: GeoPackageContent
    /// The zoom levels as written, shallowest first.
    public let matrices: [GeoPackageTileMatrix]
    private let levels: [Int: XyzLevel]
    /// What the tiles are, from the first one stored.
    public let format: GeoPackageTileFormat
    /// The tiles' edge in pixels, at the shallowest level the map can use.
    public let tileSize: Int
    /// The area covered, in degrees.
    public let bounds: GeoPackageLatLngBounds

    /// The XYZ zooms the pyramid has tiles for, shallowest first.
    public var zooms: [Int] { levels.keys.sorted() }

    public var minZoom: Int { zooms.first ?? 0 }

    public var maxZoom: Int { zooms.last ?? 0 }

    /// Is `srs` the spherical Mercator the map draws in?
    public static func isWebMercator(_ srs: GeoPackageSpatialRefSys?) -> Bool {
        guard let srs else { return false }
        let organization = srs.organization.uppercased()
        if organization == "EPSG" || organization == "ESRI", webMercatorCodes.contains(srs.organizationCoordsysId) {
            return true
        }
        return srs.definition.range(
            of: "Pseudo[- ]Mercator|Popular Visuali[sz]ation",
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    /// Whole when within a millionth: a matrix written in floating point is never exact.
    private static func whole(_ value: Double) -> Int64? {
        guard value.isFinite else { return nil }
        let rounded = value.rounded()
        return abs(value - rounded) < 1e-6 * max(1, abs(value)) ? Int64(rounded) : nil
    }

    init(
        database: SqliteDatabase,
        content: GeoPackageContent,
        srs: GeoPackageSpatialRefSys?,
        set: GeoPackageBounds,
        matrices: [GeoPackageTileMatrix]
    ) throws {
        guard Self.isWebMercator(srs) else {
            let name = srs.map { "\($0.name) (\($0.organization):\($0.organizationCoordsysId))" } ?? "an unknown system"
            throw GeoPackageError(
                "the tiles of \(content.tableName) are in \(name); only Web Mercator (EPSG:3857) tiles can be shown"
            )
        }
        let sorted = matrices.sorted { $0.zoomLevel < $1.zoomLevel }
        var levels: [Int: XyzLevel] = [:]
        for matrix in sorted {
            let spanX = Double(matrix.tileWidth) * matrix.pixelXSize
            let spanY = Double(matrix.tileHeight) * matrix.pixelYSize
            guard spanX > 0, abs(spanX - spanY) <= 1e-6 * spanX,
                  let tilesAcross = Self.whole(Self.world / spanX),
                  tilesAcross > 0, tilesAcross & (tilesAcross - 1) == 0,
                  let columnOffset = Self.whole((set.minX + Self.world / 2) / spanX),
                  let rowOffset = Self.whole((Self.world / 2 - set.maxY) / spanY)
            else { continue }
            let z = tilesAcross.trailingZeroBitCount
            if levels[z] == nil {
                levels[z] = XyzLevel(
                    zoomLevel: matrix.zoomLevel,
                    columnOffset: columnOffset,
                    rowOffset: rowOffset,
                    matrixWidth: matrix.matrixWidth,
                    matrixHeight: matrix.matrixHeight
                )
            }
        }
        guard let shallowest = levels.keys.min() else {
            throw GeoPackageError("no zoom level of \(content.tableName) lines up with the Web Mercator XYZ grid")
        }

        var first: Data?
        try database.forEachRow(content.tableName) { row in
            first = row["tile_data"].data
            return false
        }
        self.database = database
        self.content = content
        self.matrices = sorted
        self.levels = levels
        format = first.map(Self.detectFormat) ?? .unknown
        tileSize = sorted.first { $0.zoomLevel == levels[shallowest]?.zoomLevel }?.tileWidth ?? 256
        // The matrix set may cover the whole world (GoogleMapsCompatible);
        // gpkg_contents gives the data's own extent, when it is in the same system.
        let extent = content.srsId == srs?.srsId ? (content.bounds ?? set) : set
        bounds = GeoPackageLatLngBounds(
            west: Self.longitude(extent.minX),
            south: Self.latitude(extent.minY),
            east: Self.longitude(extent.maxX),
            north: Self.latitude(extent.maxY)
        )
    }

    /**
     The XYZ tile `z`/`x`/`y` (y down, as GeoPackage rows are), as stored --
     an image, or an MVT tile with any gzip taken off; nil when there is no
     tile there.

     - Throws: when it cannot be read now -- the network, not the file
     */
    public func getTile(z: Int, x: Int, y: Int) throws -> Data? {
        guard let level = levels[z] else { return nil }
        let column = Int64(x) - level.columnOffset
        let row = Int64(y) - level.rowOffset
        guard column >= 0, row >= 0, column < level.matrixWidth, row < level.matrixHeight else { return nil }
        let found = try database.lookup(content.tableName, where: [
            "zoom_level": .integer(Int64(level.zoomLevel)),
            "tile_column": .integer(column),
            "tile_row": .integer(row),
        ]).first
        guard let data = found?["tile_data"].data, !data.isEmpty else { return nil }
        return Self.isGzip(data) ? try Self.gunzip(data) : data
    }

    private static func isGzip(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    private static func detectFormat(_ data: Data) -> GeoPackageTileFormat {
        let bytes = [UInt8](data.prefix(12))
        func at(_ i: Int) -> Int { i < bytes.count ? Int(bytes[i]) : -1 }
        if at(0) == 0x89, at(1) == 0x50, at(2) == 0x4E, at(3) == 0x47 { return .png }
        if at(0) == 0xFF, at(1) == 0xD8, at(2) == 0xFF { return .jpeg }
        if bytes.count >= 12, Array(bytes[0 ..< 4]) == Array("RIFF".utf8), Array(bytes[8 ..< 12]) == Array("WEBP".utf8) {
            return .webp
        }
        let plain = isGzip(data) ? ((try? gunzip(data)) ?? Data()) : data
        // An MVT tile is a protobuf whose fields are layers: field 3, length-delimited.
        if plain.isEmpty || plain[plain.startIndex] == 0x1A { return .mvt }
        return .unknown
    }

    private static func gunzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        // 16 + MAX_WBITS: a gzip wrapper, not raw deflate or zlib.
        var status = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw GeoPackageError("gzip could not start (\(status))") }
        defer { inflateEnd(&stream) }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(raw.count)
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { out -> Int32 in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else {
                    throw GeoPackageError("gzip data is corrupt (\(status))")
                }
                output.append(buffer, count: chunk - Int(stream.avail_out))
                if status == Z_OK, stream.avail_in == 0, stream.avail_out != 0 {
                    throw GeoPackageError("gzip data ends early")
                }
            } while status != Z_STREAM_END
        }
        return output
    }

    private static func longitude(_ x: Double) -> Double {
        min(180, max(-180, x / (world / 2) * 180))
    }

    private static func latitude(_ y: Double) -> Double {
        let clamped = min(world / 2, max(-world / 2, y))
        return atan(sinh(clamped / (world / 2) * .pi)) * 180 / .pi
    }
}
