import Combine
import Foundation
import MapConductorCore
import MapConductorPMTiles
import Swift
import SwiftUI
import _Concurrency
import _StringProcessing
import _SwiftConcurrencyShims
import zlib
public struct GeoPackageBounds : Swift::Equatable, Swift::Sendable {
  public let minX: Swift::Double
  public let minY: Swift::Double
  public let maxX: Swift::Double
  public let maxY: Swift::Double
  public static func == (a: MapConductorGeoPackage::GeoPackageBounds, b: MapConductorGeoPackage::GeoPackageBounds) -> Swift::Bool
}
public struct GeoPackageContent : Swift::Equatable, Swift::Sendable {
  public let tableName: Swift::String
  public let dataType: Swift::String
  public let identifier: Swift::String?
  public let description: Swift::String?
  public let bounds: MapConductorGeoPackage::GeoPackageBounds?
  public let srsId: Swift::Int64?
  public static func == (a: MapConductorGeoPackage::GeoPackageContent, b: MapConductorGeoPackage::GeoPackageContent) -> Swift::Bool
}
public struct GeoPackageSpatialRefSys : Swift::Equatable, Swift::Sendable {
  public let srsId: Swift::Int64
  public let name: Swift::String
  public let organization: Swift::String
  public let organizationCoordsysId: Swift::Int64
  public let definition: Swift::String
  public static func == (a: MapConductorGeoPackage::GeoPackageSpatialRefSys, b: MapConductorGeoPackage::GeoPackageSpatialRefSys) -> Swift::Bool
}
public struct GeoPackageError : Swift::Error, Swift::CustomStringConvertible, Foundation::LocalizedError {
  public let message: Swift::String
  public init(_ message: Swift::String)
  public var description: Swift::String {
    get
  }
  public var errorDescription: Swift::String? {
    get
  }
}
@_hasMissingDesignatedInitializers final public class GeoPackage : @unchecked Swift::Sendable {
  final public let database: MapConductorGeoPackage::SqliteDatabase
  public static func open(_ location: Swift::String, headers: [Swift::String : Swift::String] = [:]) throws -> MapConductorGeoPackage::GeoPackage
  public static func open(source: any MapConductorPMTiles::PMTilesByteSource, readAheadBytes: Swift::Int = SqliteDatabase.defaultReadAheadBytes, cacheBytes: Swift::Int = SqliteDatabase.defaultCacheBytes) throws -> MapConductorGeoPackage::GeoPackage
  final public func contents() -> [MapConductorGeoPackage::GeoPackageContent]
  final public func spatialRefSys(_ srsId: Swift::Int64) -> MapConductorGeoPackage::GeoPackageSpatialRefSys?
  final public func tileTables() -> [MapConductorGeoPackage::GeoPackageContent]
  final public func tilePyramid(_ tableName: Swift::String? = nil) throws -> MapConductorGeoPackage::GeoPackageTilePyramid
  final public func close()
  @objc deinit
}
@_Concurrency::MainActor @preconcurrency public struct GeoPackageRasterLayer : MapConductorCore::ViewBasedMapOverlay, Swift::Identifiable {
  @_Concurrency::MainActor @preconcurrency public let id: Swift::String
  @_Concurrency::MainActor @preconcurrency public init(_ state: MapConductorGeoPackage::GeoPackageRasterLayerState)
  @_Concurrency::MainActor @preconcurrency public init(state: MapConductorGeoPackage::GeoPackageRasterLayerState)
  @_Concurrency::MainActor @preconcurrency public init(url: Swift::String, table: Swift::String? = nil, headers: [Swift::String : Swift::String] = [:], tileSize: Swift::Int? = nil, opacity: Swift::Double = 1.0, visible: Swift::Bool = true, zIndex: Swift::Int = 0, attribution: Swift::String? = nil, onError: ((any Swift::Error) -> Swift::Void)? = nil)
  @_Concurrency::MainActor @preconcurrency public var body: some SwiftUICore::View {
    get
  }
  @_Concurrency::MainActor @preconcurrency public func append(to content: inout MapConductorCore::MapViewContent)
  public typealias Body = @_opaqueReturnTypeOf("$s22MapConductorGeoPackage0cD11RasterLayerV4bodyQrvp", 0) __
  public typealias ID = Swift::String
}
final public class GeoPackageRasterLayerState : Combine::ObservableObject {
  final public let url: Swift::String
  final public let table: Swift::String?
  final public let headers: [Swift::String : Swift::String]
  @Combine::Published<MapConductorGeoPackage::GeoPackageTilePyramid?> @_projectedValueProperty($pyramid) final public var pyramid: MapConductorGeoPackage::GeoPackageTilePyramid? {
    get
  }
  final public var $pyramid: Combine::Published<MapConductorGeoPackage::GeoPackageTilePyramid?>.Combine::Publisher {
    get
  }
  @Combine::Published<(any Swift::Error)?> @_projectedValueProperty($error) final public var error: (any Swift::Error)? {
    get
  }
  final public var $error: Combine::Published<(any Swift::Error)?>.Combine::Publisher {
    get
  }
  final public var onError: ((any Swift::Error) -> Swift::Void)?
  final public var opacity: Swift::Double {
    get
    set
  }
  final public var visible: Swift::Bool {
    get
    set
  }
  final public var zIndex: Swift::Int {
    get
    set
  }
  public init(url: Swift::String, table: Swift::String? = nil, headers: [Swift::String : Swift::String] = [:], tileSize: Swift::Int? = nil, opacity: Swift::Double = 1.0, visible: Swift::Bool = true, zIndex: Swift::Int = 0, attribution: Swift::String? = nil, onError: ((any Swift::Error) -> Swift::Void)? = nil)
  @objc deinit
  final public func close()
  public typealias ObjectWillChangePublisher = Combine::ObservableObjectPublisher
}
final public class GeoPackageTileProvider : MapConductorCore::TileProvider {
  final public let pyramid: MapConductorGeoPackage::GeoPackageTilePyramid
  public init(pyramid: MapConductorGeoPackage::GeoPackageTilePyramid) throws
  final public func renderTile(request: MapConductorCore::TileRequest) -> Foundation::Data?
  final public func renderTile(request: MapConductorCore::TileRequest, isCancelled _: () -> Swift::Bool) throws -> Foundation::Data?
  @objc deinit
}
public struct GeoPackageTileMatrix : Swift::Equatable, Swift::Sendable {
  public let zoomLevel: Swift::Int
  public let matrixWidth: Swift::Int64
  public let matrixHeight: Swift::Int64
  public let tileWidth: Swift::Int
  public let tileHeight: Swift::Int
  public let pixelXSize: Swift::Double
  public let pixelYSize: Swift::Double
  public static func == (a: MapConductorGeoPackage::GeoPackageTileMatrix, b: MapConductorGeoPackage::GeoPackageTileMatrix) -> Swift::Bool
}
public enum GeoPackageTileFormat : Swift::Sendable {
  case png
  case jpeg
  case webp
  case mvt
  case unknown
  public static func == (a: MapConductorGeoPackage::GeoPackageTileFormat, b: MapConductorGeoPackage::GeoPackageTileFormat) -> Swift::Bool
  public func hash(into hasher: inout Swift::Hasher)
  public var hashValue: Swift::Int {
    get
  }
}
public struct GeoPackageLatLngBounds : Swift::Equatable, Swift::Sendable {
  public let west: Swift::Double
  public let south: Swift::Double
  public let east: Swift::Double
  public let north: Swift::Double
  public static func == (a: MapConductorGeoPackage::GeoPackageLatLngBounds, b: MapConductorGeoPackage::GeoPackageLatLngBounds) -> Swift::Bool
}
@_hasMissingDesignatedInitializers final public class GeoPackageTilePyramid : @unchecked Swift::Sendable {
  final public let content: MapConductorGeoPackage::GeoPackageContent
  final public let matrices: [MapConductorGeoPackage::GeoPackageTileMatrix]
  final public let format: MapConductorGeoPackage::GeoPackageTileFormat
  final public let tileSize: Swift::Int
  final public let bounds: MapConductorGeoPackage::GeoPackageLatLngBounds
  final public var zooms: [Swift::Int] {
    get
  }
  final public var minZoom: Swift::Int {
    get
  }
  final public var maxZoom: Swift::Int {
    get
  }
  public static func isWebMercator(_ srs: MapConductorGeoPackage::GeoPackageSpatialRefSys?) -> Swift::Bool
  final public func getTile(z: Swift::Int, x: Swift::Int, y: Swift::Int) throws -> Foundation::Data?
  @objc deinit
}
public struct SqliteRow : Swift::Sendable {
  public let rowid: Swift::Int64
  public let values: [Swift::String : MapConductorGeoPackage::SqliteValue]
  public subscript(column: Swift::String) -> MapConductorGeoPackage::SqliteValue {
    get
  }
}
public struct SqliteIndexInfo : Swift::Equatable, Swift::Sendable {
  public let name: Swift::String
  public let columns: [MapConductorGeoPackage::SqliteIndexColumn]
  public static func == (a: MapConductorGeoPackage::SqliteIndexInfo, b: MapConductorGeoPackage::SqliteIndexInfo) -> Swift::Bool
}
public struct SqliteTableInfo : Swift::Sendable {
  public let name: Swift::String
  public let columns: [MapConductorGeoPackage::SqliteColumn]
  public let rowidColumn: Swift::String?
  public let indexes: [MapConductorGeoPackage::SqliteIndexInfo]
}
@_hasMissingDesignatedInitializers final public class SqliteDatabase : @unchecked Swift::Sendable {
  public static let defaultReadAheadBytes: Swift::Int
  public static let defaultCacheBytes: Swift::Int
  public static func open(_ location: Swift::String, headers: [Swift::String : Swift::String] = [:], readAheadBytes: Swift::Int = defaultReadAheadBytes, cacheBytes: Swift::Int = defaultCacheBytes) throws -> MapConductorGeoPackage::SqliteDatabase
  public static func open(source: any MapConductorPMTiles::PMTilesByteSource, readAheadBytes: Swift::Int = defaultReadAheadBytes, cacheBytes: Swift::Int = defaultCacheBytes) throws -> MapConductorGeoPackage::SqliteDatabase
  final public var header: MapConductorGeoPackage::SqliteFileHeader {
    get
  }
  final public func tableNames() -> [Swift::String]
  final public func table(_ name: Swift::String) -> MapConductorGeoPackage::SqliteTableInfo?
  final public func rows(_ table: Swift::String) throws -> [MapConductorGeoPackage::SqliteRow]
  final public func forEachRow(_ table: Swift::String, _ visit: (MapConductorGeoPackage::SqliteRow) throws -> Swift::Bool) throws
  final public func row(_ table: Swift::String, rowid: Swift::Int64) throws -> MapConductorGeoPackage::SqliteRow?
  final public func lookup(_ table: Swift::String, where conditions: [Swift::String : MapConductorGeoPackage::SqliteValue]) throws -> [MapConductorGeoPackage::SqliteRow]
  final public func close()
  @objc deinit
}
public struct SqliteFileHeader : Swift::Equatable, Swift::Sendable {
  public let pageSize: Swift::Int
  public let usableSize: Swift::Int
  public let pageCount: Swift::Int64?
  public let textEncoding: MapConductorGeoPackage::SqliteTextEncoding
  public let wal: Swift::Bool
  public static func == (a: MapConductorGeoPackage::SqliteFileHeader, b: MapConductorGeoPackage::SqliteFileHeader) -> Swift::Bool
}
public enum SqliteValue : Swift::Equatable, Swift::Hashable, Swift::Sendable {
  case null
  case integer(Swift::Int64)
  case real(Swift::Double)
  case text(Swift::String)
  case blob(Foundation::Data)
  public var int64: Swift::Int64? {
    get
  }
  public var double: Swift::Double? {
    get
  }
  public var string: Swift::String? {
    get
  }
  public var data: Foundation::Data? {
    get
  }
  public static func == (a: MapConductorGeoPackage::SqliteValue, b: MapConductorGeoPackage::SqliteValue) -> Swift::Bool
  public func hash(into hasher: inout Swift::Hasher)
  public var hashValue: Swift::Int {
    get
  }
}
public enum SqliteTextEncoding : Swift::Sendable {
  case utf8
  case utf16le
  case utf16be
  public static func == (a: MapConductorGeoPackage::SqliteTextEncoding, b: MapConductorGeoPackage::SqliteTextEncoding) -> Swift::Bool
  public func hash(into hasher: inout Swift::Hasher)
  public var hashValue: Swift::Int {
    get
  }
}
public struct SqliteFormatError : Swift::Error, Swift::CustomStringConvertible, Foundation::LocalizedError {
  public let message: Swift::String
  public init(_ message: Swift::String)
  public var description: Swift::String {
    get
  }
  public var errorDescription: Swift::String? {
    get
  }
}
public struct SqliteColumn : Swift::Equatable, Swift::Sendable {
  public let name: Swift::String
  public let type: Swift::String
  public let defaultValue: MapConductorGeoPackage::SqliteValue
  public static func == (a: MapConductorGeoPackage::SqliteColumn, b: MapConductorGeoPackage::SqliteColumn) -> Swift::Bool
}
public struct SqliteIndexColumn : Swift::Equatable, Swift::Sendable {
  public let name: Swift::String
  public let descending: Swift::Bool
  public static func == (a: MapConductorGeoPackage::SqliteIndexColumn, b: MapConductorGeoPackage::SqliteIndexColumn) -> Swift::Bool
}
extension MapConductorGeoPackage::GeoPackageRasterLayer : Swift::Sendable {}
extension MapConductorGeoPackage::GeoPackageTileFormat : Swift::Equatable {}
extension MapConductorGeoPackage::GeoPackageTileFormat : Swift::Hashable {}
extension MapConductorGeoPackage::SqliteTextEncoding : Swift::Equatable {}
extension MapConductorGeoPackage::SqliteTextEncoding : Swift::Hashable {}
