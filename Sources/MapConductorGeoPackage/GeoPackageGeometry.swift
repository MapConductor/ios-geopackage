import Foundation

/// A position: x and y in the geometry's own system. Z and M are dropped.
public struct GeoPackagePosition: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }
}

/// The extent of a geometry, or the extent a geometry blob carries in its header.
public struct GeoPackageEnvelope: Equatable, Sendable {
    public let minX: Double
    public let maxX: Double
    public let minY: Double
    public let maxY: Double

    public init(minX: Double, maxX: Double, minY: Double, maxY: Double) {
        self.minX = minX
        self.maxX = maxX
        self.minY = minY
        self.maxY = maxY
    }

    /// Whether this and `other` share any point, edges included.
    public func meets(_ other: GeoPackageEnvelope) -> Bool {
        maxX >= other.minX && minX <= other.maxX && maxY >= other.minY && minY <= other.maxY
    }
}

/**
 A geometry in GeoJSON's shape: points, line strings, polygons (exterior ring
 first, then holes), their multi forms and collections.

 js-sdk-core's `GeoPackageGeometry` and android-geopackage's are the same type.
 */
public indirect enum GeoPackageGeometry: Equatable, Sendable {
    case point(GeoPackagePosition)
    case multiPoint([GeoPackagePosition])
    case lineString([GeoPackagePosition])
    case multiLineString([[GeoPackagePosition]])
    case polygon([[GeoPackagePosition]])
    case multiPolygon([[[GeoPackagePosition]]])
    case geometryCollection([GeoPackageGeometry])

    /// Calls `visit` with every position.
    public func forEachPosition(_ visit: (GeoPackagePosition) -> Void) {
        switch self {
        case .point(let p): visit(p)
        case .multiPoint(let ps), .lineString(let ps): ps.forEach(visit)
        case .multiLineString(let lines), .polygon(let lines): lines.forEach { $0.forEach(visit) }
        case .multiPolygon(let polygons): polygons.forEach { $0.forEach { $0.forEach(visit) } }
        case .geometryCollection(let parts): parts.forEach { $0.forEachPosition(visit) }
        }
    }

    /// This geometry with every position passed through `map`.
    public func mapPositions(_ map: (GeoPackagePosition) -> GeoPackagePosition) -> GeoPackageGeometry {
        switch self {
        case .point(let p): return .point(map(p))
        case .multiPoint(let ps): return .multiPoint(ps.map(map))
        case .lineString(let ps): return .lineString(ps.map(map))
        case .multiLineString(let lines): return .multiLineString(lines.map { $0.map(map) })
        case .polygon(let rings): return .polygon(rings.map { $0.map(map) })
        case .multiPolygon(let polygons): return .multiPolygon(polygons.map { $0.map { $0.map(map) } })
        case .geometryCollection(let parts): return .geometryCollection(parts.map { $0.mapPositions(map) })
        }
    }

    /// The extent; nil when there is no position.
    public func envelope() -> GeoPackageEnvelope? {
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        forEachPosition { p in
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        return minX <= maxX ? GeoPackageEnvelope(minX: minX, maxX: maxX, minY: minY, maxY: maxY) : nil
    }

    fileprivate var isEmpty: Bool {
        switch self {
        case .point(let p): return p.x.isNaN
        case .geometryCollection(let parts): return parts.allSatisfy(\.isEmpty)
        case .multiPoint(let ps), .lineString(let ps): return ps.isEmpty
        case .multiLineString(let lines), .polygon(let lines): return lines.isEmpty
        case .multiPolygon(let polygons): return polygons.isEmpty
        }
    }

    fileprivate var typeName: String {
        switch self {
        case .point: return "Point"
        case .multiPoint: return "MultiPoint"
        case .lineString: return "LineString"
        case .multiLineString: return "MultiLineString"
        case .polygon: return "Polygon"
        case .multiPolygon: return "MultiPolygon"
        case .geometryCollection: return "GeometryCollection"
        }
    }

    /// Doubles in the header's envelope, by the envelope indicator in the flags.
    private static let envelopeDoubles = [0, 4, 6, 6, 8]

    /**
     Decodes a GeoPackage geometry blob: the `GP` header, then the geometry as
     ISO WKB (or with the EWKB-style Z/M flags some writers use).
     https://www.geopackage.org/spec/#gpb_format

     Points, line strings, polygons, their multi forms and collections, in 2D
     or with Z and/or M (which are dropped). Curves are refused.

     - Throws: ``GeoPackageError`` when the blob is not a GeoPackage geometry,
       or holds a curve
     */
    public static func decode(_ blob: Data) throws -> DecodedGeoPackageGeometry {
        let bytes = [UInt8](blob)
        guard bytes.count >= 8, bytes[0] == 0x47, bytes[1] == 0x50 else {
            throw GeoPackageError("not a GeoPackage geometry: no GP header")
        }
        let flags = Int(bytes[3])
        let littleHeader = flags & 1 == 1
        let envelopeKind = (flags >> 1) & 7
        let empty = flags & 0x10 != 0
        guard flags & 0x20 == 0 else { throw GeoPackageError("an ExtendedGeoPackageBinary geometry cannot be read") }
        guard envelopeKind < envelopeDoubles.count else { throw GeoPackageError("unknown envelope kind \(envelopeKind)") }
        var reader = WkbReader(bytes: bytes, at: 4)
        let srsId = Int32(bitPattern: reader.u32(little: littleHeader))
        var envelope: GeoPackageEnvelope?
        if envelopeKind > 0 {
            reader.at = 8
            envelope = GeoPackageEnvelope(
                minX: reader.f64(little: littleHeader),
                maxX: reader.f64(little: littleHeader),
                minY: reader.f64(little: littleHeader),
                maxY: reader.f64(little: littleHeader)
            )
        }
        if empty { return DecodedGeoPackageGeometry(srsId: Int(srsId), envelope: envelope, geometry: nil) }
        reader.at = 8 + envelopeDoubles[envelopeKind] * 8
        let geometry = try reader.geometry()
        return DecodedGeoPackageGeometry(
            srsId: Int(srsId),
            envelope: envelope ?? geometry.envelope(),
            geometry: geometry.isEmpty ? nil : geometry
        )
    }
}

/// A geometry column value, decoded.
public struct DecodedGeoPackageGeometry: Equatable, Sendable {
    public let srsId: Int
    public let envelope: GeoPackageEnvelope?
    /// Nil for an empty geometry.
    public let geometry: GeoPackageGeometry?
}

private let typeNames = ["", "Point", "LineString", "Polygon", "MultiPoint", "MultiLineString", "MultiPolygon", "GeometryCollection"]

/// Reads ISO WKB, and the EWKB-style Z/M flags some writers use instead.
private struct WkbReader {
    let bytes: [UInt8]
    var at: Int

    mutating func u8() throws -> UInt8 {
        guard at < bytes.count else { throw GeoPackageError("a geometry ends early") }
        defer { at += 1 }
        return bytes[at]
    }

    mutating func u32(little: Bool) -> UInt32 {
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            let byte = UInt32(at + i < bytes.count ? bytes[at + i] : 0)
            value |= little ? byte << (8 * i) : byte << (8 * (3 - i))
        }
        at += 4
        return value
    }

    mutating func f64(little: Bool) -> Double {
        var bits: UInt64 = 0
        for i in 0 ..< 8 {
            let byte = UInt64(at + i < bytes.count ? bytes[at + i] : 0)
            bits |= little ? byte << (8 * i) : byte << (8 * (7 - i))
        }
        at += 8
        return Double(bitPattern: bits)
    }

    mutating func checkedU32(little: Bool) throws -> Int {
        guard at + 4 <= bytes.count else { throw GeoPackageError("a geometry ends early") }
        return Int(u32(little: little))
    }

    mutating func geometry() throws -> GeoPackageGeometry {
        let little = try u8() == 1
        let raw = try checkedU32(little: little)
        // ISO: 1000s for Z, M, ZM. EWKB: high bits.
        var dimensions = 2
        if raw & 0x8000_0000 != 0 { dimensions += 1 }
        if raw & 0x4000_0000 != 0 { dimensions += 1 }
        let iso = raw & 0x0fff_ffff
        let base = iso % 1000
        switch iso / 1000 {
        case 1, 2: dimensions += 1
        case 3: dimensions += 2
        default: break
        }
        guard (1 ... 7).contains(base) else {
            throw GeoPackageError(
                "WKB geometry type \(base) (\((8 ... 17).contains(base) ? "a curve or surface" : "unknown")) cannot be read"
            )
        }
        func position() throws -> GeoPackagePosition {
            guard at + dimensions * 8 <= bytes.count else { throw GeoPackageError("a geometry ends early") }
            let x = f64(little: little)
            let y = f64(little: little)
            at += (dimensions - 2) * 8
            return GeoPackagePosition(x, y)
        }
        func positions() throws -> [GeoPackagePosition] {
            let n = try checkedU32(little: little)
            var out: [GeoPackagePosition] = []
            out.reserveCapacity(min(n, 1 << 16))
            for _ in 0 ..< n { out.append(try position()) }
            return out
        }
        func parts(_ expected: Int) throws -> [GeoPackageGeometry] {
            let n = try checkedU32(little: little)
            var out: [GeoPackageGeometry] = []
            for _ in 0 ..< n {
                let part = try geometry()
                if expected != 0, typeNames[expected] != part.typeName {
                    throw GeoPackageError("a \(typeNames[base]) holds a \(part.typeName)")
                }
                out.append(part)
            }
            return out
        }
        switch base {
        case 1:
            return .point(try position())
        case 2:
            return .lineString(try positions())
        case 3:
            let rings = try checkedU32(little: little)
            var coordinates: [[GeoPackagePosition]] = []
            for _ in 0 ..< rings { coordinates.append(try positions()) }
            return .polygon(coordinates)
        case 4:
            return .multiPoint(try parts(1).compactMap {
                if case .point(let p) = $0, !p.x.isNaN { return p }
                return nil
            })
        case 5:
            return .multiLineString(try parts(2).compactMap {
                if case .lineString(let ps) = $0 { return ps }
                return nil
            })
        case 6:
            return .multiPolygon(try parts(3).compactMap {
                if case .polygon(let rings) = $0 { return rings }
                return nil
            })
        default:
            return .geometryCollection(try parts(0))
        }
    }
}
