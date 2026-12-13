import Foundation
import MapConductorCore

/**
 Serves the image tiles of a GeoPackage tile table through the local tile
 server.

 The tile goes out as it is stored -- PNG, JPEG or WebP -- so nothing is
 decoded or drawn here. Where the table has no tile the server answers with a
 transparent one; a read that failed is thrown, which the server answers with
 503 so the map asks again.

 ios-pmtiles' `PMTilesTileProvider` is the same class for PMTiles.
 */
public final class GeoPackageTileProvider: TileProvider {
    /// The tile table the tiles are read from.
    public let pyramid: GeoPackageTilePyramid

    /// - Throws: ``GeoPackageError`` when the table holds vector tiles.
    public init(pyramid: GeoPackageTilePyramid) throws {
        guard pyramid.format != .mvt else {
            throw GeoPackageError(
                "\(pyramid.content.tableName) holds vector tiles, which have no images to show; draw it with a vector tile layer"
            )
        }
        self.pyramid = pyramid
    }

    public func renderTile(request: TileRequest) -> Data? {
        try? pyramid.getTile(z: request.z, x: request.x, y: request.y)
    }

    public func renderTile(request: TileRequest, isCancelled _: () -> Bool) throws -> Data? {
        try pyramid.getTile(z: request.z, x: request.x, y: request.y)
    }
}
