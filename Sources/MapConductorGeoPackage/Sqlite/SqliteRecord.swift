import Foundation

// The bytes of SQLite's file format below the B-tree: varints, records and
// the order between values. https://www.sqlite.org/fileformat2.html#record_format
//
// js-sdk-core's `SqliteRecord.ts` and android-geopackage's `SqliteRecord.kt`
// are the same code.

/// A value as SQLite stores it.
public enum SqliteValue: Equatable, Hashable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    /// The value as an integer, when it is a number.
    public var int64: Int64? {
        switch self {
        case .integer(let value): return value
        case .real(let value): return Int64(exactly: value)
        default: return nil
        }
    }

    /// The value as a double, when it is a number.
    public var double: Double? {
        switch self {
        case .integer(let value): return Double(value)
        case .real(let value): return value
        default: return nil
        }
    }

    public var string: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    public var data: Data? {
        if case .blob(let value) = self { return value }
        return nil
    }
}

/// The database's text encoding, from byte 56 of the header.
public enum SqliteTextEncoding: Sendable {
    case utf8
    case utf16le
    case utf16be

    var stringEncoding: String.Encoding {
        switch self {
        case .utf8: return .utf8
        case .utf16le: return .utf16LittleEndian
        case .utf16be: return .utf16BigEndian
        }
    }
}

/// The file is not a SQLite database, or not one this reader can read.
public struct SqliteFormatError: Error, CustomStringConvertible, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Big-endian reads from a byte array, by offset from its start.
extension Array where Element == UInt8 {
    @inline(__always) func u16(_ at: Int) -> Int {
        (Int(self[at]) << 8) | Int(self[at + 1])
    }

    @inline(__always) func u32(_ at: Int) -> Int64 {
        (Int64(self[at]) << 24) | (Int64(self[at + 1]) << 16) | (Int64(self[at + 2]) << 8) | Int64(self[at + 3])
    }

    @inline(__always) func u64(_ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0 ..< 8 { value = (value << 8) | UInt64(self[at + i]) }
        return value
    }
}

/**
 The varint at `offset`: 1 to 9 bytes, big-endian, seven bits a byte except
 the ninth, which gives all eight. A 64-bit two's complement integer, so a
 negative rowid is nine bytes.

 - Returns: the value, and the number of bytes it took
 */
func readVarint(_ bytes: [UInt8], _ offset: Int) throws -> (Int64, Int) {
    var value: UInt64 = 0
    for i in 0 ..< 8 {
        let index = offset + i
        guard index < bytes.count else { throw SqliteFormatError("varint runs past the end of the page") }
        let byte = bytes[index]
        value = (value << 7) | UInt64(byte & 0x7F)
        if byte & 0x80 == 0 { return (Int64(bitPattern: value), i + 1) }
    }
    guard offset + 8 < bytes.count else { throw SqliteFormatError("varint runs past the end of the page") }
    value = (value << 8) | UInt64(bytes[offset + 8])
    return (Int64(bitPattern: value), 9)
}

/// The values of a record: a header of serial types, then the values packed one after another.
func decodeRecord(_ payload: [UInt8], _ encoding: SqliteTextEncoding) throws -> [SqliteValue] {
    let (headerSize, headerSizeLength) = try readVarint(payload, 0)
    guard headerSize <= payload.count else { throw SqliteFormatError("record header is longer than the record") }
    var values: [SqliteValue] = []
    var typeOffset = headerSizeLength
    var bodyOffset = Int(headerSize)
    while typeOffset < Int(headerSize) {
        let (serialType, length) = try readVarint(payload, typeOffset)
        typeOffset += length
        let size = try serialTypeSize(serialType)
        guard bodyOffset + size <= payload.count else {
            throw SqliteFormatError("record value runs past the end of the record")
        }
        values.append(readValue(payload, bodyOffset, serialType, size, encoding))
        bodyOffset += size
    }
    return values
}

private func serialTypeSize(_ serialType: Int64) throws -> Int {
    switch serialType {
    case 0, 8, 9: return 0
    case 1: return 1
    case 2: return 2
    case 3: return 3
    case 4: return 4
    case 5: return 6
    case 6, 7: return 8
    case 10, 11: throw SqliteFormatError("serial type \(serialType) is reserved")
    default:
        guard serialType >= 12 else { throw SqliteFormatError("serial type \(serialType) is invalid") }
        return Int(serialType % 2 == 0 ? (serialType - 12) / 2 : (serialType - 13) / 2)
    }
}

/// A signed big-endian integer of `size` bytes.
private func signed(_ payload: [UInt8], _ offset: Int, _ size: Int) -> Int64 {
    var value: UInt64 = 0
    for i in 0 ..< size { value = (value << 8) | UInt64(payload[offset + i]) }
    let shift = UInt64(64 - size * 8)
    return Int64(bitPattern: value << shift) >> Int64(shift)
}

private func readValue(
    _ payload: [UInt8],
    _ offset: Int,
    _ serialType: Int64,
    _ size: Int,
    _ encoding: SqliteTextEncoding
) -> SqliteValue {
    switch serialType {
    case 0: return .null
    case 1: return .integer(signed(payload, offset, 1))
    case 2: return .integer(signed(payload, offset, 2))
    case 3: return .integer(signed(payload, offset, 3))
    case 4: return .integer(signed(payload, offset, 4))
    case 5: return .integer(signed(payload, offset, 6))
    case 6: return .integer(Int64(bitPattern: payload.u64(offset)))
    case 7: return .real(Double(bitPattern: payload.u64(offset)))
    case 8: return .integer(0)
    case 9: return .integer(1)
    default:
        let bytes = Array(payload[offset ..< offset + size])
        if serialType % 2 == 0 { return .blob(Data(bytes)) }
        return .text(String(bytes: bytes, encoding: encoding.stringEncoding) ?? String(decoding: bytes, as: UTF8.self))
    }
}

/**
 SQLite's order between two values under the BINARY collation: NULL, then
 numbers (integers and reals compared by value), then text (by its UTF-8
 bytes), then blobs (by bytes).
 */
func compareValues(_ a: SqliteValue, _ b: SqliteValue) -> Int {
    let rankA = rank(a)
    let rankB = rank(b)
    if rankA != rankB { return rankA - rankB }
    switch (a, b) {
    case (.integer(let x), .integer(let y)): return x < y ? -1 : (x > y ? 1 : 0)
    case (.text(let x), .text(let y)): return compareBytes(Array(x.utf8), Array(y.utf8))
    case (.blob(let x), .blob(let y)): return compareBytes(Array(x), Array(y))
    default:
        if let x = a.double, let y = b.double { return x < y ? -1 : (x > y ? 1 : 0) }
        return 0
    }
}

private func rank(_ value: SqliteValue) -> Int {
    switch value {
    case .null: return 0
    case .integer, .real: return 1
    case .text: return 2
    case .blob: return 3
    }
}

private func compareBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
    let length = min(a.count, b.count)
    for i in 0 ..< length where a[i] != b[i] {
        return Int(a[i]) - Int(b[i])
    }
    return a.count - b.count
}
