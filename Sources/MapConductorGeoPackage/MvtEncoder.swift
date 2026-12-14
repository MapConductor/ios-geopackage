import Foundation

/**
 Writes Mapbox Vector Tiles (spec 2.1): a layer per name, features with
 integer geometry in tile units and attributes as shared keys and values.
 https://github.com/mapbox/vector-tile-spec/tree/master/2.1

 Byte for byte what js-sdk-core's `encodeMvt` writes for the same input.
 */
enum MvtEncoder {
    struct Feature {
        let id: Int64?
        /// 1 point, 2 line string, 3 polygon.
        let type: Int
        /**
         In tile units, already clipped and rounded, flat x, y pairs. Points:
         one part per point. Lines: one part per line. Polygons: rings, each
         exterior ring (positive area, y down) followed by its holes (negative
         area), not closed -- the closing point is implied.
         */
        let parts: [[Int64]]
        let properties: [(name: String, value: GeoPackagePropertyValue)]
    }

    struct Layer {
        let name: String
        let extent: Int
        let features: [Feature]
    }

    /// A value as JavaScript holds one: a single kind of number.
    private enum JSValue {
        case string(String)
        case number(Double)
        case boolean(Bool)
    }

    /// The tile holding `layers`; layers without features are left out.
    static func encode(_ layers: [Layer]) -> Data {
        var tile = Writer()
        for layer in layers where !layer.features.isEmpty {
            var body = Writer()
            body.tag(15, 0)
            body.varint(2)
            body.message(1, Array(layer.name.utf8))
            var keys: [String] = []
            var keyIndex: [String: Int] = [:]
            var valueIndex: [String: Int] = [:]
            var valueBodies: [[UInt8]] = []
            for feature in layer.features {
                let geometry = geometryOf(feature)
                if geometry.isEmpty { continue }
                var tags: [UInt64] = []
                for (key, raw) in feature.properties {
                    guard let value = jsValue(raw) else { continue }
                    let k: Int
                    if let known = keyIndex[key] {
                        k = known
                    } else {
                        k = keys.count
                        keys.append(key)
                        keyIndex[key] = k
                    }
                    let identity = valueKey(value)
                    let v: Int
                    if let known = valueIndex[identity] {
                        v = known
                    } else {
                        v = valueBodies.count
                        valueIndex[identity] = v
                        valueBodies.append(encodeValue(value))
                    }
                    tags.append(UInt64(k))
                    tags.append(UInt64(v))
                }
                var f = Writer()
                if let id = feature.id, id >= 0, id <= GeoPackageFeatureTable.maxSafeInteger {
                    f.tag(1, 0)
                    f.varint(UInt64(id))
                }
                f.packed(2, tags)
                f.tag(3, 0)
                f.varint(UInt64(feature.type))
                f.packed(4, geometry)
                body.message(2, f.bytes)
            }
            for key in keys { body.message(3, Array(key.utf8)) }
            for value in valueBodies { body.message(4, value) }
            body.tag(5, 0)
            body.varint(UInt64(layer.extent))
            tile.message(3, body.bytes)
        }
        return Data(tile.bytes)
    }

    private static func jsValue(_ value: GeoPackagePropertyValue) -> JSValue? {
        switch value {
        case .null: return nil
        case .text(let s): return .string(s)
        case .boolean(let b): return .boolean(b)
        case .integer(let n): return .number(Double(n))
        case .real(let d): return d.isFinite ? .number(d) : nil
        }
    }

    private static func isSafeInteger(_ value: Double) -> Bool {
        value == value.rounded(.down) && abs(value) <= Double(GeoPackageFeatureTable.maxSafeInteger)
    }

    /// What tells two values apart: JavaScript's `typeof` and `String()`.
    private static func valueKey(_ value: JSValue) -> String {
        switch value {
        case .string(let s): return "string:\(s)"
        case .boolean(let b): return "boolean:\(b)"
        case .number(let d): return "number:" + (isSafeInteger(d) ? String(Int64(d)) : String(d))
        }
    }

    private static func encodeValue(_ value: JSValue) -> [UInt8] {
        var w = Writer()
        switch value {
        case .string(let s):
            w.message(1, Array(s.utf8))
        case .boolean(let b):
            w.tag(7, 0)
            w.varint(b ? 1 : 0)
        case .number(let d):
            if isSafeInteger(d) {
                let whole = Int64(d)
                if whole >= 0 {
                    w.tag(5, 0)
                    w.varint(UInt64(whole))
                } else {
                    w.tag(6, 0)
                    w.varint(zigzag(whole))
                }
            } else {
                w.tag(3, 1)
                w.double(d)
            }
        }
        return w.bytes
    }

    private static func zigzag(_ value: Int64) -> UInt64 {
        value >= 0 ? UInt64(value) * 2 : UInt64(-value) * 2 - 1
    }

    private static func command(_ id: Int, _ count: Int) -> UInt64 {
        UInt64((id & 7) | (count << 3))
    }

    /// The geometry commands of a feature.
    private static func geometryOf(_ feature: Feature) -> [UInt64] {
        var out: [UInt64] = []
        var cx: Int64 = 0
        var cy: Int64 = 0
        func moveTo(_ x: Int64, _ y: Int64) {
            out.append(zigzag(x - cx))
            out.append(zigzag(y - cy))
            cx = x
            cy = y
        }
        if feature.type == 1 {
            let points = feature.parts.filter { $0.count >= 2 }
            if points.isEmpty { return out }
            out.append(command(1, points.count))
            for point in points { moveTo(point[0], point[1]) }
            return out
        }
        for part in feature.parts {
            let count = part.count / 2
            if count < (feature.type == 2 ? 2 : 3) { continue }
            out.append(command(1, 1))
            moveTo(part[0], part[1])
            out.append(command(2, count - 1))
            var i = 2
            while i < part.count {
                moveTo(part[i], part[i + 1])
                i += 2
            }
            if feature.type == 3 { out.append(command(7, 1)) }
        }
        return out
    }

    /// Just what MVT needs of protobuf.
    private struct Writer {
        var bytes: [UInt8] = []

        mutating func varint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                bytes.append(UInt8(v & 0x7f) | 0x80)
                v >>= 7
            }
            bytes.append(UInt8(v))
        }

        mutating func tag(_ field: Int, _ wire: Int) {
            varint(UInt64(field * 8 + wire))
        }

        mutating func double(_ value: Double) {
            let bits = value.bitPattern
            for i in 0 ..< 8 { bytes.append(UInt8((bits >> (8 * UInt64(i))) & 0xff)) }
        }

        /// A length-delimited field.
        mutating func message(_ field: Int, _ body: [UInt8]) {
            tag(field, 2)
            varint(UInt64(body.count))
            bytes.append(contentsOf: body)
        }

        mutating func packed(_ field: Int, _ values: [UInt64]) {
            if values.isEmpty { return }
            var body = Writer()
            for value in values { body.varint(value) }
            message(field, body.bytes)
        }
    }
}
