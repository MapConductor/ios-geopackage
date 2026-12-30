import Foundation

/**
 Whether a click hits a feature's geometry, measured on screen: in pixels of
 a Web Mercator world `256 * 2^zoom` wide (the zoom MapConductor's cameras
 use).

 - A polygon is hit inside it (not in a hole), or within `tolerancePx` of
   its outline.
 - A line is hit within `tolerancePx` of it.
 - A point is hit within `tolerancePx` of it.

 js-sdk-core's `geoPackageGeometryHit` and android-geopackage's are the same
 function.
 */
public func geoPackageGeometryHit(
    _ geometry: GeoPackageGeometry,
    longitude: Double,
    latitude: Double,
    zoom: Double,
    tolerancePx: Double
) -> Bool {
    let world = 256 * pow(2.0, zoom)
    func project(_ p: GeoPackagePosition) -> (Double, Double) {
        (GeoPackageHitTest.mercatorX(p.x, world), GeoPackageHitTest.mercatorY(p.y, world))
    }
    let at = (GeoPackageHitTest.mercatorX(longitude, world), GeoPackageHitTest.mercatorY(latitude, world))
    let tolerance = tolerancePx * tolerancePx
    func nearPoint(_ p: GeoPackagePosition) -> Bool {
        GeoPackageHitTest.distanceSquared(at, project(p)) <= tolerance
    }
    func nearLine(_ line: [GeoPackagePosition]) -> Bool {
        if line.count >= 2 {
            for i in 1 ..< line.count
            where GeoPackageHitTest.segmentDistanceSquared(at, project(line[i - 1]), project(line[i])) <= tolerance {
                return true
            }
        }
        return line.count == 1 && nearPoint(line[0])
    }
    func inPolygon(_ rings: [[GeoPackagePosition]]) -> Bool {
        if rings.isEmpty { return false }
        if rings.contains(where: nearLine) { return true }
        var inside = false
        for ring in rings where GeoPackageHitTest.inRing(at, ring.map(project)) { inside.toggle() }
        return inside
    }
    switch geometry {
    case .point(let p): return nearPoint(p)
    case .multiPoint(let ps): return ps.contains(where: nearPoint)
    case .lineString(let line): return nearLine(line)
    case .multiLineString(let lines): return lines.contains(where: nearLine)
    case .polygon(let rings): return inPolygon(rings)
    case .multiPolygon(let polygons): return polygons.contains(where: inPolygon)
    case .geometryCollection(let parts):
        return parts.contains { geoPackageGeometryHit($0, longitude: longitude, latitude: latitude, zoom: zoom, tolerancePx: tolerancePx) }
    }
}

/// The degrees `tolerancePx` covers around a point at `zoom`: the box a click searches.
public func geoPackageClickBox(
    longitude: Double,
    latitude: Double,
    zoom: Double,
    tolerancePx: Double
) -> GeoPackageLonLatBounds {
    let world = 256 * pow(2.0, zoom)
    let x = GeoPackageHitTest.mercatorX(longitude, world)
    let y = GeoPackageHitTest.mercatorY(latitude, world)
    return GeoPackageLonLatBounds(
        west: (x - tolerancePx) / world * 360 - 180,
        south: GeoPackageHitTest.latitudeOf(y + tolerancePx, world),
        east: (x + tolerancePx) / world * 360 - 180,
        north: GeoPackageHitTest.latitudeOf(y - tolerancePx, world)
    )
}

/// The arithmetic of ``geoPackageGeometryHit(_:longitude:latitude:zoom:tolerancePx:)``,
/// with fdlibm's functions as the tiler uses them (see `Fdlibm`).
enum GeoPackageHitTest {
    static let maxLatitude = 85.05112878

    static func mercatorX(_ longitude: Double, _ world: Double) -> Double {
        (longitude + 180) / 360 * world
    }

    static func mercatorY(_ latitude: Double, _ world: Double) -> Double {
        let lat = max(-maxLatitude, min(maxLatitude, latitude)) * Double.pi / 180
        return (1 - Fdlibm.log(Fdlibm.tan(lat) + 1 / Fdlibm.cos(lat)) / Double.pi) / 2 * world
    }

    static func latitudeOf(_ y: Double, _ world: Double) -> Double {
        let n = Double.pi * (1 - 2 * y / world)
        return Fdlibm.atan(Fdlibm.sinh(n)) * 180 / Double.pi
    }

    static func distanceSquared(_ a: (Double, Double), _ b: (Double, Double)) -> Double {
        let dx = a.0 - b.0
        let dy = a.1 - b.1
        return dx * dx + dy * dy
    }

    static func segmentDistanceSquared(_ p: (Double, Double), _ a: (Double, Double), _ b: (Double, Double)) -> Double {
        let dx = b.0 - a.0
        let dy = b.1 - a.1
        let length = dx * dx + dy * dy
        let t = length == 0 ? 0 : max(0, min(1, ((p.0 - a.0) * dx + (p.1 - a.1) * dy) / length))
        return distanceSquared(p, (a.0 + t * dx, a.1 + t * dy))
    }

    /// Even-odd: whether `p` is inside the closed ring.
    static func inRing(_ p: (Double, Double), _ ring: [(Double, Double)]) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0 ..< ring.count {
            let (xi, yi) = ring[i]
            let (xj, yj) = ring[j]
            if (yi > p.1) != (yj > p.1), p.0 < (xj - xi) * (p.1 - yi) / (yj - yi) + xi { inside.toggle() }
            j = i
        }
        return inside
    }
}
