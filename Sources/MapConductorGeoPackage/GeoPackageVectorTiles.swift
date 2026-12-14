import Foundation

/// A feature table that could not be opened, and why.
public struct GeoPackageSkippedTable: Equatable, Sendable {
    public let tableName: String
    public let reason: String
}

/**
 Feature tables cut into Mapbox Vector Tiles as the map asks for them: one MVT
 layer per table, named after it, with the table's columns as attributes and
 the rowid as the feature id.

 Nothing is prepared ahead: a tile is a search of each table's spatial index
 for the tile's area, the rows found, and the geometry projected, clipped and
 simplified into the tile. So a remote file of any size costs only the rows a
 tile needs -- and a table dense enough to need too many rows in one tile is
 left out of the shallow zooms (``minZoom``).

 Reads block: call it off the main thread. js-sdk-core's and
 android-geopackage's `GeoPackageVectorTiles` are the same class, and write
 the same bytes for the same file.
 */
public final class GeoPackageVectorTiles: @unchecked Sendable {
    /// Tile units per tile edge.
    public static let tileExtent = 4096
    /// How far past its edges a tile carries geometry, in tile units, so strokes and labels meet across the seam.
    private static let buffer = 256.0
    /// How far a simplified line may stray, in tile units: half a pixel of a 512-pixel tile, a quarter on a 2x screen.
    private static let tolerance = 4.0
    /// About how many features one tile is allowed to need at the shallowest zoom.
    private static let featuresPerTile = 16384.0
    /// The deepest zoom tiles are made for; deeper, the map magnifies these.
    private static let defaultMaxZoom = 18

    private static let low = -buffer
    private static let high = Double(tileExtent) + buffer

    /// The tables served, a layer each.
    public let tables: [GeoPackageFeatureTable]
    /// Tables asked for (or found) that cannot be shown.
    public let skipped: [GeoPackageSkippedTable]
    /// Per table, the shallowest zoom it is put in tiles at.
    private let minZooms: [String: Int]

    private init(tables: [GeoPackageFeatureTable], skipped: [GeoPackageSkippedTable], minZooms: [String: Int]) {
        self.tables = tables
        self.skipped = skipped
        self.minZooms = minZooms
    }

    /**
     Opens the feature tables `tables` of `geoPackage` -- every one the map can
     show when nil. A table that cannot be shown is in ``skipped``, with the
     reason; a read that fails is thrown.
     */
    public static func open(_ geoPackage: GeoPackage, tables: [String]? = nil) throws -> GeoPackageVectorTiles {
        let names = tables ?? geoPackage.featureTables().map(\.tableName)
        var opened: [GeoPackageFeatureTable] = []
        var skipped: [GeoPackageSkippedTable] = []
        var minZooms: [String: Int] = [:]
        for name in names {
            do {
                let table = try geoPackage.featureTable(name)
                opened.append(table)
                minZooms[table.tableName] = shallowestZoom(table)
            } catch let error as GeoPackageError {
                skipped.append(GeoPackageSkippedTable(tableName: name, reason: error.message))
            }
        }
        return GeoPackageVectorTiles(tables: opened, skipped: skipped, minZooms: minZooms)
    }

    /// The layer names: the tables' names.
    public var layerNames: [String] { tables.map(\.tableName) }

    /// The shallowest zoom any table is in tiles at.
    public var minZoom: Int { minZooms.values.min() ?? 0 }

    /// The deepest zoom tiles are made for; deeper, a map magnifies these.
    public var maxZoom: Int { Self.defaultMaxZoom }

    /// The shallowest zoom `table` is put in tiles at, or nil when it is not served.
    public func minZoom(of table: String) -> Int? {
        tables.first { $0.tableName.lowercased() == table.lowercased() }.flatMap { minZooms[$0.tableName] }
    }

    /// What the tables cover, in degrees; nil when any table does not say.
    public var bounds: GeoPackageLonLatBounds? {
        let all = tables.compactMap(\.bounds)
        guard !tables.isEmpty, all.count == tables.count else { return nil }
        return GeoPackageLonLatBounds(
            west: all.map(\.west).min()!,
            south: all.map(\.south).min()!,
            east: all.map(\.east).max()!,
            north: all.map(\.north).max()!
        )
    }

    /**
     The tile `z`/`x`/`y` (XYZ, y down) as MVT; empty -- zero bytes, which
     every reader takes as a tile with nothing in it -- when no feature is
     there.

     - Parameter layers: only these tables, when given: what a style draws, so
       tables it does not draw are not read
     - Throws: when it cannot be read now -- the network, not the file
     */
    public func tile(z: Int, x: Int, y: Int, layers: [String]? = nil) throws -> Data {
        let wanted = layers.map { Set($0.map { $0.lowercased() }) }
        let chosen = tables.filter { table in
            (wanted == nil || wanted!.contains(table.tableName.lowercased())) && z >= (minZooms[table.tableName] ?? 0)
        }
        if chosen.isEmpty { return Data() }
        let transform = TileTransform(z: z, x: x, y: y)
        let area = transform.area()
        let encoded = try chosen.map { table -> MvtEncoder.Layer in
            var features: [MvtEncoder.Feature] = []
            for feature in try table.features(in: area) { Self.cut(feature, transform, &features) }
            return MvtEncoder.Layer(name: table.tableName, extent: Self.tileExtent, features: features)
        }
        return MvtEncoder.encode(encoded)
    }

    /**
     The shallowest zoom at which `table` needs no more than about
     ``featuresPerTile`` features in a tile, its features taken as spread
     evenly over its bounds. A table without an index is read whole anyway, so
     it is in every zoom.
     */
    private static func shallowestZoom(_ table: GeoPackageFeatureTable) -> Int {
        guard table.spatialIndex != nil, let count = table.estimatedCount, Double(count) > featuresPerTile else { return 0 }
        let maxLatitude = GeoPackageFeatureTable.maxLatitude
        let bounds = table.bounds ?? GeoPackageLonLatBounds(west: -180, south: -maxLatitude, east: 180, north: maxLatitude)
        for z in 0 ..< defaultMaxZoom {
            let n = pow(2.0, Double(z))
            // Tiles the bounds span, at least one each way.
            let across = max(1, ((bounds.east - bounds.west) / 360 * n).rounded(.up))
            let down = max(1, (abs(mercatorY(bounds.south) - mercatorY(bounds.north)) * n).rounded(.up))
            if Double(count) / (across * down) <= featuresPerTile { return z }
        }
        return defaultMaxZoom
    }

    /// Latitude to the Mercator y of the unit square, 0 at the top.
    static func mercatorY(_ latitude: Double) -> Double {
        let maxLatitude = GeoPackageFeatureTable.maxLatitude
        let clamped = max(-maxLatitude, min(maxLatitude, latitude))
        let r = clamped * Double.pi / 180
        // fdlibm's, not the platform's: the same tiles as the web and Android.
        return (1 - Fdlibm.log(Fdlibm.tan(r) + 1 / Fdlibm.cos(r)) / Double.pi) / 2
    }

    /// JavaScript's Math.round: the nearest whole number, halves up.
    @inline(__always) static func jsRound(_ value: Double) -> Int64 {
        let down = value.rounded(.down)
        return Int64(value - down >= 0.5 ? down + 1 : down)
    }

    /// Degrees to the units of one tile, and the tile's area back in degrees.
    private struct TileTransform {
        let x: Double
        let y: Double
        let scale: Double

        init(z: Int, x: Int, y: Int) {
            self.x = Double(x)
            self.y = Double(y)
            scale = pow(2.0, Double(z))
        }

        func project(_ p: GeoPackagePosition) -> (Double, Double) {
            (
                ((p.x + 180) / 360 * scale - x) * Double(tileExtent),
                (GeoPackageVectorTiles.mercatorY(p.y) * scale - y) * Double(tileExtent)
            )
        }

        /// The tile and its buffer, in degrees.
        func area() -> GeoPackageLonLatBounds {
            let margin = buffer / Double(tileExtent)
            func lon(_ u: Double) -> Double { u / scale * 360 - 180 }
            func lat(_ v: Double) -> Double {
                let n = Double.pi * (1 - 2 * v / scale)
                return Fdlibm.atan(Fdlibm.sinh(n)) * 180 / Double.pi
            }
            return GeoPackageLonLatBounds(
                west: lon(x - margin),
                south: lat(min(scale, y + 1 + margin)),
                east: lon(x + 1 + margin),
                north: lat(max(0, y - margin))
            )
        }
    }

    /// Adds `feature`, cut to the tile, to `out`: one MVT feature per kind of geometry it holds.
    private static func cut(_ feature: GeoPackageFeature, _ transform: TileTransform, _ out: inout [MvtEncoder.Feature]) {
        guard let geometry = feature.geometry else { return }
        var points: [[Int64]] = []
        var lines: [[Int64]] = []
        var rings: [[Int64]] = []
        collect(geometry, transform, &points, &lines, &rings)
        if !points.isEmpty { out.append(.init(id: feature.id, type: 1, parts: points, properties: feature.properties)) }
        if !lines.isEmpty { out.append(.init(id: feature.id, type: 2, parts: lines, properties: feature.properties)) }
        if !rings.isEmpty { out.append(.init(id: feature.id, type: 3, parts: rings, properties: feature.properties)) }
    }

    private static func collect(
        _ geometry: GeoPackageGeometry,
        _ transform: TileTransform,
        _ points: inout [[Int64]],
        _ lines: inout [[Int64]],
        _ rings: inout [[Int64]]
    ) {
        switch geometry {
        case .point(let p): addPoint(p, transform, &points)
        case .multiPoint(let ps): ps.forEach { addPoint($0, transform, &points) }
        case .lineString(let ps): addLine(ps, transform, &lines)
        case .multiLineString(let ls): ls.forEach { addLine($0, transform, &lines) }
        case .polygon(let rs): addPolygon(rs, transform, &rings)
        case .multiPolygon(let polygons): polygons.forEach { addPolygon($0, transform, &rings) }
        case .geometryCollection(let parts): parts.forEach { collect($0, transform, &points, &lines, &rings) }
        }
    }

    private static func addPoint(_ position: GeoPackagePosition, _ transform: TileTransform, _ out: inout [[Int64]]) {
        let (x, y) = transform.project(position)
        if x < low || x > high || y < low || y > high { return }
        out.append([jsRound(x), jsRound(y)])
    }

    private static func addLine(_ line: [GeoPackagePosition], _ transform: TileTransform, _ out: inout [[Int64]]) {
        if line.count < 2 { return }
        let projected = line.map { transform.project($0) }
        for part in clipLine(projected) {
            let rounded = simplify(dedupe(part), tolerance)
            if rounded.count >= 4 { out.append(rounded) }
        }
    }

    private static func addPolygon(_ polygon: [[GeoPackagePosition]], _ transform: TileTransform, _ out: inout [[Int64]]) {
        var exterior = true
        for ring in polygon {
            let isExterior = exterior
            exterior = false
            if ring.count < 4 {
                if isExterior { return }
                continue
            }
            var projected = ring.map { transform.project($0) }
            // Rings are closed in the file; the clipper and MVT want them open.
            if projected.first! == projected.last! { projected.removeLast() }
            var flat = simplifyRing(dedupeRing(clipRing(projected)), tolerance)
            if flat.count < 6 {
                // A shell that vanishes takes its holes with it.
                if isExterior { return }
                continue
            }
            let area = signedArea(flat)
            if area == 0 {
                if isExterior { return }
                continue
            }
            // Exterior rings have positive area in tile units (y down), holes negative.
            if (area > 0) != isExterior { flat = reverseRing(flat) }
            out.append(flat)
        }
    }

    /// The parts of a projected line inside the buffered tile (Liang–Barsky per segment).
    private static func clipLine(_ line: [(Double, Double)]) -> [[(Double, Double)]] {
        var parts: [[(Double, Double)]] = []
        var current: [(Double, Double)] = []
        for i in 0 ..< line.count - 1 {
            guard let (a, b) = clipSegment(line[i], line[i + 1]) else {
                if !current.isEmpty { parts.append(current) }
                current = []
                continue
            }
            if let tail = current.last, tail == a {
                // continues
            } else {
                if !current.isEmpty { parts.append(current) }
                current = [a]
            }
            // A segment that left the tile is followed by one that misses it, or
            // comes back in somewhere else: either way a new part starts.
            current.append(b)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private static func clipSegment(_ a: (Double, Double), _ b: (Double, Double)) -> ((Double, Double), (Double, Double))? {
        let dx = b.0 - a.0
        let dy = b.1 - a.1
        var t0 = 0.0
        var t1 = 1.0
        let edges = [(-dx, a.0 - low), (dx, high - a.0), (-dy, a.1 - low), (dy, high - a.1)]
        for (p, q) in edges {
            if p == 0 {
                if q < 0 { return nil }
                continue
            }
            let t = q / p
            if p < 0 {
                if t > t1 { return nil }
                if t > t0 { t0 = t }
            } else {
                if t < t0 { return nil }
                if t < t1 { t1 = t }
            }
        }
        let start = t0 == 0 ? a : (a.0 + t0 * dx, a.1 + t0 * dy)
        let end = t1 == 1 ? b : (a.0 + t1 * dx, a.1 + t1 * dy)
        return (start, end)
    }

    /// A ring cut to the buffered tile (Sutherland–Hodgman); open in, open out.
    private static func clipRing(_ ring: [(Double, Double)]) -> [(Double, Double)] {
        var points = ring
        let edges: [((Double, Double)) -> Bool] = [{ $0.0 >= low }, { $0.0 <= high }, { $0.1 >= low }, { $0.1 <= high }]
        let crosses: [((Double, Double), (Double, Double)) -> (Double, Double)] = [
            { atX($0, $1, low) }, { atX($0, $1, high) }, { atY($0, $1, low) }, { atY($0, $1, high) },
        ]
        for (inside, cross) in zip(edges, crosses) {
            if points.isEmpty { break }
            var next: [(Double, Double)] = []
            var previous = points[points.count - 1]
            var previousInside = inside(previous)
            for point in points {
                let pointInside = inside(point)
                if pointInside {
                    if !previousInside { next.append(cross(previous, point)) }
                    next.append(point)
                } else if previousInside {
                    next.append(cross(previous, point))
                }
                previous = point
                previousInside = pointInside
            }
            points = next
        }
        return points
    }

    private static func atX(_ a: (Double, Double), _ b: (Double, Double), _ x: Double) -> (Double, Double) {
        (x, a.1 + (b.1 - a.1) * (x - a.0) / (b.0 - a.0))
    }

    private static func atY(_ a: (Double, Double), _ b: (Double, Double), _ y: Double) -> (Double, Double) {
        (a.0 + (b.0 - a.0) * (y - a.1) / (b.1 - a.1), y)
    }

    /// Rounded to whole units, flat, consecutive repeats dropped.
    private static func dedupe(_ points: [(Double, Double)]) -> [Int64] {
        var out: [Int64] = []
        out.reserveCapacity(points.count * 2)
        for (x, y) in points {
            let rx = jsRound(x)
            let ry = jsRound(y)
            let n = out.count
            if n >= 2, out[n - 2] == rx, out[n - 1] == ry { continue }
            out.append(rx)
            out.append(ry)
        }
        return out
    }

    /// ``dedupe(_:)``, and the last point dropped when it is the first again.
    private static func dedupeRing(_ points: [(Double, Double)]) -> [Int64] {
        var out = dedupe(points)
        while out.count >= 4, out[0] == out[out.count - 2], out[1] == out[out.count - 1] { out.removeLast(2) }
        return out
    }

    /// Douglas–Peucker over a flat line, ends kept.
    private static func simplify(_ flat: [Int64], _ tolerance: Double) -> [Int64] {
        let n = flat.count / 2
        if n <= 2 { return flat }
        var keep = [Bool](repeating: false, count: n)
        keep[0] = true
        keep[n - 1] = true
        var stack: [(Int, Int)] = [(0, n - 1)]
        let squared = tolerance * tolerance
        while let (first, last) = stack.popLast() {
            var farthest = -1
            var maxDistance = squared
            if first + 1 < last {
                for i in first + 1 ..< last {
                    let d = segmentDistanceSquared(flat, i, first, last)
                    if d > maxDistance {
                        maxDistance = d
                        farthest = i
                    }
                }
            }
            if farthest >= 0 {
                keep[farthest] = true
                stack.append((first, farthest))
                stack.append((farthest, last))
            }
        }
        var out: [Int64] = []
        for i in 0 ..< n where keep[i] {
            out.append(flat[i * 2])
            out.append(flat[i * 2 + 1])
        }
        return out
    }

    /// ``simplify(_:_:)`` for an open ring: split at the point farthest from the first, so both halves have fixed ends.
    private static func simplifyRing(_ flat: [Int64], _ tolerance: Double) -> [Int64] {
        let n = flat.count / 2
        if n <= 4 { return flat }
        var far = 0
        var maxDistance = -1.0
        for i in 1 ..< n {
            let dx = Double(flat[i * 2] - flat[0])
            let dy = Double(flat[i * 2 + 1] - flat[1])
            let d = dx * dx + dy * dy
            if d > maxDistance {
                maxDistance = d
                far = i
            }
        }
        let first = simplify(Array(flat[0 ..< far * 2 + 2]), tolerance)
        let second = simplify(Array(flat[(far * 2)...]) + [flat[0], flat[1]], tolerance)
        // The halves share the far point; the second ends where the first began.
        return first + second[2 ..< second.count - 2]
    }

    private static func segmentDistanceSquared(_ flat: [Int64], _ i: Int, _ a: Int, _ b: Int) -> Double {
        let px = Double(flat[i * 2])
        let py = Double(flat[i * 2 + 1])
        let ax = Double(flat[a * 2])
        let ay = Double(flat[a * 2 + 1])
        let dx = Double(flat[b * 2]) - ax
        let dy = Double(flat[b * 2 + 1]) - ay
        let length = dx * dx + dy * dy
        var t = length == 0 ? 0 : ((px - ax) * dx + (py - ay) * dy) / length
        t = max(0, min(1, t))
        let ex = ax + t * dx - px
        let ey = ay + t * dy - py
        return ex * ex + ey * ey
    }

    /// The surveyor's formula over an open flat ring, in tile units (y down).
    private static func signedArea(_ flat: [Int64]) -> Double {
        var sum = 0.0
        let n = flat.count / 2
        for i in 0 ..< n {
            let j = (i + 1) % n
            sum += Double(flat[i * 2]) * Double(flat[j * 2 + 1]) - Double(flat[j * 2]) * Double(flat[i * 2 + 1])
        }
        return sum / 2
    }

    private static func reverseRing(_ flat: [Int64]) -> [Int64] {
        let n = flat.count / 2
        var out = [Int64](repeating: 0, count: flat.count)
        for i in 0 ..< n {
            out[i * 2] = flat[(n - 1 - i) * 2]
            out[i * 2 + 1] = flat[(n - 1 - i) * 2 + 1]
        }
        return out
    }
}
